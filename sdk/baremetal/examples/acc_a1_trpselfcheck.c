//-----------------------------------------------------------------
// acc_a1_trpselfcheck.c  —  A1 key-tiling functional sim (self-contained, iverilog-friendly)
//
// Validates the ROUTE-A / A1 claim on the REAL Matrix-TRP RTL, driven by the REAL
// biRISC-V running this baremetal firmware:
//   "QK^T computed in KEY tiles (like DeiT mvm_trp) == QK^T in a single op, bit-exact."
//
// Geometry = self-attention QK^T with HD=WIDTH_IN=8:
//   feat = Q [TOKEN, 8]   (Feature_Win=TOKEN rows, reduction=8)
//   wt   = Kᵀ [TOKEN, 8]  (WT_CHIN=TOKEN output/key rows, WT_CHOUT=8)
//   out  = S  [TOKEN, TOKEN]  = (Σ_c feat[w][c]*wt[k][c]) / sqrt(8)
// TOKEN=16 > TRP_TILE=8  →  the tiled run splits the KEY/output dim into 8 + 8
//   (stage-1 size; same 2-tile code path as a larger 64+16 split, board-verified MISM=0/256).
//
// Self-contained: the CPU loads its own deterministic Q/Kᵀ into DRAM (the iverilog
// tb strips the co-sim data loader), computes a float golden, runs the op TWO ways
// (single-op and 2-tile), reads both back, and reports over UART:
//   (a) tiled-vs-single  : must be BIT-EXACT (max|Δ|=0)  <- the A1 claim
//   (b) single-vs-golden : must be small fp16 error       <- op really computes QK^T
//-----------------------------------------------------------------
#include "../bm.h"

#define TOUT      8
// Stage-1: validate the tiling LOGIC at the known-good size (16), TRP_TILE=8 -> 8+8 tiles
//   (same 2-tile code path as 80->64+16, but avoids any size-80 buffer-capacity question).
#define TOKEN     16
#define TRP_TILE  8
#define WIDTH_IN  8           // = HD (reduction)
#define HEIGHT    TOKEN
#define CHIN      (((WIDTH_IN + TOUT-1)/TOUT)*TOUT)     // 8
#define CHOUT     (((TOKEN    + TOUT-1)/TOUT)*TOUT)     // 16
#define CHIN_DIV_TOUT   ((CHIN  + TOUT-1)/TOUT)         // 1
#define CHOUT_DIV_TOUT  ((CHOUT + TOUT-1)/TOUT)         // 2
#define WT_CHIN         TOKEN                            // weight rows = keys
#define WT_CHOUT        WIDTH_IN                         // 8
#define WT_CHOUT_DIV_TOUT ((WT_CHOUT + TOUT-1)/TOUT)     // 1
#define PIX      (TOUT*2)                                // 16

#define DAT_IN_BASE    0x80100000u   // Q feature
#define WT_BASE        0x80300000u   // Kᵀ weight
#define DAT_OUT1_BASE  0x80500000u   // S from single-op
#define DAT_OUT2_BASE  0x80700000u   // S from 2-tile

#define DAT_IN_HEAD_STRIDE  (PIX*HEIGHT*1*CHIN_DIV_TOUT)
#define DAT_IN_LINE_STRIDE  (PIX*HEIGHT*1)
#define WT_IN_HEAD_STRIDE   (PIX*WT_CHIN*WT_CHOUT_DIV_TOUT)
#define WT_IN_LINE_STRIDE   (PIX*WT_CHIN)
#define OUT_HEAD_STRIDE     (PIX*HEIGHT*1*CHOUT_DIV_TOUT)
#define OUT_LINE_STRIDE     (PIX*HEIGHT*1)

#include "acc_addr_map.h"   // 窗口号的唯一来源(交付 SoC 的默认值;导出工程用它自己的那份)
#include "acc_csr.h"         // 各算子寄存器表 + 访问宏(B4)

