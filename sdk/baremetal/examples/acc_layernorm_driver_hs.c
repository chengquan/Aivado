//-----------------------------------------------------------------
// acc_layernorm_driver_hs.c  (handshake version, paired with tb_soc_layernorm)
//-----------------------------------------------------------------
// The TESTBENCH (tb/tb_soc_layernorm) generates the input + gamma/bias ($random),
// computes the golden (Run_LN_Soft), and does the per-element compare + $display.
// This baremetal program ONLY drives the accelerator:
//   1) wait for tb's INPUT_READY mailbox,
//   2) program the LN registers (ln window; NORM=1 LayerNorm; RECIP_CH = FP20(1/CHin)),
//   3) LN_START + poll LN_DONE(),
//   4) write LN_DONE so the tb reads output back and compares.
//
// Mailboxes (match tb_soc_layernorm.v):
//   INPUT_READY @ 0x80FFFF00 ; LN_DONE @ 0x80FFFF04
//-----------------------------------------------------------------
#include "../bm.h"
#include "../irq.h"   // 中断(可选):-DUSE_IRQ 走中断,默认轮询
#include "../../soc.h"

#ifndef TOUT
#define TOUT              8   // 可 -DTOUT=16 覆盖(混合档)
#endif
#define PIXEL_DATA_BYTES  (TOUT*2)   // 跟 Tout:8→16,16→32(混合档)
#define TOKEN        250            // rows (W / Height)
#define CHIN         32             // normalized dimension (channels)
#define LAYER_NORM   1              // 1 = LayerNorm,0 = RMSNorm(写进 mode.norm.rms 时取反:NORM 寄存器写 0 = LayerNorm,写 LN_RMS_MASK = RMSNorm)
#define WIN          TOKEN
#define HIN          1
#define CHIN_DIV_TOUT   ((CHIN + TOUT - 1) / TOUT)            // 4

#define DAT_IN_BASE_ADDR   0x80100000u
#define WT_BASE_ADDR       0x80200000u     // gamma(seg0)+bias(seg1)
#define DAT_OUT_BASE_ADDR  0x80400000u
#define IN_SURFACE_STRIDE   (PIXEL_DATA_BYTES * WIN * HIN)    // = line (HIN=1)
#define IN_LINE_STRIDE      (PIXEL_DATA_BYTES * WIN)
#define OUT_SURFACE_STRIDE  (PIXEL_DATA_BYTES * WIN * HIN)
#define OUT_LINE_STRIDE     (PIXEL_DATA_BYTES * WIN)

#define HS_INPUT_READY  0x80FFFF00u
#define HS_LN_DONE      0x80FFFF04u
#define HS_MAGIC        0xCAFEF00Du

static inline void     mb_write(uint32_t a, uint32_t v){ *(volatile uint32_t*)a = v; }
static inline uint32_t mb_read (uint32_t a){ return *(volatile uint32_t*)a; }
// 控制窗口:每个算子一个,窗口号 ACC_WIN_LN 在 acc_addr_map.h;寄存器名见 docs/csr/ln_csr.md。
#include "acc_addr_map.h"   // 窗口号的唯一来源(交付 SoC 的默认值;导出工程用它自己的那份)
#include "acc_csr.h"         // 各算子寄存器表 + 访问宏(B4)
ACC_DONE_FN(LN_DONE()==1)   /* 中断/轮询共用 done 判断 */

// float bits
static inline uint32_t float_to_u32(float x){ union{float f;uint32_t u;}t; t.f=x; return t.u; }

// FP32 bits -> FP20 (1-6-13, bias 31), bit-for-bit port of layernorm.c real_to_FP20.
static uint32_t real_to_FP20(uint32_t FP32_i){
    uint32_t s=(FP32_i>>31)&1, e=(FP32_i>>23)&0xff, f=FP32_i&0x7fffff;
    uint32_t o_e, o_m;
    if(e < 84) return (s<<19);                                   // underflow -> 0
    if(e >= 159) return (s<<19)|(0x3e<<13)|0x1fff;               // overflow -> max
    if(e >= 97){                                                 // normal
        o_e = e - 96;
        uint32_t m = f >> 10;                                    // 23 -> 13
        if((f>>9)&1){ m += 1; if(m>=0x2000){ m=0; o_e++; } }     // round to nearest
        o_m = m & 0x1fff;
    } else {                                                     // subnormal
        o_e = 0;
        uint32_t mant = (1u<<23) | f;
        uint32_t r = 97 - e;
        uint32_t m = mant >> (r + 10);
        if((mant>>(r+9))&1) m += 1;
        o_m = m & 0x1fff;
    }
    return (s<<19)|((o_e&0x3f)<<13)|(o_m&0x1fff);
}

static void run_layernorm(void){
    uint32_t fp20_recip_ch = real_to_FP20(float_to_u32(1.0f/(float)CHIN));   // CH=32 -> 0x34000

    LN_WR(GB_BASE, WT_BASE_ADDR);        // gamma/bias base
    LN_WR(IN_BASE, DAT_IN_BASE_ADDR);
    LN_WR(IN_GSTRIDE, IN_SURFACE_STRIDE);
    LN_WR(OUT_BASE, DAT_OUT_BASE_ADDR);
    LN_WR(OUT_GSTRIDE, OUT_SURFACE_STRIDE);
    LN_WR(N, CHIN);
    // 1
    LN_WR(M, WIN);                  // 250
    LN_WR(M_VALID, TOKEN);                // pixel_in = Height = 250
    LN_WR(INV_N, fp20_recip_ch);        // FP20(1/CHin)
    // LN_CH_burst_times_minus1
    LN_WR(NORM, LAYER_NORM ? 0 : LN_RMS_MASK);           // LAYER_NORM:1 = LayerNorm,0 = RMSNorm
    LN_START(LN_SUBFUNC_NORM);                 // start (bit5)
    int ok = wait_acc_done(acc_is_done);   // 默认轮询 / -DUSE_IRQ 中断
    uart_puts(ok ?"LN done.\n":"LN TIMEOUT\n");
}

int main(void){
    uart_puts("\n==== Aivado LayerNorm driver (tb computes golden) ====\n");
    irq_setup();   // USE_IRQ 时初始化中断;默认轮询时空操作
    REG32(ACC_CSR_BASE, ACC_MODEL_SW) = 0;

    uart_puts("waiting for tb to load input...\n");
    mb_write(HS_LN_DONE, 0);
    dcache_flush();
    while(mb_read(HS_INPUT_READY) != HS_MAGIC) dcache_invalidate();
    uart_puts("input ready (loaded by tb).\n");

    run_layernorm();
    dcache_flush();

    mb_write(HS_LN_DONE, HS_MAGIC);
    dcache_flush();
    uart_puts("==== driver done, tb will compare ====\n");
    for(;;){}
    return 0;
}
