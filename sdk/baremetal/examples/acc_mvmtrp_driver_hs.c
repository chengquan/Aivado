//-----------------------------------------------------------------
// acc_mvmtrp_driver_hs.c
//-----------------------------------------------------------------
// Self-checking MVM "afterTRP" test.
// FAITHFUL port of upstream sim_MVM_afterTRP
// (tasks_driver_DDR_MVM_afterTRP.vh + upstream yokatta_soc_tb.sv).
//
// TRP transposes the dim model vs F2W:
//   Width_in  = MAX_CH_per_HEAD = 8   (reduction length)
//   Width_out = Token                 (output length)
//   CHin  = ceil(Width_in /Tout)*Tout = 8
//   CHout = ceil(Width_out/Tout)*Tout
//   Win = Wout = Height = Token-last_token
//   Hin = Hout = 1
//   WT_CHin = Token (weight rows), WT_CHout = Width_in (=8)
//
// Math (TRP_RunMVMFP16_soft):
//   out[wout][chout] = ( sum_{chin<Width_in} feat[win=wout][chin] * Wt[chout][chin] )
//                      * (1/sqrt(CHin))
//   where Wt storage is wt[a][b], golden reads Wt[chout][chin] -> wt[chout][chin].
//
// Register sequence EXACTLY mirrors RunDDR_MVM_afterTRP:
//   +11 = CHin, +12 = Token, +13 = Token-last_token,
//   +14 = FP20(1/sqrt(Width_in)), +17 = 0x02 (TRP start).
//-----------------------------------------------------------------
#include "../bm.h"
#include "../irq.h"   // 中断(可选):-DUSE_IRQ 走中断,默认轮询

#ifndef TOUT
#define TOUT              8   // 可 -DTOUT=16 覆盖(混合档)
#endif
#define TOKEN     16          // sim-shrunk (tb uses 250)
#define LAST_TOKEN 0
#define HEIGHT    (TOKEN - LAST_TOKEN)   // Win = Wout
#define WIDTH_IN  8           // = MAX_CH_per_HEAD (reduction)
#define WIDTH_OUT TOKEN       // output length

#define CHIN   (((WIDTH_IN  + TOUT-1)/TOUT)*TOUT)   // 8
#define CHOUT  (((WIDTH_OUT + TOUT-1)/TOUT)*TOUT)
#define CHIN_DIV_TOUT  ((CHIN  + TOUT-1)/TOUT)
#define CHOUT_DIV_TOUT ((CHOUT + TOUT-1)/TOUT)
#define WT_CHIN  TOKEN                              // weight rows
#define WT_CHOUT WIDTH_IN                           // 8
#define WT_CHOUT_DIV_TOUT ((WT_CHOUT + TOUT-1)/TOUT)

#define PIXEL_DATA_BYTES  (TOUT*2)   // 跟 Tout:8→16,16→32(混合档)

#define DAT_IN_BASE   0x80100000u
#define WT_BASE       0x80300000u
#define DAT_OUT_BASE  0x80500000u

#define DAT_IN_HEAD_STRIDE   (PIXEL_DATA_BYTES * HEIGHT * 1 * CHIN_DIV_TOUT)
#define DAT_IN_LINE_STRIDE   (PIXEL_DATA_BYTES * HEIGHT * 1)
#define WT_IN_HEAD_STRIDE    (PIXEL_DATA_BYTES * WT_CHIN * WT_CHOUT_DIV_TOUT)
#define WT_IN_LINE_STRIDE    (PIXEL_DATA_BYTES * WT_CHIN)
#define DAT_OUT_HEAD_STRIDE  (PIXEL_DATA_BYTES * HEIGHT * 1 * CHOUT_DIV_TOUT)
#define DAT_OUT_LINE_STRIDE  (PIXEL_DATA_BYTES * HEIGHT * 1)

// 控制窗口:每个算子一个,窗口号 ACC_WIN_GEMM 在 acc_addr_map.h;寄存器名见 docs/csr/gemm_csr.md。
#include "acc_addr_map.h"   // 窗口号的唯一来源(交付 SoC 的默认值;导出工程用它自己的那份)
#include "acc_csr.h"         // 各算子寄存器表 + 访问宏(B4)
ACC_DONE_FN(GEMM_DONE()==1)   /* 中断/轮询共用 done 判断 */