typedef unsigned short u16;
static float h2f(u16 h){
    unsigned s=(h>>15)&1,e=(h>>10)&0x1f,m=h&0x3ff; float v;
    if(e==0){ v=(float)m/1024.0f; for(int i=0;i<14;i++) v/=2.0f; }
    else if(e==0x1f){ v=1e30f; }
    else { v=1.0f+(float)m/1024.0f; int ee=(int)e-15;
           if(ee>=0) for(int i=0;i<ee;i++) v*=2.0f; else for(int i=0;i<-ee;i++) v/=2.0f; }
    return s?-v:v;
}
static u16 f2h(float f){
    unsigned s=0; if(f<0){s=1;f=-f;} if(f==0.0f) return (u16)(s<<15);
    int e=0; while(f>=2.0f){f/=2.0f;e++;} while(f<1.0f){f*=2.0f;e--;}
    int exp=e+15; if(exp<=0) return (u16)(s<<15); if(exp>=31) return (u16)((s<<15)|(0x1f<<10));
    unsigned m=(unsigned)((f-1.0f)*1024.0f+0.5f); if(m>=1024){m=0;exp++;}
    return (u16)((s<<15)|((exp&0x1f)<<10)|(m&0x3ff));
}
static uint32_t f32bits(float f){ union{float f;uint32_t u;}x; x.f=f; return x.u; }
static uint32_t f2fp20(float f){          // mirrors driver real_to_FP20
    uint32_t b=f32bits(f); unsigned s=(b>>31)&1,e=(b>>23)&0xff,frac=b&0x7fffff,o_e,o_m;
    if(e<84){s=0;o_e=0;o_m=0;}
    else if(e>=159){o_e=0x3e;o_m=0x1fff;}
    else if(e>=97){o_e=e-96; unsigned mt=(frac>>9)&1?frac+0x400:frac; o_m=(mt>>10)&0x1fff;}
    else {o_e=0; unsigned r=97-e,im=(1u<<23)|frac,c=(im>>(9+r))&1,im1=c?(im>>r)+0x400:(im>>r); o_m=(im1>>10)&0x1fff;}
    return (s<<19)|((o_e&0x3f)<<13)|(o_m&0x1fff);
}

// ---- DDR layouts (token-major within a TOUT channel-group) ----
static void feat_put(int win,int chin,u16 v){
    unsigned mem=(unsigned)(chin/TOUT)*HEIGHT+win;
    *(volatile u16*)(DAT_IN_BASE+mem*PIX+(chin%TOUT)*2)=v;
}
static void wt_put(int a,int b,u16 v){    // a=key row [0,WT_CHIN), b=reduction col [0,WT_CHOUT)
    unsigned mem=(unsigned)(b/TOUT)*WT_CHIN+a;
    *(volatile u16*)(WT_BASE+mem*PIX+(b%TOUT)*2)=v;
}
static u16 out_get(uint32_t base,int wout,int chout){
    unsigned mem=(unsigned)(chout/TOUT)*HEIGHT+wout;
    return *(volatile u16*)(base+mem*PIX+(chout%TOUT)*2);
}

static uint32_t g_fp20;   // FP20(1/sqrt(WIDTH_IN))
static void common_regs(void){
    GEMM_WR(ACT_BASE, DAT_IN_BASE); GEMM_WR(ACT_HSTRIDE, DAT_IN_HEAD_STRIDE); GEMM_WR(ACT_GSTRIDE, DAT_IN_LINE_STRIDE);
    GEMM_WR(OUT_GSTRIDE, OUT_LINE_STRIDE);
    GEMM_WR(WT_HSTRIDE, WT_IN_HEAD_STRIDE); GEMM_WR(WT_GSTRIDE, WT_IN_LINE_STRIDE);
    GEMM_WR(K, CHIN); GEMM_WR(M, HEIGHT); GEMM_WR(SCALE, g_fp20);
    GEMM_WR(HEADS, 1); GEMM_WR(POST, 0); GEMM_WR(BIAS_BASE, 0);
}
static int poll_done(void){ int to=400000; while(--to>0){ if(GEMM_DONE()==1) return 1; } return 0; }

// single op: whole TOKEN output in one shot
static int run_single(void){
    common_regs();
    GEMM_WR(WT_BASE, WT_BASE); GEMM_WR(OUT_BASE, DAT_OUT1_BASE); GEMM_WR(OUT_HSTRIDE, OUT_HEAD_STRIDE);
    GEMM_WR(N, TOKEN);                       // n = key 总数
    GEMM_START(GEMM_SUBFUNC_ABT);
    return poll_done();
}
// 2-tile: split the KEY/output dim into TRP_TILE chunks (== acc_deit.c mvm_trp)
static int run_tiled(void){
    int rc=0;
    for(int t0=0;t0<TOKEN;t0+=TRP_TILE){
        int ts=(TOKEN-t0<TRP_TILE)?(TOKEN-t0):TRP_TILE;
        int ts_dt=(ts+TOUT-1)/TOUT;
        common_regs();
        GEMM_WR(WT_BASE, WT_BASE+(unsigned)t0*PIX);                         // key-row weight base advance
        GEMM_WR(OUT_BASE, DAT_OUT2_BASE+(unsigned)(t0/TOUT)*HEIGHT*PIX);     // S key-group column offset
        GEMM_WR(OUT_HSTRIDE, PIX*HEIGHT*ts_dt);
        GEMM_WR(N, ts);                                              // n = 这一块的 key 数
        GEMM_START(GEMM_SUBFUNC_ABT);
        if(!poll_done()){ rc=1; break; }
    }
    return rc;
}

