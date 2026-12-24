//-----------------------------------------------------------------
// acc_reg14_fix_test.c —— i8_out_pack 多对 + 多 stripe 输出顺序 bit-exact 自检。
//
//   验证 Activation_wdma 的输出顺序(条外对内流):
//     CASE A: CHOUT=32(2 对 pair), H=W=4 → 16 像素 = 2 stripe。CHOUT_SPLIT_MINUS1=0 单趟。
//             = 多 stripe + 多 pair 同时(最易错的组合)。vs CPU 参考须 bit-exact。
//     CASE B: CHOUT=64(4 对), CHOUT_SPLIT_MINUS1=0 单趟(4 对 + 2 stripe)。vs CPU。
//     CASE C: CHOUT=64, CHOUT_SPLIT_MINUS1=1(拆2趟,每趟 32ch=2 对,多 stripe)。vs CPU。
//     CASE D: CHOUT=64, CHOUT_SPLIT_MINUS1=3(拆4趟,每趟 16ch=1 对,多 stripe)。vs CPU。
//
//   完全自包含,跑在 tb_soc_pool(aivado_acc_flat)上。
//-----------------------------------------------------------------
#include "../bm.h"

typedef signed char i8;

#include "acc_addr_map.h"   // 窗口号的唯一来源(交付 SoC 的默认值;导出工程用它自己的那份)
#include "acc_csr.h"         // 各算子寄存器表 + 访问宏(B4)

#define C8_TOUT 8
#define C8_TIN  16
#define C8_PIN  (2*C8_TOUT)
#define C8_POUT (2*C8_TOUT)
#define C8_WTDW 8

#define A_CONV_IN   0x80100000u
#define A_WT        0x80300000u
#define A_OUT_A     0x80500000u
#define A_OUT_B     0x80700000u
#define A_OUT_C     0x80900000u
#define A_OUT_D     0x80B00000u

static inline void ci_in_put(uint32_t base,int H,int W,int ci,int h,int w,i8 v){
    unsigned a=base+((unsigned)(ci/C8_TOUT)*H*W+h*W+w)*C8_PIN+(ci%C8_TOUT);
    *(volatile i8*)a=v;
}
static inline i8 ci_out_get(uint32_t base,int H,int W,int co,int h,int w){
    unsigned a=base+((unsigned)(co/C8_POUT)*H*W+h*W+w)*C8_POUT+(co%C8_POUT);
    return *(volatile i8*)a;
}

#define CI_REG16(relu,shift)  ( ((unsigned)(relu)&1u) | (((unsigned)(shift)&0x1Fu)<<2) )

static const i8 *_ci_wsrc;

static void pack_weights(int CHIN,int CHOUT,int ky,int kx){
    int CHOUT_PAD=((CHOUT+C8_POUT-1)/C8_POUT)*C8_POUT;
    int WT_CHIN_DT_TIN=((CHIN+C8_TIN-1)/C8_TIN);
    int TIN_DT=(C8_TIN+C8_TOUT-1)/C8_TOUT;
    int CHOUT_DT=(CHOUT_PAD+C8_TOUT-1)/C8_TOUT;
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

static void run_layer(int CHIN,int CHOUT,int H,int W,int shift,int ky,int kx,int py,int px,
                      int reg14,uint32_t out_base){
    int CHIN_PAD=((CHIN+C8_TIN-1)/C8_TIN)*C8_TIN;
    int CHOUT_PAD=((CHOUT+C8_POUT-1)/C8_POUT)*C8_POUT;
    int WT_CHIN_DT_TIN=((CHIN+C8_TIN-1)/C8_TIN);
    int WT_BITS=ky*kx*CHOUT_PAD*(WT_CHIN_DT_TIN*C8_TIN)*C8_WTDW;
    int WOUT=W, HOUT=H;
    dcache_flush();
    CONVI8_WR(CHIN, CHIN_PAD); CONVI8_WR(WIN, W); CONVI8_WR(HIN, H); CONVI8_WR(WOUT, WOUT); CONVI8_WR(HOUT, HOUT);
    CONVI8_WR(CHOUT, CHOUT_PAD); CONVI8_WR(EFFECT_PIXEL, WOUT*HOUT);
    CONVI8_WR(IN_BASE, A_CONV_IN); CONVI8_WR(WT_BASE, A_WT); CONVI8_WR(WT_SIZE_BITS, WT_BITS); CONVI8_WR(OUT_BASE, out_base);
    CONVI8_WR(CHOUT_SPLIT_MINUS1, reg14);
    CONVI8_WR(ACT, CI_REG16(1,shift));
    
    CONVI8_WR(PAD, ACC_FLD(CONVI8_PY, py) | ACC_FLD(CONVI8_PX, px)); CONVI8_WR(STRIDE, 0x101); CONVI8_WR(KERNEL, ACC_FLD(CONVI8_KX, kx) | ACC_FLD(CONVI8_KY, ky));
    CONVI8_WR(REUSE, 0); CONVI8_WR(BN_BASE, 0); CONVI8_WR(RESADD_BASE, 0); CONVI8_WR(POST_RELU, 0);
    CONVI8_WR(IN_SURFACE_STRIDE, C8_PIN*W*H);  CONVI8_WR(IN_LINE_STRIDE, C8_PIN*W);
    CONVI8_WR(OUT_SURFACE_STRIDE, C8_POUT*WOUT*HOUT); CONVI8_WR(OUT_LINE_STRIDE, C8_POUT*WOUT);
    CONVI8_WR(LAUNCH, 0x11F); CONVI8_START(CONVI8_SUBFUNC_CONV);
    int to=80000000; uint32_t rd=0;
    while(rd!=1&&--to>0) rd=CONVI8_DONE();
    if(to<=0) uart_puts(" [TIMEOUT]\n");
    dcache_invalidate();
}

#define CHIN   16
#define H      4
#define W      4
#define KY     3
#define KX     3
#define PY     1
#define PX     1
#define SHIFT  8
#define MAXCHOUT 64

static i8 g_wt[MAXCHOUT*CHIN*KY*KX];
static i8 g_in[CHIN*H*W];
static i8 g_ref[MAXCHOUT*H*W];

static int prng=12345;
static int rnd(void){ prng = prng*1103515245 + 12345; return (prng>>16)&0x7fff; }
static int clamp_i8(int v){ return v<-128?-128:(v>127?127:v); }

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
            if(sh<0) sh=0;
            g_ref[(co*H_+h)*W_+w]=(i8)clamp_i8(sh);
        }
}

