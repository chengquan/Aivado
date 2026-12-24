//-----------------------------------------------------------------
// irq.h —— 算子 done 中断框架(可选,默认走轮询)。
//
// 设计原则:中断是可选能力,轮询是默认且始终可用的回退。
//   - 不定义 USE_IRQ:wait_acc_done() == 轮询(while(!<OP>_DONE()))。
//   - 定义 USE_IRQ  :wait_acc_done() 走 wfi 等中断(算子 done 拉 intr_o → irq_ctrl[4] → CPU MEIP)。
//   两条路看的是同一个 done(各算子窗口的 STATUS.done,与硬件中断同源),结果一致。
//
// 用法(在 driver 里):
//   #define USE_IRQ            // ← 想用中断就定义;不定义=轮询(默认)
//   #include "../irq.h"
//   ...
//   irq_setup();               // 仅 USE_IRQ 时有效(否则空操作)
//   GEMM_START(GEMM_SUBFUNC_AW);   // 启动算子(acc_csr.h + 生成的 <算子>_csr.h)
//   wait_acc_done(acc_is_done);     // 等完成:USE_IRQ→wfi等中断 / 否则→轮询
//
// crt0 配合:USE_IRQ 时需用支持 trap 的 crt0(crt0.S 按 IRQ_TRAP 宏条件编译)。
//-----------------------------------------------------------------
#ifndef _ACC_IRQ_H_
#define _ACC_IRQ_H_

#include <stdint.h>

// 便利宏:各 driver 用一行定义自己的 done 判断函数,然后 wait_acc_done(acc_is_done)。例:
//     ACC_DONE_FN(CONVI8_DONE()==1)   ACC_DONE_FN(ELEM_DONE()==1)   ACC_DONE_FN(SOFTMAX_DONE()==1)
#define ACC_DONE_FN(expr)  static int acc_is_done(void){ return (expr); }

// ---- irq_ctrl(中断控制器,0x90000000)寄存器 ----
#define IRQC_BASE   0x90000000u
#define IRQC_ISR    0x00u   // ro 状态
#define IRQC_IPR    0x04u   // ro pending&enabled
#define IRQC_IER    0x08u   // rw 使能
#define IRQC_IAR    0x0cu   // wo 写1清 pending
#define IRQC_MER    0x1cu   // rw bit0=ME 主使能
#define IRQC_ACC_BIT (1u<<4)   // 加速器 = 中断号 4

// ---- wrapper 加速器中断 CSR(在 ACC_CSR_BASE 上,低12位地址)----
#ifndef ACC_CSR_BASE
#define ACC_CSR_BASE  0x96000000u
#endif
#define ACC_IRQ_EN    0x404u   // rw 每算子中断使能
#define ACC_IRQ_PEND  0x408u   // ro pending(哪个算子 done)
#define ACC_IRQ_CLR   0x40cu   // wo 写1清
// 三个寄存器都是 bit w = 窗口 w(acc_addr_map.h 的 ACC_WIN_*);RTL 只收低 ACC_NWIN 位。
//   全部窗口用 0xFFFF(窗口号 4 位,最多 16 个):不依赖 include 顺序,多写的高位硬件不收。
#define ACC_IRQ_ALL   0xFFFFu
#ifndef REG32
#define REG32(base, off)  (*(volatile uint32_t *)((uintptr_t)(base) + (off)))
#endif

#ifdef USE_IRQ
// ====================== 中断版 ======================
#define IRQ_TRAP 1   // 让 crt0 编译 trap 版(设 mtvec)

// 中断到达标志(trap handler 置位,wait_acc_done 轮询它后清)。volatile:被 ISR 改。
static volatile uint32_t g_acc_irq_hit = 0;

// machine trap handler。__attribute__((interrupt))让 gcc 生成 mret + 保存现场。
// mtvec 由 crt0 指向 _trap_entry → 调本函数。这里只处理加速器外部中断。
void __attribute__((interrupt)) trap_handler(void){
    uint32_t mcause;
    __asm__ volatile("csrr %0, mcause" : "=r"(mcause));
    // machine external interrupt(MEIP):mcause 最高位=1 且 code=11
    if ((mcause >> 31) && ((mcause & 0xff) == 11)) {
        uint32_t ipr = REG32(IRQC_BASE, IRQC_IPR);
        if (ipr & IRQC_ACC_BIT) {
            // 1) 清加速器内部 pending(wrapper IRQ_CLR,bit w = 窗口 w;全清)
            REG32(ACC_CSR_BASE, ACC_IRQ_CLR) = ACC_IRQ_ALL;
            // 2) 清 irq_ctrl pending(写 IAR bit4)
            REG32(IRQC_BASE, IRQC_IAR) = IRQC_ACC_BIT;
            g_acc_irq_hit = 1;
        }
    }
    // MEIP 是 level,清完 irq_ctrl pending 后下拍自动撤;mret 由 attribute 生成。
}

// 初始化中断:使能加速器中断源 + 开 CPU 外部中断。仅调一次。
static inline void irq_setup(void){
    // wrapper:使能全部窗口的 done 中断(0xFFFF 覆盖全部窗口,见 ACC_IRQ_EN 处说明)
    REG32(ACC_CSR_BASE, ACC_IRQ_EN) = ACC_IRQ_ALL;
    // 清一遍残留 pending
    REG32(ACC_CSR_BASE, ACC_IRQ_CLR) = ACC_IRQ_ALL;
    REG32(IRQC_BASE, IRQC_IAR) = IRQC_ACC_BIT;
    // irq_ctrl:使能中断号4 + 主使能 ME
    REG32(IRQC_BASE, IRQC_IER) = IRQC_ACC_BIT;
    REG32(IRQC_BASE, IRQC_MER) = 1u;
    // CPU:mie.MEIE(bit11) + mstatus.MIE(bit3)
    __asm__ volatile("csrs mie, %0" :: "r"(1u<<11));
    __asm__ volatile("csrs mstatus, %0" :: "r"(1u<<3));
}

// 等算子完成:wfi 睡到中断把 g_acc_irq_hit 置 1。
// is_done: 各 driver 传的"读 done 判断函数",返回非0=完成(如 return ELEM_DONE()==1)。中断版仅作双确认(可忽略)。
static inline int wait_acc_done(int (*is_done)(void)){
    int timeout = 40000000;
    g_acc_irq_hit = 0;
    while(!g_acc_irq_hit && --timeout>0){
        __asm__ volatile("wfi");   // 睡到任何中断;醒来检查是不是加速器的
    }
    (void)is_done;   // 中断版:g_acc_irq_hit 即完成信号(与 CSR done 同源)
    return timeout>0;
}

#else
// ====================== 轮询版(默认,永久保留)======================
#define IRQ_TRAP 0

static inline void irq_setup(void){ /* 轮询无需中断初始化 */ }

// 轮询:调 is_done() 直到返回非0。
// is_done: 各 driver 传的判断函数(读自己那个算子窗口的 STATUS.done)。
static inline int wait_acc_done(int (*is_done)(void)){
    int timeout = 40000000;
    while(!is_done() && --timeout>0) { /* busy-wait */ }
    return timeout>0;
}
#endif

#endif // _ACC_IRQ_H_
