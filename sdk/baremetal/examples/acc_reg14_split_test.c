//-----------------------------------------------------------------
// acc_reg14_split_test.c —— CHOUT_SPLIT_MINUS1(旧 convint8 reg14)硬件 CHout 拆分自检(bit-exact)。
//
//   单层 convint8(k3 p1 s1 ReLU shift=8),CHIN=16, CHOUT=32(= 4 个 Tout=8 组 = 2 个 POUT=16 组)。
//   golden: CHOUT_SPLIT_MINUS1=0 一趟算全 32 通道(已验证可跑:i8_out_pack 多对循环)。
//   test  : CHOUT_SPLIT_MINUS1=1,硬件内部 split_seq_fsm 拆 2 趟(每趟 16 通道),driver 只配整层 + 写 CHOUT_SPLIT_MINUS1=1 + 发一次启动。
//   CPU 读回两份输出,逐字节比对 → 必须 bit-exact。
//
//   完全自包含(CPU 造输入/权重、跑硬件、比对),跑在 tb_soc_pool(aivado_acc_flat)上,不需 tb cosim。
//-----------------------------------------------------------------
#include "../bm.h"

typedef signed char i8;

#include "acc_addr_map.h"   // 窗口号的唯一来源(交付 SoC 的默认值;导出工程用它自己的那份)
#include "acc_csr.h"         // 各算子寄存器表 + 访问宏(B4)

#define C8_TOUT 8
#define C8_TIN  16
#define C8_PIN  (2*C8_TOUT)     // 输入像素槽 16 字节(低 8 放 8 个 INT8)
#define C8_POUT (2*C8_TOUT)     // 输出像素槽 32 字节(紧密 2*Tout=16 个 INT8)
#define C8_WTDW 8

// DRAM 工作区
#define A_CONV_IN   0x80100000u
#define A_WT        0x80300000u
#define A_OUT_GOLD  0x80500000u   // CHOUT_SPLIT_MINUS1=0 输出
#define A_OUT_T1    0x80700000u   // CHOUT_SPLIT_MINUS1=1 (2 trips) 输出
#define A_OUT_T3    0x80900000u   // CHOUT_SPLIT_MINUS1=3 (4 trips) 输出

// convint8 输入布局: base+((ci/Tout)*H*W+h*W+w)*PIN+(ci%Tout)
static inline void ci_in_put(uint32_t base,int H,int W,int ci,int h,int w,i8 v){
    unsigned a=base+((unsigned)(ci/C8_TOUT)*H*W+h*W+w)*C8_PIN+(ci%C8_TOUT);
    *(volatile i8*)a=v;
}
// convint8 输出布局(POUT=32 紧密): base+((co/POUT)*H*W+h*W+w)*POUT+(co%POUT)
static inline i8 ci_out_get(uint32_t base,int H,int W,int co,int h,int w){
    unsigned a=base+((unsigned)(co/C8_POUT)*H*W+h*W+w)*C8_POUT+(co%C8_POUT);
    return *(volatile i8*)a;
}

#define CI_REG16(relu,shift)  ( ((unsigned)(relu)&1u) | (((unsigned)(shift)&0x1Fu)<<2) )

static const i8 *_ci_wsrc;   // 当前层权重源(co-major: w[(co*CHIN+chin)*ky+y)*kx+x])

// 打整层权重(全 CHOUT)到 A_WT,co-major 子集连续排(== run_convint8_batch 的打包顺序)。
//   CHOUT_SPLIT_MINUS1 拆分时硬件按 chout-major 子集连续读:trip0 读前半(cog 0..),trip1 读后半。
static void pack_weights(int CHIN,int CHOUT,int ky,int kx){
    int CHIN_PAD=((CHIN+C8_TIN-1)/C8_TIN)*C8_TIN;
    int CHOUT_PAD=((CHOUT+C8_POUT-1)/C8_POUT)*C8_POUT;
    int WT_CHIN_DT_TIN=((CHIN+C8_TIN-1)/C8_TIN);
    int TIN_DT=(C8_TIN+C8_TOUT-1)/C8_TOUT;
    int CHOUT_DT=(CHOUT_PAD+C8_TOUT-1)/C8_TOUT;
    (void)CHIN_PAD;
    volatile i8 *wt=(volatile i8*)A_WT; unsigned addr=0;
    for(int cog=0;cog<CHOUT_DT;cog++)
     for(int cig=0;cig<WT_CHIN_DT_TIN;cig++)
      for(int y=0;y<ky;y++) for(int x=0;x<kx;x++)
       for(int tout=0;tout<C8_TOUT;tout++)
        for(int tio=0;tio<TIN_DT;tio++){
            for(int lane=0;lane<C8_TOUT;lane++){
                int tin=tio*C8_TOUT+lane, lchout=cog*C8_TOUT+tout, chin=cig*C8_TIN+tin;
                i8 w=(lchout<CHOUT && chin<CHIN)? _ci_wsrc[((lchout*CHIN+chin)*ky+y)*kx+x] : 0;
                wt[addr+lane]=w;
            }
            addr+=C8_TOUT;
        }
}