typedef unsigned short u16;
static float half_to_float(u16 h){
    unsigned s=(h>>15)&1,e=(h>>10)&0x1f,m=h&0x3ff; float v;
    if(e==0){ v=(float)m/1024.0f; for(int i=0;i<14;i++) v/=2.0f; }
    else if(e==0x1f){ v=1e30f; }
    else { v=1.0f+(float)m/1024.0f; int ee=(int)e-15;
           if(ee>=0) for(int i=0;i<ee;i++) v*=2.0f; else for(int i=0;i<-ee;i++) v/=2.0f; }
    return s?-v:v;
}
static u16 float_to_half(float f){
    unsigned s=0; if(f<0){s=1;f=-f;} if(f==0.0f) return (u16)(s<<15);
    int e=0; while(f>=2.0f){f/=2.0f;e++;} while(f<1.0f){f*=2.0f;e--;}
    int exp=e+15; if(exp<=0) return (u16)(s<<15); if(exp>=31) return (u16)((s<<15)|(0x1f<<10));
    unsigned m=(unsigned)((f-1.0f)*1024.0f+0.5f); if(m>=1024){m=0;exp++;}
    return (u16)((s<<15)|((exp&0x1f)<<10)|(m&0x3ff));
}

// float -> FP20 (1-6-13), mirrors basic_tasks.vh real_to_FP20.
// Build FP32 bit pattern from float, then apply the same field surgery.
static uint32_t f32bits(float f){
    union { float f; uint32_t u; } x; x.f=f; return x.u;
}
static uint32_t float_to_fp20(float f){
    uint32_t b=f32bits(f);
    unsigned s=(b>>31)&1, e=(b>>23)&0xff, frac=b&0x7fffff;
    unsigned o_e, o_m;
    if(e<84){ s=0; o_e=0; o_m=0; }
    else if(e>=159){ o_e=0x3e; o_m=0x1fff; }
    else if(e>=97){
        o_e=e-96;
        unsigned mt = (frac>>9)&1 ? frac + 0x400 : frac;   // round bit 9
        o_m = (mt>>10)&0x1fff;                              // bits [22:10]
    } else {
        o_e=0;
        unsigned r=97-e;
        unsigned im = (1u<<23)|frac;
        unsigned c=(im>>(9+r))&1;
        unsigned im1 = c ? (im>>r)+0x400 : (im>>r);
        o_m=(im1>>10)&0x1fff;
    }
    return (s<<19)|((o_e&0x3f)<<13)|(o_m&0x1fff);
}

// ---- DDR layouts (basic_tasks.vh) ----
static void feat_put(int win,int chin,u16 v){
    unsigned mem = (unsigned)(chin/TOUT)*HEIGHT + win;
    *(volatile u16*)(DAT_IN_BASE + mem*16 + (chin%TOUT)*2)=v;
}
static u16 out_get(int wout,int chout){
    unsigned mem = (unsigned)(chout/TOUT)*HEIGHT + wout;
    return *(volatile u16*)(DAT_OUT_BASE + mem*16 + (chout%TOUT)*2);
}
// General_Map_Wt_TRP_Data: mem[WT_CHin*(k/Tout)+j], j=row(WT_CHin), k=col(WT_CHout)
// golden reads Wt[chout][chin] -> wt[a=chout][b=chin], so a is the row, b the col.
static void wt_put(int a,int b,u16 v){    // a in [0,WT_CHIN), b in [0,WT_CHOUT)
    unsigned mem = (unsigned)(b/TOUT)*WT_CHIN + a;
    *(volatile u16*)(WT_BASE + mem*16 + (b%TOUT)*2)=v;
}

