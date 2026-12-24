// conv_split_plan.c —— 智能卷积拆分(移植 Chaos996 Get_Conv_Cfg 核心思想,适配本工程缓存)。
//   纯 C 验证:拆分(双维度 CHout + Hout,逐 tile)的结果 == 整层直算(bit-exact)。
//   本工程:INT8, Tin=16, Tout=8, 固定 WT_CACHE/DAT_CACHE(不是原版 32-bank 动态分配)。
//
//   与原版差异:
//   - 缓存不是 bank 遍历,而是固定 WT_CACHE_BYTES / DAT_CACHE_BYTES → 直接算 slice 上限。
//   - Tout=8(原版16);输出对齐到 2*Tout=16(i8_out_pack 配对组)。
//   编译运行:gcc models/conv_split_plan.c -o /tmp/csp && /tmp/csp
#include <stdio.h>
#include <stdlib.h>

#define TIN   16
#define TOUT  8
#define POUT  (2*TOUT)            // 输出 CHout 对齐粒度 = 16
#define WT_CACHE_BYTES   131072
#define DAT_CACHE_BYTES  131072

static int ceil_div(int a,int b){ return (a+b-1)/b; }

// ---- 拆分计划 ----
struct SplitPlan {
    int chout_slice;       // 每趟(非末)输出通道数(POUT 倍数)
    int chout_split_times; // CHout 拆几趟
    int chout_slice_last;  // 末趟通道数
    int hout_first, hout_mid, hout_last;  // 各高度块输出行数
    int hout_split_times;  // 高度拆几趟
    int method;            // 0=reuse_wt(外CHout内Hout) 1=reuse_dat(外Hout内CHout)
};

// 移植 Get_Conv_Cfg 核心:适配固定缓存,选带宽最优 method
static struct SplitPlan plan_conv_split(int Hin,int Win,int CHin,int CHout,
                                        int Kx,int Ky,int Sx,int Sy,int Px,int Py){
    struct SplitPlan p;
    int CHin_slice = ceil_div(CHin, TIN);       // 输入通道的 Tin 切片数
    int out_width  = (Win+2*Px-Kx)/Sx+1;
    int out_height = (Hin+2*Py-Ky)/Sy+1;
    int overlap    = Ky - Sy;
    int dat_num_per_row = Win * CHin_slice;     // 一行输入占的"Tin 条目"数(粗略,字节比例)

    // ---- CHout 拆分:权重缓存一次能放多少输出通道 ----
    // 每个 Tout 组权重字节 = Kx*Ky*CHin_slice*TIN(每通道) * Tout? 这里按"每16通道"算(配对粒度)
    int wt_bytes_per_pout = Kx*Ky*ceil_div(CHin,TIN)*TIN * POUT;  // 每 POUT(16) 通道的权重字节
    int n_pout = WT_CACHE_BYTES / (wt_bytes_per_pout>0?wt_bytes_per_pout:1);
    if(n_pout<1) n_pout=1;
    int chout_slice = n_pout * POUT;            // 对齐到 POUT
    if(chout_slice >= CHout){ chout_slice = ceil_div(CHout,POUT)*POUT; p.chout_split_times=1; }
    else                     p.chout_split_times = ceil_div(CHout, chout_slice);
    p.chout_slice = chout_slice;
    {   int rem = CHout % chout_slice;
        p.chout_slice_last = (rem==0)? chout_slice : ceil_div(rem,POUT)*POUT; }

    // ---- Hout 拆分:数据缓存一次能放多少输出高度 ----
    // 数据缓存能放多少"行输入"= DAT_CACHE / (dat_num_per_row * 字节/条目)。这里字节/条目≈TIN(粗略)
    int rows_in_cache = DAT_CACHE_BYTES / (dat_num_per_row*TIN>0?dat_num_per_row*TIN:1);
    if(rows_in_cache < Ky) rows_in_cache = Ky;  // 至少装一个窗口高
    int hout_first = (rows_in_cache + Py - Ky)/Sy + 1;
    int hout_mid   = (rows_in_cache - Ky)/Sy + 1;
    if(hout_mid<1) hout_mid=1;
    if(hout_first >= out_height){ p.hout_first=out_height; p.hout_split_times=1; p.hout_mid=hout_mid; p.hout_last=out_height; }
    else {
        if((out_height-hout_first)%hout_mid==0){ p.hout_split_times=(out_height-hout_first)/hout_mid+1; p.hout_last=hout_mid; }
        else { p.hout_split_times=(out_height-hout_first)/hout_mid+2; p.hout_last=(out_height-hout_first)%hout_mid; }
        p.hout_first=hout_first; p.hout_mid=hout_mid;
    }

    // ---- 带宽最优 method ----
    int W_bw = Kx*Ky*CHout*CHin_slice;          // 权重搬运量
    int D_bw = dat_num_per_row*Hin + dat_num_per_row*overlap*(p.hout_split_times-1);  // 数据(含重叠)
    long bw_reuse_wt  = (long)D_bw*p.chout_split_times + W_bw;   // method0:数据重搬 CHout 次
    long bw_reuse_dat = (long)p.hout_split_times*W_bw + D_bw;    // method1:权重重搬 Hout 次
    p.method = (bw_reuse_wt <= bw_reuse_dat) ? 0 : 1;
    return p;
}

