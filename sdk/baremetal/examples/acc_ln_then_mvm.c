//-----------------------------------------------------------------
// acc_ln_then_mvm.c
//-----------------------------------------------------------------
// Minimal reproducer for the Tout16 "LN -> MVM deadlock" bug.
//   1) run ONE hardware LayerNorm  (ln window, LN_WR / LN_START)
//   2) immediately run ONE hardware MVM (afterF2W)
// No intermediate markers between LN-done and MVM-start (must match the
// "clean" driver so the deadlock reproduces).  Prints only at the very
// start and after MVM (which never comes if MVM hangs).
//
// Layouts are the Tout-parameterized versions of acc_layernorm_verify.c and
// acc_mvm_verify.c.  Build with -DTOUT=16 to match RTL MATRIX_TOUT_T16.
//
//   TOUT           = array width (8 or 16)
//   PIXEL_DATA_BYTES = MATRIX_AXI_DAT_WIDTH/8 = MAX_DW(16b=2B) * TOUT = TOUT*2
//
// CSR access goes through the ln / gemm windows (LN_WR / GEMM_WR, acc_csr.h),
// the same way as the driver_hs / tinystories programs.
//-----------------------------------------------------------------
#include "../bm.h"

#ifndef TOUT
#define TOUT 8
#endif
#define PIXEL_DATA_BYTES (TOUT*2)     // FP16 slot bytes per pixel = MATRIX_AXI_DAT_WIDTH/8

#include "acc_addr_map.h"   // 窗口号的唯一来源(交付 SoC 的默认值;导出工程用它自己的那份)
#include "acc_csr.h"         // 各算子寄存器表 + 访问宏(B4)

typedef unsigned short u16;
static u16 float_to_half(float f){
    unsigned s=0; if(f<0){s=1;f=-f;} if(f==0.0f) return (u16)(s<<15);
    int e=0; while(f>=2.0f){f/=2.0f;e++;} while(f<1.0f){f*=2.0f;e--;}
    int exp=e+15; if(exp<=0) return (u16)(s<<15); if(exp>=31) return (u16)((s<<15)|(0x1f<<10));
    unsigned m=(unsigned)((f-1.0f)*1024.0f+0.5f); if(m>=1024){m=0;exp++;}
    return (u16)((s<<15)|((exp&0x1f)<<10)|(m&0x3ff));
}
// IEEE-754 float -> FP20 (1-6-13)
static uint32_t f2u(float f){ union{float f; uint32_t u;}t; t.f=f; return t.u; }
static uint32_t real_to_FP20(uint32_t i){
    uint32_t s=(i>>31)&1,e=(i>>23)&0xff,fr=i&0x7fffff,oe,om,C,r,m0,m1;
    if(e<84){s=0;oe=0;om=0;}
    else if(e>=159){oe=0x3e;om=0x1fff;}
    else{ if(e>=97){oe=e-96; C=(fr>>9)&1; om=((C?fr+0x400:fr)>>10)&0x1fff;}
          else{oe=0; r=97-e; m0=(1u<<23)|fr; C=(m0>>(9+r))&1; m1=C?(m0>>r)+0x400:(m0>>r); om=(m1>>10)&0x1fff;} }
    return ((s&1)<<19)|((oe&0x3f)<<13)|(om&0x1fff);
}

//======================= LayerNorm ==============================
// Dimensions chosen to MATCH the real board workload (TinyStories hw_layernorm):
//   CHIN = D = 256  -> chin_dt = 256/TOUT (=16 @T16), ch_burst_m1 = (D/4)>>5 = 2.
//   D=256 means a multi-burst channel read (ch_burst_m1>0); CHIN=32 (ch_burst_m1=0) does not hang.
//   ch_burst_m1 itself has no RTL reader and no register in the B4 CSR map, so it is not the
//   trigger; LN_CH_BURST_M1 below only documents the shape.
#ifndef LN_CHIN
#define LN_CHIN  256
#endif
#define LN_CHOUT LN_CHIN
#ifndef LN_ROWS
#define LN_ROWS  64
#endif
#define LN_CHIN_DIV_TOUT  ((LN_CHIN  + TOUT - 1)/TOUT)
#define LN_CHOUT_DIV_TOUT ((LN_CHOUT + TOUT - 1)/TOUT)
// LN_NUM_PER_AXI_DW = 128/(2*LN_DW) = 4 (128b gamma/bias slot, Tout-independent).
#define LN_CH_BURST_M1  ((unsigned)((LN_CHIN/(128/(2*16)))>>5))   // D=256 -> 2

#define LN_DAT_IN_BASE  0x80100000u
#define LN_WT_BASE      0x80300000u
#define LN_DAT_OUT_BASE 0x80500000u

#define LN_IN_LINE_STRIDE     (LN_ROWS * PIXEL_DATA_BYTES)
#define LN_IN_SURFACE_STRIDE  (LN_ROWS * PIXEL_DATA_BYTES)
#define LN_OUT_LINE_STRIDE    (LN_ROWS * PIXEL_DATA_BYTES)
#define LN_OUT_SURFACE_STRIDE (LN_ROWS * PIXEL_DATA_BYTES)

