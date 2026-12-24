//-----------------------------------------------------------------
// acc_chpool_driver_hs.c  (handshake version, paired with tb_soc_chpool)
//-----------------------------------------------------------------
// tb generates input + golden (channel-mean) and compares; this baremetal
// program only drives: wait INPUT_READY -> program CHpool CSRs -> start ->
// poll done -> write DONE. Matrix block, reg bias 192, start = 0x40.
//-----------------------------------------------------------------
#include "../bm.h"
#include "../irq.h"   // 中断(可选):-DUSE_IRQ 走中断,默认轮询
#include "../../soc.h"

#ifndef TOUT
#define TOUT              8   // 可 -DTOUT=16 覆盖(混合档)
#endif
#define PIXEL_DATA_BYTES  (TOUT*2)   // 跟 Tout:8→16,16→32(混合档)
#define WIN    250
#define CHIN   32
#define CHOUT  WIN
#define CHIN_DIV_TOUT   ((CHIN  + TOUT - 1) / TOUT)   // 4
#define CHOUT_DIV_TOUT  ((CHOUT + TOUT - 1) / TOUT)   // ceil(250/8)=32

#define DAT_IN_BASE_ADDR   0x80100000u
#define DAT_OUT_BASE_ADDR  0x80400000u
#define IN_LINE_STRIDE     (WIN * PIXEL_DATA_BYTES)    // = Pixel*Win
#define IN_SURFACE_STRIDE  (IN_LINE_STRIDE * 1)
#define OUT_LINE_STRIDE    (1 * PIXEL_DATA_BYTES)       // Wout=1
#define OUT_SURFACE_STRIDE (OUT_LINE_STRIDE * 1)

#define HS_INPUT_READY  0x80FFFF00u
#define HS_DONE         0x80FFFF04u
#define HS_MAGIC        0xCAFEF00Du

static inline void     mb_write(uint32_t a, uint32_t v){ *(volatile uint32_t*)a = v; }
static inline uint32_t mb_read (uint32_t a){ return *(volatile uint32_t*)a; }
// 控制窗口:每个算子一个,窗口号 ACC_WIN_CHPOOL 在 acc_addr_map.h;寄存器名见 docs/csr/chpool_csr.md。
#include "acc_addr_map.h"   // 窗口号的唯一来源(交付 SoC 的默认值;导出工程用它自己的那份)
#include "acc_csr.h"         // 各算子寄存器表 + 访问宏(B4)
ACC_DONE_FN(CHPOOL_DONE()==1)   /* 中断/轮询共用 done 判断 */

static void run_chpool(void){
    CHPOOL_WR(IN_BASE, DAT_IN_BASE_ADDR);
    CHPOOL_WR(IN_GSTRIDE, IN_LINE_STRIDE);
    CHPOOL_WR(OUT_BASE, DAT_OUT_BASE_ADDR);
    CHPOOL_WR(M, WIN);
    CHPOOL_WR(N, CHIN);
    CHPOOL_WR(INV_N, acc_fp20_recip(CHIN));   // 1/n(FP20),n = CHIN
    CHPOOL_START(CHPOOL_SUBFUNC_MEAN);     // Buf_init + Pool_start (bit6)
    int ok = wait_acc_done(acc_is_done);   // 默认轮询 / -DUSE_IRQ 中断
    uart_puts(ok ?"CHpool done.\n":"CHpool TIMEOUT\n");
}

int main(void){
    uart_puts("\n==== Aivado CHpool driver (tb computes golden) ====\n");
    irq_setup();   // USE_IRQ 时初始化中断;默认轮询时空操作
    REG32(ACC_CSR_BASE, ACC_MODEL_SW) = 0;

    uart_puts("waiting for tb to load input...\n");
    mb_write(HS_DONE, 0);
    dcache_flush();
    while(mb_read(HS_INPUT_READY) != HS_MAGIC) dcache_invalidate();
    uart_puts("input ready (loaded by tb).\n");

    run_chpool();
    dcache_flush();

    mb_write(HS_DONE, HS_MAGIC);
    dcache_flush();
    uart_puts("==== driver done, tb will compare ====\n");
    for(;;){}
    return 0;
}