// ---- 整层直算 golden(INT8 conv, 无 requant,纯累加,验证拆分 vs 不拆) ----
static void conv_full(const signed char*in,const signed char*wt,int*out,
                      int Hin,int Win,int CHin,int CHout,int Kx,int Ky,int Sx,int Sy,int Px,int Py){
    int OW=(Win+2*Px-Kx)/Sx+1, OH=(Hin+2*Py-Ky)/Sy+1;
    for(int co=0;co<CHout;co++)for(int oh=0;oh<OH;oh++)for(int ow=0;ow<OW;ow++){
        long acc=0;
        for(int ci=0;ci<CHin;ci++)for(int ky=0;ky<Ky;ky++)for(int kx=0;kx<Kx;kx++){
            int ih=oh*Sy+ky-Py, iw=ow*Sx+kx-Px;
            if(ih<0||ih>=Hin||iw<0||iw>=Win) continue;
            acc += (long)in[(ci*Hin+ih)*Win+iw]*wt[((co*CHin+ci)*Ky+ky)*Kx+kx];
        }
        out[(co*OH+oh)*OW+ow]=(int)acc;
    }
}

// ---- 单 tile 算:模拟硬件块内坐标/padding(== driver run_convint8_batch 的 Hout 分块语义)----
//   输出通道 [co0,co0+cnt) × 块内输出行 0..h_out_cnt-1(全局 h_out_start+..)。
//   in_row_start: 输入 base 偏移到的真实输入起始行;in_h_block: 本块可见输入高度;Py_block: 本块上 pad。
//   硬件:rd_feature_hin=hl*Sy-Py_block+ky,越界判据 hin<0 | hin>=in_h_block(== dat_buf_ctrl)。
static void conv_tile(const signed char*in,const signed char*wt,int*out,
                      int Hin,int Win,int CHin,int CHout,int Kx,int Ky,int Sx,int Sy,int Px,int Py,
                      int co0,int cnt,int h_out_start,int h_out_cnt,
                      int in_row_start,int in_h_block,int Py_block){
    int OW=(Win+2*Px-Kx)/Sx+1, OH=(Hin+2*Py-Ky)/Sy+1;
    for(int co=co0;co<co0+cnt && co<CHout;co++)
      for(int hl=0;hl<h_out_cnt;hl++){
        int oh=h_out_start+hl;
        if(oh>=OH) break;
        for(int ow=0;ow<OW;ow++){
            long acc=0;
            for(int ci=0;ci<CHin;ci++)for(int ky=0;ky<Ky;ky++)for(int kx=0;kx<Kx;kx++){
                int ih_local=hl*Sy-Py_block+ky, iw=ow*Sx+kx-Px;
                if(ih_local<0||ih_local>=in_h_block||iw<0||iw>=Win) continue;
                int ih=in_row_start+ih_local;
                acc += (long)in[(ci*Hin+ih)*Win+iw]*wt[((co*CHin+ci)*Ky+ky)*Kx+kx];
            }
            out[(co*OH+oh)*OW+ow]=(int)acc;
        }
      }
}