static void ln_map_put(uint32_t base,int w,int ch,u16 v){
    unsigned off=(ch/TOUT)*LN_IN_SURFACE_STRIDE + w*PIXEL_DATA_BYTES + (ch%TOUT)*2;
    *(volatile u16*)(base+off)=v;
}
// LN weight: row sel 0=gamma,1=bias ; group (ch/Tout); lane (ch%Tout).
// slot = one PIXEL_DATA_BYTES-wide element (16B @T8 / 32B @T16).
static void ln_wt_put(int sel,int ch,u16 v){
    unsigned slot=(unsigned)sel*LN_CHOUT_DIV_TOUT + (ch/TOUT);
    *(volatile u16*)(LN_WT_BASE + slot*PIXEL_DATA_BYTES + (ch%TOUT)*2)=v;
}

static void ln_prepare(void){
    for(int ch=0;ch<LN_CHIN;ch++){
        float gamma=0.5f + (float)(ch%4)*0.25f;
        float beta =(float)((ch%3)-1)*0.1f;
        ln_wt_put(0,ch,float_to_half(gamma));
        ln_wt_put(1,ch,float_to_half(beta));
    }
    for(int w=0;w<LN_ROWS;w++)
        for(int ch=0;ch<LN_CHIN;ch++){
            float x=(float)(((w*13+ch*7)%128))/256.0f;
            ln_map_put(LN_DAT_IN_BASE,w,ch,float_to_half(x));
        }
    for(int i=0;i<LN_ROWS*LN_CHIN_DIV_TOUT*PIXEL_DATA_BYTES/4+256;i++)
        *(volatile uint32_t*)(LN_DAT_OUT_BASE+i*4)=0;
}

static int run_ln(void){
    uint32_t rdata=0;
    uint32_t recipCH = real_to_FP20(f2u(1.0f/(float)LN_CHIN));
    LN_WR(GB_BASE, LN_WT_BASE);
    LN_WR(IN_BASE, LN_DAT_IN_BASE);
    LN_WR(IN_GSTRIDE, LN_IN_SURFACE_STRIDE);
    LN_WR(OUT_BASE, LN_DAT_OUT_BASE);
    LN_WR(OUT_GSTRIDE, LN_OUT_SURFACE_STRIDE);
    LN_WR(N, LN_CHIN);
    LN_WR(M, LN_ROWS);
    LN_WR(M_VALID, LN_ROWS);
    LN_WR(INV_N, recipCH);
    // multi-burst channel read (D=256 -> 2)
    LN_WR(NORM, 0);       // 0 = LayerNorm(RMSNorm 写 LN_RMS_MASK)
    LN_START(LN_SUBFUNC_NORM);    // LN_start
    int timeout=10000000;
    while(rdata!=1 && --timeout>0) rdata=LN_DONE();
    return timeout>0;
}

//========================== MVM =================================
// Larger reduction (cin) so the weight-read burst_len is big enough to exceed a
//   leaked credit (<32).  Real transformer QKV proj: reduction ~D=256, cout=D.
#ifndef MVM_TOKEN
#define MVM_TOKEN     64          // reduction length (feature/weight rows)
#endif
#define MVM_LAST_TOKEN 0
#define MVM_HEIGHT    (MVM_TOKEN - MVM_LAST_TOKEN)
#define MVM_WIDTH_IN  MVM_TOKEN
#ifndef MVM_WIDTH_OUT
#define MVM_WIDTH_OUT 16
#endif
#define MVM_CHIN   (((MVM_WIDTH_IN  + TOUT-1)/TOUT)*TOUT)
#define MVM_CHOUT  (((MVM_WIDTH_OUT + TOUT-1)/TOUT)*TOUT)
#define MVM_CHIN_DIV_TOUT  ((MVM_CHIN  + TOUT-1)/TOUT)
#define MVM_CHOUT_DIV_TOUT ((MVM_CHOUT + TOUT-1)/TOUT)
#define MVM_WT_CHIN  MVM_TOKEN
#define MVM_WT_CHOUT MVM_WIDTH_OUT
#define MVM_WT_CHOUT_DIV_TOUT ((MVM_WT_CHOUT + TOUT-1)/TOUT)

#define MVM_DAT_IN_BASE   0x80700000u
#define MVM_WT_BASE       0x80900000u
#define MVM_DAT_OUT_BASE  0x80b00000u

#define MVM_DAT_IN_HEAD_STRIDE   (PIXEL_DATA_BYTES * MVM_HEIGHT * 1 * MVM_CHIN_DIV_TOUT)
#define MVM_DAT_IN_LINE_STRIDE   (PIXEL_DATA_BYTES * MVM_HEIGHT * 1)
#define MVM_WT_IN_HEAD_STRIDE    (PIXEL_DATA_BYTES * MVM_WT_CHIN * MVM_WT_CHOUT_DIV_TOUT)
#define MVM_WT_IN_LINE_STRIDE    (PIXEL_DATA_BYTES * MVM_WT_CHIN)
#define MVM_DAT_OUT_HEAD_STRIDE  (PIXEL_DATA_BYTES * MVM_HEIGHT * 1 * MVM_CHOUT_DIV_TOUT)
#define MVM_DAT_OUT_LINE_STRIDE  (PIXEL_DATA_BYTES * MVM_HEIGHT * 1)

