/* acc_csr.h -- 访问加速器各算子控制寄存器的公共部分(手写;各算子的寄存器表是生成的 <算子>_csr.h)。
 *
 * 地址:算子 X 的寄存器 R 在 ACC_CSR_BASE + ACC_WIN_X * ACC_WIN_SPAN + X_CSR_R。
 *   ACC_CSR_BASE / ACC_WIN_SPAN / ACC_WIN_X 来自 acc_addr_map.h(models/gen_addr_map.py 生成)。
 *   Linux 用户态没有固定物理地址:先 #define ACC_CSR_ADDR(win, off) 指向 mmap 出来的指针,再 include 本文件。
 *
 * 每个算子窗口的前 5 个寄存器一样(布局见 docs/CSR-寄存器表.md):
 *   0x00 CTRL    [0] 写 1 起跑,[7:4] 子功能
 *   0x04 STATUS  [0] done  [1] err  [2] busy;done / err 只有下一次起跑才清
 *   0x08 ID      {格式掩码[31:16], 布局版本[15:8], 算子编号[7:0]}
 *   0x0C CYCLES  最近一次运算的时钟数(起跑清零)
 *   0x10 FMT     激活 [3:0] / 权重 [7:4] / 输出 [11:8] 的格式编号
 * 起跑检查不过(子功能 / 格式不在本算子支持的集合里,或者算子自己的配置检查)时不起跑,只置 err,
 * 所以等 done 的循环要有超时;超时后读 STATUS 看 err。
 *
 * 一般用生成头里的宏:GEMM_WR(WT_BASE, v) / GEMM_RD(STATUS) / GEMM_START(GEMM_SUBFUNC_F2W) / GEMM_DONE()。
 */
#ifndef ACC_CSR_H
#define ACC_CSR_H

#include <stdint.h>
#include "acc_addr_map.h"

#define ACC_CSR_CTRL    0x00u
#define ACC_CSR_STATUS  0x04u
#define ACC_CSR_ID      0x08u
#define ACC_CSR_CYCLES  0x0Cu
#define ACC_CSR_FMT     0x10u

#define ACC_ST_DONE     0x1u   /* STATUS[0] */
#define ACC_ST_ERR      0x2u   /* STATUS[1] */
#define ACC_ST_BUSY     0x4u   /* STATUS[2] */
#define ACC_ST_BERR     0x8u   /* STATUS[3] 总线出错:busy 期间主口的读 / 写响应是 SLVERR / DECERR;只有 start 清 */

/* 拼 FMT 寄存器:激活 / 权重 / 输出格式编号(<算子>_FMT_*) */
#define ACC_FMT_WORD(act, wt, out)  ((uint32_t)(act) | ((uint32_t)(wt) << 4) | ((uint32_t)(out) << 8))

/* 把值放进字段 F(F 是生成头里的字段名前缀,例如 GEMM_WEIGHT_HEAD):超出字段宽度的位丢掉 */
#define ACC_FLD(F, v)  ((((uint32_t)(v)) << F##_SHIFT) & F##_MASK)

#ifndef ACC_CSR_ADDR
#define ACC_CSR_ADDR(win, off)  ((uintptr_t)ACC_CSR_BASE + (uintptr_t)(win) * ACC_WIN_SPAN + (off))
#endif

static inline void acc_csr_wr(unsigned win, unsigned off, uint32_t v)
{
    *(volatile uint32_t *)ACC_CSR_ADDR(win, off) = v;
}

static inline uint32_t acc_csr_rd(unsigned win, unsigned off)
{
    return *(volatile uint32_t *)ACC_CSR_ADDR(win, off);
}

/* 起跑:写 CTRL = start | 子功能。同时清掉 STATUS 的 done / err。 */
/* 总线出错的收集:STATUS.berr 由下一次 start 清,所以每次起跑之前先读一次这个窗口上一次的 STATUS,
 * 把 berr 攒进 acc_berr_seen(位 = 窗口号)。程序结束时 acc_berr_windows() 再把还没被下一次起跑读走的窗口查一遍。
 * 代价:每次起跑多一次 CSR 读。窗口号 < 32。 */
static uint32_t acc_berr_started __attribute__((unused));   /* 起跑过的窗口 */
static uint32_t acc_berr_seen    __attribute__((unused));   /* 出过总线错误的窗口 */

static inline void acc_csr_start(unsigned win, unsigned subfunc)
{
    uint32_t b = 1u << win;
    if ((acc_berr_started & b) && (acc_csr_rd(win, ACC_CSR_STATUS) & ACC_ST_BERR))
        acc_berr_seen |= b;
    acc_berr_started |= b;
    acc_csr_wr(win, ACC_CSR_CTRL, 1u | (subfunc << 4));
}

/* 至今出过总线错误的窗口(位 = 窗口号);0 = 没有。 */
static inline uint32_t acc_berr_windows(void)
{
    for (unsigned w = 0; w < 32; w++)
        if ((acc_berr_started >> w) & 1u)
            if (acc_csr_rd(w, ACC_CSR_STATUS) & ACC_ST_BERR)
                acc_berr_seen |= 1u << w;
    return acc_berr_seen;
}

/* 有总线错误时打一行「[BERR] … windows 0x…」,没有时什么也不打(串口输出和以前一样)。
 * 写成宏、在调用处展开:有的固件先 include 本文件、后 include bm.h,宏只要求调用处看得到 uart_puts / uart_puthex。 */
#define acc_berr_report()                                                                  \
    do {                                                                                   \
        uint32_t _berr_m = acc_berr_windows();                                             \
        if (_berr_m) {                                                                     \
            uart_puts("[BERR] bus error (SLVERR/DECERR) on accelerator windows 0x");       \
            uart_puthex(_berr_m);                                                          \
            uart_puts(" -- results of those operators are not trustworthy\n");             \
        }                                                                                  \
    } while (0)

/* STATUS.done:1 = 这次运算做完了。 */
static inline uint32_t acc_csr_done(unsigned win)
{
    return acc_csr_rd(win, ACC_CSR_STATUS) & ACC_ST_DONE;
}

/* 1/n 的 FP20 编码(1 位符号 + 6 位指数(偏置 31)+ 13 位尾数,就近舍入),给 LN / chpool 的 inv_n 用。
 * 和 formal/Main.lean 的 recipFp20 是同一个算式;n = 0 返回 0。n ≤ 65535(寄存器 n 是 16 位)时分子 < 2^30,
 * 全程 32 位整数,不用 64 位除法(裸机不带 libgcc 的 __udivdi3)。 */
static inline uint32_t acc_fp20_recip(uint32_t n)
{
    uint32_t p = 0;
    if (n == 0)
        return 0;
    while ((n >> (p + 1)) != 0)
        p++;                                            /* p = floor(log2 n) */
    if (n == (1u << p))
        return (31u - p) << 13;
    return ((31u - (p + 1)) << 13) + (8192u * ((2u << p) - n) * 2u + n) / (2u * n);
}

#include "acc_csr_ops.h"   /* 各算子的寄存器表 + GEMM_WR / GEMM_START ... 访问宏 */

#endif /* ACC_CSR_H */
