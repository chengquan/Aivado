//-----------------------------------------------------------------
// acc_elementwise_driver_hs.c  (handshake version, paired with tb_soc_elementwise)
//-----------------------------------------------------------------
// The TESTBENCH generates A,B + golden ($random) and does the compare + $display.
// This baremetal program ONLY drives the accelerator:
//   wait INPUT_READY -> program ElementWise CSRs -> start -> poll done -> write DONE.
// ElementWise block CSR base = 128; start = 0x01; out[w][ch] = A op B.
// Mailboxes match tb_soc_elementwise.v.
//-----------------------------------------------------------------
#include "../bm.h"
#include "../irq.h"   // 中断(可选):-DUSE_IRQ 走中断,默认轮询
#include "../../soc.h"

#ifndef TOUT
#define TOUT              8   // 可 -DTOUT=16 覆盖(混合档)
#endif
#define EW_MODE           0          // 0=add, 1=sub, 2=mul (must match tb EW_MODE)
#define WIN    64
#define CHIN   64
#define CHIN_DIV_TOUT  ((CHIN + TOUT - 1) / TOUT)   // 8

#define A_BASE   0x80100000u
#define B_BASE   0x80300000u
#define OUT_BASE 0x80500000u
#define LINE_STRIDE     (WIN * TOUT * 2)            // = Pixel*Win
#define SURFACE_STRIDE  (LINE_STRIDE * 1)           // Hin=1

#define HS_INPUT_READY  0x80FFFF00u
#define HS_DONE         0x80FFFF04u
#define HS_MAGIC        0xCAFEF00Du

static inline void     mb_write(uint32_t a, uint32_t v){ *(volatile uint32_t*)a = v; }
static inline uint32_t mb_read (uint32_t a){ return *(volatile uint32_t*)a; }
// 控制窗口:每个算子一个,窗口号 ACC_WIN_ELEM 在 acc_addr_map.h;寄存器名见 docs/csr/elem_csr.md。
#include "acc_addr_map.h"   // 窗口号的唯一来源(交付 SoC 的默认值;导出工程用它自己的那份)
#include "acc_csr.h"         // 各算子寄存器表 + 访问宏(B4)
ACC_DONE_FN(ELEM_DONE()==1)   /* 中断/轮询共用 done 判断 */

static void run_ew(void){
    ELEM_WR(A_BASE, A_BASE);
    ELEM_WR(IN_GSTRIDE, SURFACE_STRIDE);
    ELEM_WR(IN_RSTRIDE, LINE_STRIDE);
    ELEM_WR(OUT_BASE, OUT_BASE);
    ELEM_WR(OUT_GSTRIDE, SURFACE_STRIDE);
    ELEM_WR(OUT_RSTRIDE, LINE_STRIDE);
    ELEM_WR(N, CHIN);
    ELEM_WR(ROWS, 1);          // Hin
    ELEM_WR(T, WIN);
    ELEM_WR(B_BASE, B_BASE);     // B base
    // in/out via DMA
    ELEM_START(EW_MODE);       // Elementwise_start
    int ok = wait_acc_done(acc_is_done);   // 默认轮询 / -DUSE_IRQ 中断
    uart_puts(ok ?"Elementwise done.\n":"Elementwise TIMEOUT\n");
}

int main(void){
    uart_puts("\n==== Aivado ElementWise driver (tb computes golden) ====\n");
    irq_setup();   // USE_IRQ 时初始化中断;默认轮询时空操作
    REG32(ACC_CSR_BASE, ACC_MODEL_SW) = 0;

    uart_puts("waiting for tb to load input...\n");
    mb_write(HS_DONE, 0);
    dcache_flush();
    while(mb_read(HS_INPUT_READY) != HS_MAGIC) dcache_invalidate();
    uart_puts("input ready (loaded by tb).\n");

    run_ew();
    dcache_flush();

    mb_write(HS_DONE, HS_MAGIC);
    dcache_flush();
    uart_puts("==== driver done, tb will compare ====\n");
    for(;;){}
    return 0;
}