static void print_int(int x){
    char b[16]; int m=0; if(x<0){uart_puts("-");x=-x;}
    if(x==0){uart_puts("0");return;}
    char t[16]; int q=0; while(x){t[q++]='0'+x%10;x/=10;} while(q)b[m++]=t[--q]; b[m]=0;
    uart_puts(b);
}

static int cmp_report(const char*tag,uint32_t out_base,int CHOUT_){
    int mism=0,fco=-1,fh=-1,fw=-1,rv=0,hv=0;
    for(int co=0;co<CHOUT_;co++)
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
    return mism;
}

// 重造一层(输入/权重/CPU参考)给定 CHOUT,跑一个 CHOUT_SPLIT_MINUS1(参数名 reg14 = 该字段在 convint8 旧编号里的寄存器号)趟,比对。
static int do_case(const char*tag,int CHOUT,int reg14,uint32_t out_base){
    prng=12345;
    for(int ci=0;ci<CHIN;ci++)
      for(int h=0;h<H;h++)
        for(int w=0;w<W;w++){
            i8 v=(i8)((rnd()%41)-20);
            ci_in_put(A_CONV_IN,H,W,ci,h,w,v);
            g_in[(ci*H+h)*W+w]=v;
        }
    for(int i=0;i<CHOUT*CHIN*KY*KX;i++) g_wt[i]=(i8)((rnd()%41)-20);
    _ci_wsrc=g_wt;
    pack_weights(CHIN,CHOUT,KY,KX);
    conv_cpu(CHIN,CHOUT,H,W,KY,KX,PY,PX,SHIFT);
    dcache_flush();
    run_layer(CHIN,CHOUT,H,W,SHIFT,KY,KX,PY,PX, reg14, out_base);
    dcache_invalidate();
    return cmp_report(tag,out_base,CHOUT);
}

int main(void){
    uart_puts("\n==== reg14 pack-order FIX bit-exact self-test ====\n");
    REG32(ACC_CSR_BASE, ACC_MODEL_SW) = 0;

    int fail=0;
    // CASE A: CHOUT=32, CHOUT_SPLIT_MINUS1=0 单趟 = 2 pair + 2 stripe(最易错的组合)
    uart_puts("CASE A: CHOUT=32 reg14=0 (single trip, 2 pair, 2 stripe)\n");
    fail += do_case("A CHOUT=32 reg14=0", 32, 0, A_OUT_A);
    // CASE B: CHOUT=64, CHOUT_SPLIT_MINUS1=0 单趟 = 4 pair + 2 stripe
    uart_puts("CASE B: CHOUT=64 reg14=0 (single trip, 4 pair, 2 stripe)\n");
    fail += do_case("B CHOUT=64 reg14=0", 64, 0, A_OUT_B);
    // CASE C: CHOUT=64, CHOUT_SPLIT_MINUS1=1 拆2趟,每趟2 pair,多 stripe
    uart_puts("CASE C: CHOUT=64 reg14=1 (2 trips x 32ch=2 pair)\n");
    fail += do_case("C CHOUT=64 reg14=1", 64, 1, A_OUT_C);
    // CASE D: CHOUT=64, CHOUT_SPLIT_MINUS1=3 拆4趟,每趟1 pair,多 stripe
    uart_puts("CASE D: CHOUT=64 reg14=3 (4 trips x 16ch=1 pair)\n");
    fail += do_case("D CHOUT=64 reg14=3", 64, 3, A_OUT_D);

    uart_puts("==== result: ");
    if(fail==0) uart_puts("ALL PASS (bit-exact)\n");
    else { uart_puts("FAIL total mismatch="); print_int(fail); uart_puts("\n"); }
    uart_puts("==== reg14 fix self-test end ====\n");
    for(;;){}
    return 0;
}
