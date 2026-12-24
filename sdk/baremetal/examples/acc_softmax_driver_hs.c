//-----------------------------------------------------------------
// acc_softmax_driver_hs.c  (handshake version, paired with tb_soc_softmax)
//-----------------------------------------------------------------
// The TESTBENCH (tb/tb_soc_softmax) generates the input ($random), computes the
// $exp golden, and does the per-element compare + $display (v2 style, fast — not
// via the real UART). This baremetal program ONLY drives the accelerator:
//   1) wait for tb's INPUT_READY mailbox,
//   2) program the 17 Softmax CSRs at full scale (Token=250, Feature_Head=4),
//   3) start + poll done,
//   4) write SMAX_DONE so the tb reads output back and compares.
//
// Mailboxes (reserved DRAM words, must match tb_soc_softmax.v):
//   INPUT_READY @ 0x80FFFF00 : tb writes MAGIC after input is in DRAM
//   SMAX_DONE   @ 0x80FFFF04 : this program writes MAGIC after softmax done
//-----------------------------------------------------------------
#include "../bm.h"
#include "../irq.h"   // 中断(可选):-DUSE_IRQ 走中断,默认轮询
#include "../../soc.h"

// 阵列并行度 TOUT:默认 8;混合档/全局 16 时用编译期 -DTOUT=16 覆盖(与 tb 的 SM_TOUT 一致)。
//   所有派生(PIXEL_DATA_BYTES / 各 stride / CHIN_DIV_TOUT)都从 TOUT 推导,自动跟,不写死。
#ifndef TOUT
#define TOUT              8
#endif
// 一个 pixel(一组 Tout 个通道、每通道 FP16=2B)的字节数 = TOUT*2:Tout=8→16, Tout=16→32。
//   写死 16 的话,Tout=16 下 stride 减半 → 后半通道组地址错位、HW 后半输出=0。
#define PIXEL_DATA_BYTES  (TOUT * 2)
#define TOKEN        63    // NON-multiple-of-32 (must match tb_soc_softmax.v SM_TOKEN)
#define FEATURE_HEAD 1
#define ROWS         TOKEN
#define NEED_MASK    1
#define LAST_TOKEN   0
#define CHIN_DIV_TOUT   ((TOKEN + TOUT - 1) / TOUT)
#define CHOUT_DIV_TOUT  ((TOKEN + TOUT - 1) / TOUT)
#define DAT_IN_BASE_ADDR   0x80100000u
#define DAT_OUT_BASE_ADDR  0x80400000u
#define IN_LINE_STRIDE      (PIXEL_DATA_BYTES * ROWS * 1)
#define IN_SURFACE_STRIDE   (PIXEL_DATA_BYTES * ROWS * 1 * CHIN_DIV_TOUT)
#define OUT_LINE_STRIDE     (PIXEL_DATA_BYTES * ROWS * 1)
#define OUT_SURFACE_STRIDE  (PIXEL_DATA_BYTES * ROWS * 1 * CHOUT_DIV_TOUT)

#define HS_INPUT_READY  0x80FFFF00u
#define HS_SMAX_DONE    0x80FFFF04u
#define HS_MAGIC        0xCAFEF00Du

static inline void     mb_write(uint32_t a, uint32_t v){ *(volatile uint32_t*)a = v; }
static inline uint32_t mb_read (uint32_t a){ return *(volatile uint32_t*)a; }
// 控制窗口:每个算子一个,窗口号 ACC_WIN_SOFTMAX 在 acc_addr_map.h;寄存器名见 docs/csr/softmax_csr.md。
#include "acc_addr_map.h"   // 窗口号的唯一来源(交付 SoC 的默认值;导出工程用它自己的那份)
#include "acc_csr.h"         // 各算子寄存器表 + 访问宏(B4)
ACC_DONE_FN(SOFTMAX_DONE()==1)   /* 中断/轮询共用 done 判断 */

static void run_softmax(void){
    SOFTMAX_WR(MASK, NEED_MASK);
    SOFTMAX_WR(IN_BASE, DAT_IN_BASE_ADDR);
    SOFTMAX_WR(HSTRIDE, IN_SURFACE_STRIDE);
    SOFTMAX_WR(IN_GSTRIDE, IN_LINE_STRIDE);
    SOFTMAX_WR(OUT_BASE, DAT_OUT_BASE_ADDR);
    SOFTMAX_WR(OUT_GSTRIDE, OUT_LINE_STRIDE);
    SOFTMAX_WR(HEADS, FEATURE_HEAD);
    SOFTMAX_WR(N, TOKEN);
    SOFTMAX_WR(M, ROWS);
    SOFTMAX_WR(MASK_OFFSET, LAST_TOKEN);
    SOFTMAX_START(SOFTMAX_SUBFUNC_SOFTMAX);
    int ok = wait_acc_done(acc_is_done);   // 默认轮询 / -DUSE_IRQ 中断
    uart_puts(ok ?"Softmax done.\n":"Softmax TIMEOUT\n");
}

int main(void){
    uart_puts("\n==== Aivado Softmax driver (tb computes golden) ====\n");
    irq_setup();   // USE_IRQ 时初始化中断;默认轮询时空操作
    REG32(ACC_CSR_BASE, ACC_MODEL_SW) = 0;

    // 1) wait for the tb to load $random input into DRAM
    uart_puts("waiting for tb to load input...\n");
    mb_write(HS_SMAX_DONE, 0);
    dcache_flush();
    while(mb_read(HS_INPUT_READY) != HS_MAGIC) dcache_invalidate();
    uart_puts("input ready (loaded by tb).\n");

    // 2) run the accelerator at full 250/4 scale
    run_softmax();
    dcache_flush();                               // make output visible to tb

    // 3) ring the tb to read output + compare
    mb_write(HS_SMAX_DONE, HS_MAGIC);
    dcache_flush();
    uart_puts("==== driver done, tb will compare ====\n");
    for(;;){}
    return 0;
}