// ---- 按 plan 拆分算:逐 (chout趟, hout趟) tile,验证拼起来 == full ----
//   用块内坐标(conv_tile,不用全局坐标),mirror driver 的真实 Hout 分块地址/padding。
static void conv_by_plan(const signed char*in,const signed char*wt,int*out,
                         int Hin,int Win,int CHin,int CHout,int Kx,int Ky,int Sx,int Sy,int Px,int Py,
                         struct SplitPlan p){
    int OH=(Hin+2*Py-Ky)/Sy+1;
    // 双维度循环:method 决定外内层(对纯算结果无影响,只影响搬运;这里验证数值一致)
    for(int n=0;n<p.chout_split_times;n++){
        int co0=n*p.chout_slice;
        int cnt=(n!=p.chout_split_times-1)?p.chout_slice:(CHout-co0);
        int h_out_start=0;
        for(int k=0;k<p.hout_split_times;k++){
            int ohc;
            if(k==0)                          ohc=(p.hout_split_times==1)?OH:p.hout_first;
            else if(k==p.hout_split_times-1)  ohc=p.hout_last;
            else                              ohc=p.hout_mid;
            if(h_out_start+ohc>OH) ohc=OH-h_out_start;
            if(ohc<=0) continue;
            // 块内地址/padding(== driver run_convint8_batch 的 Hout 参数推导)
            int Py_block=(k==0)?Py:0;
            int in_row_start, in_h_block;
            if(k==0){
                in_row_start=0;
                in_h_block=(ohc-1)*Sy-Py_block+(Ky-1)+1;
                if(in_h_block>Hin) in_h_block=Hin;
            }else{
                in_row_start=h_out_start*Sy-Py;
                in_h_block=(ohc-1)*Sy-Py_block+(Ky-1)+1;
                if(in_row_start+in_h_block>Hin) in_h_block=Hin-in_row_start;
            }
            conv_tile(in,wt,out,Hin,Win,CHin,CHout,Kx,Ky,Sx,Sy,Px,Py,
                      co0,cnt,h_out_start,ohc,in_row_start,in_h_block,Py_block);
            h_out_start+=ohc;
        }
    }
}

static int test_layer(const char*name,int Hin,int Win,int CHin,int CHout,int Kx,int Ky,int Sx,int Sy,int Px,int Py){
    int OW=(Win+2*Px-Kx)/Sx+1, OH=(Hin+2*Py-Ky)/Sy+1;
    int in_sz=CHin*Hin*Win, wt_sz=CHout*CHin*Ky*Kx, out_sz=CHout*OH*OW;
    signed char*in=malloc(in_sz), *wt=malloc(wt_sz);
    int*o1=malloc(out_sz*sizeof(int)), *o2=malloc(out_sz*sizeof(int));
    for(int i=0;i<in_sz;i++) in[i]=(signed char)((i*7+3)%127-63);
    for(int i=0;i<wt_sz;i++) wt[i]=(signed char)((i*13+5)%127-63);

    struct SplitPlan p=plan_conv_split(Hin,Win,CHin,CHout,Kx,Ky,Sx,Sy,Px,Py);
    conv_full(in,wt,o1,Hin,Win,CHin,CHout,Kx,Ky,Sx,Sy,Px,Py);
    conv_by_plan(in,wt,o2,Hin,Win,CHin,CHout,Kx,Ky,Sx,Sy,Px,Py,p);

    int err=0; for(int i=0;i<out_sz;i++) if(o1[i]!=o2[i]) err++;
    printf("%-18s CHin=%d CHout=%d %dx%d k%d  | 拆分:CHout %d趟(slice=%d,last=%d) Hout %d趟 method=%d | %s\n",
           name,CHin,CHout,Hin,Win,Kx, p.chout_split_times,p.chout_slice,p.chout_slice_last,
           p.hout_split_times,p.method, err==0?"✅ bit-exact":"❌ MISMATCH");
    free(in);free(wt);free(o1);free(o2);
    return err;
}