static void mvm_feat_put(int win,int chin,u16 v){
    unsigned mem = (unsigned)(chin/TOUT)*MVM_HEIGHT + win;
    *(volatile u16*)(MVM_DAT_IN_BASE + mem*PIXEL_DATA_BYTES + (chin%TOUT)*2)=v;
}
static void mvm_wt_put(int chin,int chout,u16 v){
    unsigned mem = (unsigned)(chout/TOUT)*MVM_WT_CHIN + chin;
    *(volatile u16*)(MVM_WT_BASE + mem*PIXEL_DATA_BYTES + (chout%TOUT)*2)=v;
}

static void mvm_prepare(void){
    for(int ci=0;ci<MVM_TOKEN;ci++)
        for(int co=0;co<MVM_WIDTH_OUT;co++){
            float w=(float)(((ci*3+co*5)%16))/16.0f - 0.5f;
            mvm_wt_put(ci,co,float_to_half(w));
        }
    for(int win=0;win<MVM_HEIGHT;win++)
        for(int ci=0;ci<MVM_TOKEN;ci++){
            float x=(float)(((win*7+ci*3)%16))/16.0f;
            mvm_feat_put(win,ci,float_to_half(x));
        }
    for(int i=0;i<MVM_HEIGHT*PIXEL_DATA_BYTES/4 + 64;i++)
        *(volatile uint32_t*)(MVM_DAT_OUT_BASE+i*4)=0;
}

static int run_mvm(void){
    uint32_t rdata=0;
    uint32_t head_cfg = (0u<<16) | 1u;   // 1 批(heads = 1);位 [15:8] 不进任何字段(HEADS 只取 [7:0])
    GEMM_WR(WT_BASE, MVM_WT_BASE);
    GEMM_WR(ACT_BASE, MVM_DAT_IN_BASE);
    GEMM_WR(ACT_HSTRIDE, MVM_DAT_IN_HEAD_STRIDE);
    GEMM_WR(ACT_GSTRIDE, MVM_DAT_IN_LINE_STRIDE);
    GEMM_WR(OUT_BASE, MVM_DAT_OUT_BASE);
    GEMM_WR(OUT_HSTRIDE, MVM_DAT_OUT_HEAD_STRIDE);
    GEMM_WR(OUT_GSTRIDE, MVM_DAT_OUT_LINE_STRIDE);
    GEMM_WR(WT_HSTRIDE, MVM_WT_IN_HEAD_STRIDE);
    GEMM_WR(WT_GSTRIDE, MVM_WT_IN_LINE_STRIDE);
    GEMM_WR(N, MVM_WIDTH_OUT);
    GEMM_WR(K, MVM_TOKEN);
    GEMM_WR(M, MVM_TOKEN - MVM_LAST_TOKEN);
    GEMM_WR(SCALE, 0x3e000);
    GEMM_WR(HEADS, ACC_FLD(GEMM_HEADS, head_cfg) | ACC_FLD(GEMM_ACT_PER_WT_MINUS1, head_cfg >> 16)); GEMM_WR(POST, ACC_FLD(GEMM_GELU_EN, head_cfg >> 24) | ACC_FLD(GEMM_BIAS_EN, head_cfg >> 25));
    GEMM_WR(BIAS_BASE, 0);
    GEMM_START(GEMM_SUBFUNC_AW);   // start
    int timeout=20000000;
    while(rdata!=1 && --timeout>0) rdata=GEMM_DONE();
    return timeout>0;
}

int main(void){
    uart_puts("\n==== LN-then-MVM deadlock reproducer (TOUT=");
    uart_puthex(TOUT); uart_puts(") ====\n");
    REG32(ACC_CSR_BASE, ACC_MODEL_SW) = 0;

    // prepare BOTH datasets up front (no chatter between LN-done and MVM-start)
    ln_prepare();
    mvm_prepare();
    dcache_flush();

    // ---- LN then MVM, back to back, no intervening prints ----
    // DIAG build only: print a marker between LN and MVM to disambiguate which
    //   stage hangs.  The clean (non-DIAG) build has NOTHING between LN-done and
    //   MVM-start so the deadlock is not perturbed.
    int ln_ok  = run_ln();
#ifdef DIAG
    uart_puts(ln_ok ? "DIAG:LN_done, starting MVM\n" : "DIAG:LN_TIMEOUT\n");
#endif
    int mvm_ok = run_mvm();
    dcache_invalidate();

    uart_puts(ln_ok  ? "LN_done\n"  : "LN_TIMEOUT\n");
    uart_puts(mvm_ok ? "MVM_done\n" : "MVM_TIMEOUT (DEADLOCK)\n");
    uart_puts("==== END ====\n");
    sim_exit(mvm_ok ? 0 : 1);
    for(;;){}
    return 0;
}