// 跑一次整层 conv:CHIN/CHOUT, H/W, k3 p1 s1, ReLU, shift。参数 reg14 = CHOUT_SPLIT_MINUS1 = split_times-1(参数名 = 该字段在 convint8 旧编号里的寄存器号)。
//   不拆 Hout(整层一块)。输出写到 out_base。
static void run_layer(int CHIN,int CHOUT,int H,int W,int shift,int ky,int kx,int py,int px,
                      int reg14,uint32_t out_base){
    int CHIN_PAD=((CHIN+C8_TIN-1)/C8_TIN)*C8_TIN;
    int CHOUT_PAD=((CHOUT+C8_POUT-1)/C8_POUT)*C8_POUT;
    int WT_CHIN_DT_TIN=((CHIN+C8_TIN-1)/C8_TIN);
    int WT_BITS=ky*kx*CHOUT_PAD*(WT_CHIN_DT_TIN*C8_TIN)*C8_WTDW;
    int WOUT=W, HOUT=H;          // p1 s1 k3 → 同尺寸
    dcache_flush();
    CONVI8_WR(CHIN, CHIN_PAD); CONVI8_WR(WIN, W); CONVI8_WR(HIN, H); CONVI8_WR(WOUT, WOUT); CONVI8_WR(HOUT, HOUT);
    CONVI8_WR(CHOUT, CHOUT_PAD); CONVI8_WR(EFFECT_PIXEL, WOUT*HOUT);
    CONVI8_WR(IN_BASE, A_CONV_IN); CONVI8_WR(WT_BASE, A_WT); CONVI8_WR(WT_SIZE_BITS, WT_BITS); CONVI8_WR(OUT_BASE, out_base);
    CONVI8_WR(CHOUT_SPLIT_MINUS1, reg14); // CHout_Split_Times_minus1
    CONVI8_WR(ACT, CI_REG16(1,shift));
    
    CONVI8_WR(PAD, ACC_FLD(CONVI8_PY, py) | ACC_FLD(CONVI8_PX, px)); CONVI8_WR(STRIDE, 0x101); CONVI8_WR(KERNEL, ACC_FLD(CONVI8_KX, kx) | ACC_FLD(CONVI8_KY, ky));
    CONVI8_WR(REUSE, 0); CONVI8_WR(BN_BASE, 0); CONVI8_WR(RESADD_BASE, 0); CONVI8_WR(POST_RELU, 0);
    CONVI8_WR(IN_SURFACE_STRIDE, C8_PIN*W*H);  CONVI8_WR(IN_LINE_STRIDE, C8_PIN*W);         // 输入 surface/line
    CONVI8_WR(OUT_SURFACE_STRIDE, C8_POUT*WOUT*HOUT); CONVI8_WR(OUT_LINE_STRIDE, C8_POUT*WOUT); // 输出 surface/line
    CONVI8_WR(LAUNCH, 0x11F); CONVI8_START(CONVI8_SUBFUNC_CONV);
    int to=80000000; uint32_t rd=0;
    while(rd!=1&&--to>0) rd=CONVI8_DONE();
    if(to<=0) uart_puts(" [TIMEOUT]\n");
    dcache_invalidate();
}

#define CHIN   16
#define CHOUT  64          // CHout_div_Tout=8, CHout_div_2Tout=4 → 可拆 split_times=1/2/4
#define H      4
#define W      4
#define KY     3
#define KX     3
#define PY     1
#define PX     1
#define SHIFT  8

static i8 g_wt[CHOUT*CHIN*KY*KX];
static i8 g_in[CHIN*H*W];          // CPU 参考用输入副本
static i8 g_ref[CHOUT*H*W];        // CPU 参考输出

static int prng=12345;
static int rnd(void){ prng = prng*1103515245 + 12345; return (prng>>16)&0x7fff; }