// 强制 Hout/CHout 拆分次数(覆盖 plan),专门压块内坐标/padding 路径
static int test_layer_force(const char*name,int Hin,int Win,int CHin,int CHout,int Kx,int Ky,int Sx,int Sy,int Px,int Py,
                            int force_chout_slice,int force_hsplit){
    int OW=(Win+2*Px-Kx)/Sx+1, OH=(Hin+2*Py-Ky)/Sy+1;
    int in_sz=CHin*Hin*Win, wt_sz=CHout*CHin*Ky*Kx, out_sz=CHout*OH*OW;
    signed char*in=malloc(in_sz), *wt=malloc(wt_sz);
    int*o1=malloc(out_sz*sizeof(int)), *o2=malloc(out_sz*sizeof(int));
    for(int i=0;i<in_sz;i++) in[i]=(signed char)((i*7+3)%127-63);
    for(int i=0;i<wt_sz;i++) wt[i]=(signed char)((i*13+5)%127-63);
    struct SplitPlan p=plan_conv_split(Hin,Win,CHin,CHout,Kx,Ky,Sx,Sy,Px,Py);
    if(force_chout_slice>0){
        p.chout_slice=force_chout_slice;
        p.chout_split_times=ceil_div(CHout,force_chout_slice);
        int rem=CHout%force_chout_slice; p.chout_slice_last=(rem==0)?force_chout_slice:ceil_div(rem,POUT)*POUT;
    }
    if(force_hsplit>1){
        int hf=ceil_div(OH,force_hsplit);
        p.hout_first=hf; p.hout_mid=hf;
        p.hout_split_times=ceil_div(OH,hf);
        p.hout_last=OH-hf*(p.hout_split_times-1);
    }
    conv_full(in,wt,o1,Hin,Win,CHin,CHout,Kx,Ky,Sx,Sy,Px,Py);
    conv_by_plan(in,wt,o2,Hin,Win,CHin,CHout,Kx,Ky,Sx,Sy,Px,Py,p);
    int err=0; for(int i=0;i<out_sz;i++) if(o1[i]!=o2[i]) err++;
    printf("%-18s CHin=%d CHout=%d %dx%d k%d s%d p%d | 强制 CHout %d趟 Hout %d趟 method=%d | %s\n",
           name,CHin,CHout,Hin,Win,Kx,Sy,Py, p.chout_split_times,p.hout_split_times,p.method,
           err==0?"✅ bit-exact":"❌ MISMATCH");
    free(in);free(wt);free(o1);free(o2);
    return err;
}

int main(){
    int e=0;
    printf("=== 智能拆分 vs 整层直算 bit-exact 验证 ===\n");
    // MNIST 层(不触发拆分,应 1 趟)
    e+=test_layer("conv1",28,28,1,8,3,3,1,1,1,1);
    e+=test_layer("conv2",14,14,16,16,3,3,1,1,1,1);
    e+=test_layer("FC1(1x1)",1,1,784,120,1,1,1,1,0,0);
    // 故意超缓存大层(触发 CHout 拆分)
    e+=test_layer("big-conv-CHout",16,16,256,512,3,3,1,1,1,1);
    e+=test_layer("big-conv-both",64,64,128,256,3,3,1,1,1,1);  // 大图+多通道(可能双维度)
    e+=test_layer("huge-fc",1,1,2048,1024,1,1,1,1,0,0);
    // 奇怪尺寸(非16倍数)验证:73输入/62输出 等
    e+=test_layer("odd-73x62",10,10,73,62,3,3,1,1,1,1);
    e+=test_layer("odd-65x129",20,20,65,129,3,3,1,1,1,1);
    e+=test_layer("odd-big73",32,32,73,200,3,3,1,1,1,1);  // 触发 CHout 2趟
    printf("--- 强制 Hout 分块(压块内坐标/padding,== driver run_convint8_batch Hout 语义)---\n");
    e+=test_layer_force("conv2 H2",14,14,16,16,3,3,1,1,1,1, 0,2);
    e+=test_layer_force("conv2 H3",14,14,16,16,3,3,1,1,1,1, 0,3);
    e+=test_layer_force("conv2 H7",14,14,16,16,3,3,1,1,1,1, 0,7);
    e+=test_layer_force("conv1 H4",28,28,1,8,3,3,1,1,1,1,   0,4);
    e+=test_layer_force("conv2 CHout32+H3",14,14,16,64,3,3,1,1,1,1, 32,3);  // 双维度
    e+=test_layer_force("k3s2p1 H3",17,17,8,8,3,3,2,2,1,1,  0,3);            // stride2 overlap
    printf("\n%s\n", e==0?"===== 全部 PASS =====":"##### 有 MISMATCH #####");
    return e?1:0;
}