static void run_mvm_trp(void){
    uint32_t head_cfg = (0u<<16) | 1u;   // 1 批(heads = 1);位 [15:8] 不进任何字段(HEADS 只取 [7:0])
    // 1/sqrt(Width_in) -> FP20
    float recip = 1.0f; { float x=(float)WIDTH_IN, g=1.0f;
        for(int i=0;i<40;i++) g=0.5f*(g + x/g); recip=1.0f/g; }   // g≈sqrt(x)
    uint32_t fp20 = float_to_fp20(recip);
    GEMM_WR(WT_BASE, WT_BASE);
    GEMM_WR(ACT_BASE, DAT_IN_BASE);
    GEMM_WR(ACT_HSTRIDE, DAT_IN_HEAD_STRIDE);
    GEMM_WR(ACT_GSTRIDE, DAT_IN_LINE_STRIDE);
    GEMM_WR(OUT_BASE, DAT_OUT_BASE);
    GEMM_WR(OUT_HSTRIDE, DAT_OUT_HEAD_STRIDE);
    GEMM_WR(OUT_GSTRIDE, DAT_OUT_LINE_STRIDE);
    GEMM_WR(WT_HSTRIDE, WT_IN_HEAD_STRIDE);
    GEMM_WR(WT_GSTRIDE, WT_IN_LINE_STRIDE);
    GEMM_WR(K, CHIN);                   // k = 归约长度(通道数)
    GEMM_WR(N, TOKEN);                  // n = 输出个数(key 数)
    GEMM_WR(M, TOKEN - LAST_TOKEN);     // m = 行数
    GEMM_WR(SCALE, fp20);                   // FP20(1/sqrt(Width_in))
    GEMM_WR(HEADS, ACC_FLD(GEMM_HEADS, head_cfg) | ACC_FLD(GEMM_ACT_PER_WT_MINUS1, head_cfg >> 16)); GEMM_WR(POST, ACC_FLD(GEMM_GELU_EN, head_cfg >> 24) | ACC_FLD(GEMM_BIAS_EN, head_cfg >> 25));
    GEMM_WR(BIAS_BASE, 0);
    GEMM_START(GEMM_SUBFUNC_ABT);                   // TRP start
    uart_puts("fp20 rsqrt="); uart_puthex(fp20); uart_puts("\n");
    int ok = wait_acc_done(acc_is_done);   // 默认轮询 / -DUSE_IRQ 中断
    uart_puts(ok ?"TRP done!\n":"TRP TIMEOUT\n");
}


// ---- handshake mailboxes (match tb_soc_mvmtrp.v) ----
#define HS_INPUT_READY  0x80FFFF00u
#define HS_DONE         0x80FFFF04u
#define HS_MAGIC        0xCAFEF00Du
static inline void     mb_write(uint32_t a, uint32_t v){ *(volatile uint32_t*)a = v; }
static inline uint32_t mb_read (uint32_t a){ return *(volatile uint32_t*)a; }

int main(void){
    uart_puts("\n==== Aivado MVM_afterTRP driver (tb computes golden) ====\n");
    irq_setup();   // USE_IRQ 时初始化中断;默认轮询时空操作
    REG32(ACC_CSR_BASE, ACC_MODEL_SW) = 0;
    uart_puts("waiting for tb to load feature + weights...\n");
    mb_write(HS_DONE, 0); dcache_flush();
    while(mb_read(HS_INPUT_READY) != HS_MAGIC) dcache_invalidate();
    uart_puts("input ready (loaded by tb).\n");
    run_mvm_trp();
    // CSR write-after-TRP check: write WT_BASE (gemm_csr; pre-B4 matrix reg2) to a new value (0x85..)
    //   right after the TRP and read it back, to catch a dropped CSR write (stale register copy).
    //   The tb monitor shows whether the write reaches gemm_csr.
    uart_puts("[POST-TRP-WRITE begin]\n");
    GEMM_WR(WT_BASE, 0x85000000u);
    { uint32_t rb=GEMM_RD(WT_BASE); uart_puts("[post-TRP reg2 rb=0x"); uart_puthex(rb); uart_puts("]\n"); }
    dcache_flush();
    mb_write(HS_DONE, HS_MAGIC); dcache_flush();
    uart_puts("==== driver done, tb will compare ====\n");
    for(;;){}
    return 0;
}