static int clamp_i8(int v){ return v<-128?-128:(v>127?127:v); }
// CPU 参考:k3 p1 s1, ReLU, requant=(acc + (1<<(shift-1)))>>shift 饱和。
static void conv_cpu(int CHIN_,int CHOUT_,int H_,int W_,int ky,int kx,int py,int px,int shift){
    for(int co=0;co<CHOUT_;co++)
      for(int h=0;h<H_;h++)
        for(int w=0;w<W_;w++){
            int acc=0;
            for(int ci=0;ci<CHIN_;ci++)
              for(int y=0;y<ky;y++)
                for(int x=0;x<kx;x++){
                    int ih=h*1-py+y, iw=w*1-px+x;
                    if(ih<0||ih>=H_||iw<0||iw>=W_) continue;
                    acc += g_in[(ci*H_+ih)*W_+iw]*g_wt[((co*CHIN_+ci)*ky+y)*kx+x];
                }
            int bias=shift>0?(1<<(shift-1)):0;
            int sh=(acc+bias)>>shift;
            if(sh<0) sh=0;             // ReLU
            g_ref[(co*H_+h)*W_+w]=(i8)clamp_i8(sh);
        }
}

static void print_int(int x){
    char b[16]; int m=0; if(x<0){uart_puts("-");x=-x;}
    if(x==0){uart_puts("0");return;}
    char t[16]; int q=0; while(x){t[q++]='0'+x%10;x/=10;} while(q)b[m++]=t[--q]; b[m]=0;
    uart_puts(b);
}
// 比对硬件输出(out_base)与 CPU 参考 g_ref,打印 mismatch 数 + 首个差异。
static void cmp_report(const char*tag,uint32_t out_base){
    int mism=0,fco=-1,fh=-1,fw=-1,rv=0,hv=0;
    for(int co=0;co<CHOUT;co++)
      for(int h=0;h<H;h++)
        for(int w=0;w<W;w++){
            i8 hb=ci_out_get(out_base,H,W,co,h,w);
            i8 rb=g_ref[(co*H+h)*W+w];
            if(hb!=rb){ if(mism==0){fco=co;fh=h;fw=w;rv=rb;hv=hb;} mism++; }
        }
    uart_puts("  ["); uart_puts(tag); uart_puts("] ");
    if(mism==0){ uart_puts("MATCH (0 mismatch)\n"); }
    else{
        uart_puts("MISMATCH="); print_int(mism);
        uart_puts(" first co="); print_int(fco);
        uart_puts(" h="); print_int(fh);
        uart_puts(" w="); print_int(fw);
        uart_puts(" ref="); print_int(rv);
        uart_puts(" hw="); print_int(hv);
        uart_puts("\n");
    }
}

int main(void){
    uart_puts("\n==== reg14 CHout-split bit-exact self-test ====\n");
    REG32(ACC_CSR_BASE, ACC_MODEL_SW) = 0;

    // 造输入(伪随机 INT8 小范围,避免大量饱和掩盖差异)
    for(int ci=0;ci<CHIN;ci++)
      for(int h=0;h<H;h++)
        for(int w=0;w<W;w++){
            i8 v=(i8)((rnd()%41)-20);
            ci_in_put(A_CONV_IN,H,W,ci,h,w,v);
            g_in[(ci*H+h)*W+w]=v;
        }
    // 造权重(co-major)
    for(int i=0;i<CHOUT*CHIN*KY*KX;i++) g_wt[i]=(i8)((rnd()%41)-20);
    _ci_wsrc=g_wt;
    pack_weights(CHIN,CHOUT,KY,KX);
    conv_cpu(CHIN,CHOUT,H,W,KY,KX,PY,PX,SHIFT);   // CPU 参考
    dcache_flush();

    // CHOUT=64: CHout_div_2Tout=4 → CHOUT_SPLIT_MINUS1=1(拆2趟,每趟32) / =3(拆4趟,每趟16)
    uart_puts("run reg14=1 (hw split 2 trips)...\n");
    run_layer(CHIN,CHOUT,H,W,SHIFT,KY,KX,PY,PX, 1, A_OUT_T1);
    uart_puts("  done.\n");
    uart_puts("run reg14=3 (hw split 4 trips)...\n");
    run_layer(CHIN,CHOUT,H,W,SHIFT,KY,KX,PY,PX, 3, A_OUT_T3);
    uart_puts("  done.\n");

    dcache_invalidate();
    cmp_report("reg14=1 (2 trips) vs CPU", A_OUT_T1);
    cmp_report("reg14=3 (4 trips) vs CPU", A_OUT_T3);
    uart_puts("==== reg14 self-test end ====\n");
    for(;;){}
    return 0;
}
