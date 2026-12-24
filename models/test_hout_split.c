// test_hout_split.c —— 纯C验证 Hout 分块的"硬件视角"地址/padding 逻辑。
//   关键:模拟硬件 fsm_dat 的 rd_feature_hin = h_local*Sy - Py_block + ky,
//         越界判据 = (hin<0) | (hin>=in_h_block)  (硬件 dat_buf_ctrl out_of_bound)。
//   每块只看到 [in_row_start, in_row_start+in_h_block) 这段输入(base 已偏移),块内行号从 0 起。
//   输出行 h_out_start..h_out_start+h_out_cnt-1 对应块内输出行 0..h_out_cnt-1。
//   验证:逐块算 == 整层直算(bit-exact)。Py_block: 首块=Py,其余=0;in_row_start 后续块=h_out_start*Sy-Py。
//   编译: gcc models/test_hout_split.c -o /tmp/hts && /tmp/hts
#include <stdio.h>
#include <stdlib.h>
typedef signed char i8;

static int clamp_i8(int v){return v<-128?-128:(v>127?127:v);}
static int requant(int a,int sh,int relu){int b=sh>0?(1<<(sh-1)):0;int s=(a+b)>>sh;if(relu&&s<0)s=0;return clamp_i8(s);}

// 整层直算(全局坐标 padding),含 requant 贴近硬件
static void conv_full(const i8*in,const i8*wt,i8*out,
        int Hin,int Win,int CHin,int CHout,int Kx,int Ky,int Sx,int Sy,int Px,int Py,int sh){
    int OW=(Win+2*Px-Kx)/Sx+1, OH=(Hin+2*Py-Ky)/Sy+1;
    for(int co=0;co<CHout;co++)for(int oh=0;oh<OH;oh++)for(int ow=0;ow<OW;ow++){
        long acc=0;
        for(int ci=0;ci<CHin;ci++)for(int ky=0;ky<Ky;ky++)for(int kx=0;kx<Kx;kx++){
            int ih=oh*Sy+ky-Py, iw=ow*Sx+kx-Px;
            if(ih<0||ih>=Hin||iw<0||iw>=Win)continue;
            acc+=(long)in[(ci*Hin+ih)*Win+iw]*wt[((co*CHin+ci)*Ky+ky)*Kx+kx];
        }
        out[(co*OH+oh)*OW+ow]=(i8)requant((int)acc,sh,1);
    }
}

// 单块"硬件视角":只用块内输入 [in_row_start, +in_h_block),块内行号 0..in_h_block-1。
static void conv_block(const i8*in,const i8*wt,i8*out,
        int Hin,int Win,int CHin,int CHout,int Kx,int Ky,int Sx,int Sy,int Px,int Py,int sh,
        int h_out_start,int h_out_cnt,int in_row_start,int in_h_block,int Py_block){
    int OW=(Win+2*Px-Kx)/Sx+1, OH=(Hin+2*Py-Ky)/Sy+1;
    for(int co=0;co<CHout;co++)
      for(int hl=0;hl<h_out_cnt;hl++){            // 块内输出行 0..h_out_cnt-1
        int oh_global=h_out_start+hl;
        for(int ow=0;ow<OW;ow++){
            long acc=0;
            for(int ci=0;ci<CHin;ci++)for(int ky=0;ky<Ky;ky++)for(int kx=0;kx<Kx;kx++){
                int ih_local=hl*Sy-Py_block+ky;   // 硬件块内坐标
                int iw=ow*Sx+kx-Px;
                if(ih_local<0||ih_local>=in_h_block||iw<0||iw>=Win)continue; // 硬件越界判据
                int ih_global=in_row_start+ih_local;
                acc+=(long)in[(ci*Hin+ih_global)*Win+iw]*wt[((co*CHin+ci)*Ky+ky)*Kx+kx];
            }
            out[(co*OH+oh_global)*OW+ow]=(i8)requant((int)acc,sh,1);
        }
      }
}