static void pdec(int v){ char b[12]; int i=0; if(v<0){uart_putc('-');v=-v;} if(v==0){uart_putc('0');return;}
    while(v){b[i++]='0'+v%10;v/=10;} while(i)uart_putc(b[--i]); }

int main(void){
    uart_puts("\nA1TRP T="); pdec(TOKEN); uart_puts(" tile="); pdec(TRP_TILE); uart_puts("\n");
    REG32(ACC_CSR_BASE, ACC_MODEL_SW)=0;

    // 1) CPU loads deterministic Q / Kᵀ (small fp16 so the 8-term MAC stays in range)
    for(int w=0;w<TOKEN;w++) for(int c=0;c<WIDTH_IN;c++)
        feat_put(w,c, f2h( (float)(((w*3+c*7)%13)-6) * 0.25f ));
    for(int k=0;k<TOKEN;k++) for(int c=0;c<WIDTH_IN;c++)
        wt_put(k,c, f2h( (float)(((k*5+c*2)%11)-5) * 0.25f ));

    // 1/sqrt(WIDTH_IN) -> FP20
    { float x=(float)WIDTH_IN,g=1.0f; for(int i=0;i<40;i++) g=0.5f*(g+x/g); g_fp20=f2fp20(1.0f/g); }
    dcache_flush();
    uart_puts("L\n");                          // loaded

    // 2) run both ways on the SAME data (terse prints: iverilog UART is slow)
    int s_ok=run_single();  dcache_invalidate();
    uart_puts(s_ok?"s1\n":"sT\n");             // single done / TIMEOUT
    int t_ok=run_tiled();   dcache_invalidate();
    uart_puts(t_ok?"t1\n":"tT\n");             // tiled done / TIMEOUT

    // 3) compare: (a) tiled vs single = BIT-EXACT (the A1 claim);
    //             (b) single vs float golden = small fp16 error (op really does QK^T).
    int mism=0, badgold=0, gchk=0;
    float rsq; { float x=(float)WIDTH_IN,g=1.0f; for(int i=0;i<40;i++) g=0.5f*(g+x/g); rsq=1.0f/g; }
    // (a) FULL tiled-vs-single exact compare — cheap integer reads, checks all TOKEN*TOKEN
    for(int w=0;w<TOKEN;w++) for(int k=0;k<TOKEN;k++)
        if(out_get(DAT_OUT1_BASE,w,k)!=out_get(DAT_OUT2_BASE,w,k)) mism++;
    // (b) golden only on a sparse sample (soft-float is slow in sim) — confirms it's real QK^T
    for(int w=0;w<TOKEN;w+=4) for(int k=0;k<TOKEN;k+=4){
        float acc=0.0f;
        for(int c=0;c<WIDTH_IN;c++){
            u16 qf=*(volatile u16*)(DAT_IN_BASE+((unsigned)(c/TOUT)*HEIGHT+w)*PIX+(c%TOUT)*2);
            u16 kf=*(volatile u16*)(WT_BASE   +((unsigned)(c/TOUT)*WT_CHIN+k)*PIX+(c%TOUT)*2);
            acc += h2f(qf)*h2f(kf);
        }
        int d=(int)out_get(DAT_OUT1_BASE,w,k)-(int)f2h(acc*rsq); if(d<0)d=-d;
        gchk++; if(d>64) badgold++;                            // fp16 ULP-ish tolerance
    }

    uart_puts("MISM="); pdec(mism); uart_puts("/"); pdec(TOKEN*TOKEN);
    uart_puts(mism==0?" A1PASS\n":" A1FAIL\n");
    uart_puts("GOLDbad="); pdec(badgold); uart_puts("/"); pdec(gchk); uart_puts("\n");
    uart_puts("DONE\n");
    for(;;){}
    return 0;
}