// 按 nblk 个 Hout 块切分(均分,验证地址/padding 逻辑)
static int test_hout(const char*name,int Hin,int Win,int CHin,int CHout,int Kx,int Ky,int Sx,int Sy,int Px,int Py,int sh,int nblk){
    int OW=(Win+2*Px-Kx)/Sx+1, OH=(Hin+2*Py-Ky)/Sy+1;
    int in_sz=CHin*Hin*Win, wt_sz=CHout*CHin*Ky*Kx, out_sz=CHout*OH*OW;
    i8*in=malloc(in_sz),*wt=malloc(wt_sz);
    i8*o1=malloc(out_sz),*o2=malloc(out_sz);
    for(int i=0;i<in_sz;i++)in[i]=(i8)((i*7+3)%101-50);
    for(int i=0;i<wt_sz;i++)wt[i]=(i8)((i*13+5)%17-8);
    for(int i=0;i<out_sz;i++)o2[i]=0x55;
    conv_full(in,wt,o1,Hin,Win,CHin,CHout,Kx,Ky,Sx,Sy,Px,Py,sh);

    int base_cnt=OH/nblk, rem=OH%nblk, h_out_start=0;
    for(int b=0;b<nblk;b++){
        int h_out_cnt=base_cnt+(b<rem?1:0);
        if(h_out_cnt<=0)continue;
        int Py_block=(b==0)?Py:0;
        int in_row_start, in_h_block;
        if(b==0){
            in_row_start=0;
            int last_local=(h_out_cnt-1)*Sy-Py_block+(Ky-1);
            in_h_block=last_local+1;
            if(in_h_block>Hin)in_h_block=Hin;
        }else{
            in_row_start=h_out_start*Sy-Py;            // 该块首输出行窗口最上行(全局)
            int last_local=(h_out_cnt-1)*Sy-Py_block+(Ky-1);
            in_h_block=last_local+1;
            if(in_row_start+in_h_block>Hin)in_h_block=Hin-in_row_start;
        }
        conv_block(in,wt,o2,Hin,Win,CHin,CHout,Kx,Ky,Sx,Sy,Px,Py,sh,
                   h_out_start,h_out_cnt,in_row_start,in_h_block,Py_block);
        h_out_start+=h_out_cnt;
    }
    int err=0,first=-1;for(int i=0;i<out_sz;i++)if(o1[i]!=o2[i]){err++;if(first<0)first=i;}
    printf("%-22s %dx%d CHin=%d CHout=%d k%d s%d p%d  nblk=%d | %s",
           name,Hin,Win,CHin,CHout,Kx,Sy,Py,nblk, err==0?"OK bit-exact":"MISMATCH");
    if(err)printf(" (%d diff, first idx %d: ref=%d got=%d)",err,first,o1[first],o2[first]);
    printf("\n");
    free(in);free(wt);free(o1);free(o2);
    return err;
}

int main(){
    int e=0;
    printf("=== Hout 分块(硬件视角块内坐标/padding)bit-exact 验证 ===\n");
    e+=test_hout("conv2 split2",14,14,16,16,3,3,1,1,1,1,8,2);
    e+=test_hout("conv2 split3",14,14,16,16,3,3,1,1,1,1,8,3);
    e+=test_hout("conv2 split7",14,14,16,16,3,3,1,1,1,1,8,7);
    e+=test_hout("conv2 split14",14,14,16,16,3,3,1,1,1,1,8,14);
    e+=test_hout("conv1 split2",28,28,1,8,3,3,1,1,1,1,8,2);
    e+=test_hout("conv1 split4",28,28,1,8,3,3,1,1,1,1,8,4);
    e+=test_hout("k3s2p0 split2",16,16,8,8,3,3,2,2,0,0,8,2);
    e+=test_hout("k3s2p1 split3",17,17,8,8,3,3,2,2,1,1,8,3);
    e+=test_hout("big 64x64",64,64,16,16,3,3,1,1,1,1,8,5);
    printf("\n%s\n", e==0?"===== Hout 分块全部 PASS =====":"##### 有 MISMATCH #####");
    return e?1:0;
}
