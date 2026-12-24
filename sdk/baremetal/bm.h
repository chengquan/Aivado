//-----------------------------------------------------------------
// bm.h —— 裸机外设驱动(直接读写物理 MMIO,MMU 关)。
// UART / GPIO / SPI 的简单操作 + 打印帮手。
//-----------------------------------------------------------------
#ifndef BM_H
#define BM_H
#include "../soc.h"

//================= D-cache 维护(biRISC-V 自定义 CSR) =================
// 0x80000000..0x83FFFFFF 是写回式可缓存区(riscv_top 的 MEM_CACHE_ADDR_MIN/MAX)。CPU 和加速器 DMA 共用 DRAM,
// 做法是:加速器开跑前 dcache_flush() —— 把 CPU 的脏行写回、整片缓存作废;从那以后到加速器 done,CPU 不碰
// 加速器要读写的区域。这样 done 之后缓存里不会有那片区域的陈旧行,CPU 直接读就是加速器写的。
//   CSR 0x3a0 DFLUSH       整片写回 + 作废。整片操作只有这一个。
//   CSR 0x3a1 DWRITEBACK   只写回【一行】(行地址 = rs1)。
//   CSR 0x3a2 DINVALIDATE  只作废【一行】(行地址 = rs1),脏的也直接丢,不写回。
// 两种 bit:老 bit 的 MMU(src/core/biriscv_mmu.v)给 0x3a1 / 0x3a2 送的不是 rs1,而是「CPU 上一次
//   load/store 的地址」,`csrw 0x3a2, zero` 会丢掉 CPU 最后碰过的那一行(刚写的全局变量随之丢失,
//   docs/性能优化与问题定位-台账.md §2);新 bit 的 biriscv_mmu.v 送 rs1,dcache_core.v 作废时按 rs1 查标签。
//   下面两个函数在新、老 bit 上效果相同:
//   dcache_invalidate()     先读一次 UART 状态寄存器(不可缓存、读了没有副作用),让「上一次访存」落在
//                           不可缓存区,再 csrw 0x3a2, zero —— 老 bit 上作废落空,新 bit 上作废地址 0(不在
//                           可缓存区)也落空。也就是说它什么行都不丢:不会有陈旧行这件事由开跑前的
//                           dcache_flush() 保证(见上),这里只留一个「从这里起读加速器的结果」的标记。
//                           读和 csrw 写在同一段 asm 里,编译器在中间插不进别的访存。
//   dcache_writeback_line(p) 先读 p,再 csrw 0x3a1, p:老 bit 上「上一次访存」就是 p,新 bit 上 rs1 就是 p,
//                           都写回 p 所在的那一行。要把整片缓存写回,用 dcache_flush()。
static inline void dcache_invalidate(void)
{
    uint32_t t;
    __asm__ volatile ("lw %0, %2(%1)\n\tcsrw 0x3a2, zero" : "=&r"(t) : "r"(UART_BASE), "i"(UART_STATUS) : "memory");
}
static inline void dcache_writeback_line(const volatile void *p)
{
    uint32_t t;
    __asm__ volatile ("lw %0, 0(%1)\n\tcsrw 0x3a1, %1" : "=&r"(t) : "r"(p) : "memory");
}
// INVAL_FENCE:invalidate 后加 fence,强制 CPU 等 invalidate 状态机
//   + 所有未决访存完成再继续。原因:invalidate(csrw,立即返回)后 CPU 若不等其
//   后台状态机完成就读引擎数据,会撞上野值回写窗口(引擎 FP16 数据读进错的寄存器,崩点随
//   布局漂移,污染源固定是 invalidate 后的那次读)。-DINVAL_FENCE 启用带 fence 的版本。
#ifdef INVAL_FENCE
static inline void dcache_invalidate_f(void)
{
    uint32_t t;
    __asm__ volatile ("lw %0, %2(%1)\n\tcsrw 0x3a2, zero\n\tfence" : "=&r"(t) : "r"(UART_BASE), "i"(UART_STATUS) : "memory");
}
#define dcache_invalidate dcache_invalidate_f
#endif
#ifdef INVAL_DUMMY
// 野值读的软件缓解(-DINVAL_DUMMY):invalidate 后做几次对固定安全地址的哑读,消费掉 LSU 响应 FIFO
//   里 invalidate 那笔可能错位的 entry,把污染窗口用确定的良性读填掉,再进真正的读引擎数据。
//   固定地址 0x80000000(程序区首,恒有效)。多读几次覆盖 FIFO 深度 2 + 流水线深度。
static inline void dcache_invalidate_d(void){
    uint32_t t;
    __asm__ volatile ("lw %0, %2(%1)\n\tcsrw 0x3a2, zero" : "=&r"(t) : "r"(UART_BASE), "i"(UART_STATUS) : "memory");
    volatile uint32_t *p=(volatile uint32_t*)0x80000000u;
    (void)p[0]; (void)p[1]; (void)p[2]; (void)p[3];   // 哑读排空 FIFO 错位窗口
    __asm__ volatile ("" ::: "memory");
}
#define dcache_invalidate dcache_invalidate_d
#endif
static inline void dcache_flush(void)      { __asm__ volatile ("csrw 0x3a0, zero" ::: "memory"); }

//================= UART =================
static inline void uart_putc(char c)
{
    while (REG32(UART_BASE, UART_STATUS) & UART_ST_TXFULL) {}   // 等 TX 不满
    REG32(UART_BASE, UART_TX) = (uint8_t)c;
}
//================= 仿真魔术退出 =================
// 写 SIM_EXIT_ADDR(DRAM+64MB):链接脚本只用低 32MB、tb RAM 模型 72MB,程序数据永远
// 碰不到这里;tb 的 axi4_ram_wide 监测到对它的写就结束仿真(真芯片无此约定,勿在硅上调)。
// 顺序:先等 UART 发空(TXEMPTY),再写魔术字并 flush(0x8 区写回制,不 flush 落不到总线)。
//================= 加速器数据放在哪一侧的 DDR =================
// 不定义 PS_DDR:数据在 0x80000000 起那段(纯 PS 平台上 = PS 0x4000_0000 起,与程序同一段;交付固件都这样编)。
// 定义 PS_DDR:数据挪到 0xC0000000 起 1 GiB 的窗口(= PS 0x0 起;以前混合平台上这是 PL / PS 两块 DDR 之分,2026-12-09 删了)。
//   程序、栈、SIM_EXIT_ADDR 在 0x80000000 那段,装载器 ROM 在 PL(0x8F)。CPU 的缓存只覆盖 0x80000000..0x83FFFFFF,窗口里的数据 CPU 直接读写(不经缓存)。
#ifdef PS_DDR
#define DDR_DATA(a) ((uint32_t)(a) + 0x40000000u)
#else
#define DDR_DATA(a) (a)
#endif

#define SIM_EXIT_ADDR  0x84000000u
#define SIM_EXIT_MAGIC 0x600D0000u          /* 低 16 位携带退出码 */
static inline void sim_exit(unsigned int code)
{
    while (!(REG32(UART_BASE, UART_STATUS) & UART_ST_TXEMPTY)) {}
    *(volatile unsigned int *)SIM_EXIT_ADDR = SIM_EXIT_MAGIC | (code & 0xFFFFu);
    dcache_flush();
    for (;;) {}
}

//================= 跑完回装载器 =================
// 跑完不停在 sim_exit 的死循环里(那样板上要重烧 bit 才能再跑),而是回到驻留的装载器。
// 先照 sim_exit 写魔术字(仿真台看到它就结束,仿真里行为不变),再跳回 boot ROM 里的装载器
// (0x8F000000,纯 PS 平台 zcu102_top_psonly.v 的 reset_vector;以前删掉的 PL DDR4 / 混合平台也是这个地址)。
// 和 acc_gpt2.c 等 LLM 固件的 DONE() 同一个写法:先等 UART 发空,D-cache 写回并作废(csr 0x3a0)、fence,再跳。
// 之后 `aivado deploy` 可以直接再跑,不用重烧 bit。只在正常结束时用;超时 / 出错的路径停在原地,方便看现场。
#define LOADER_ENTRY 0x8F000000u
static inline void finish_to_loader(unsigned int code)
{
    while (!(REG32(UART_BASE, UART_STATUS) & UART_ST_TXEMPTY)) {}
    *(volatile unsigned int *)SIM_EXIT_ADDR = SIM_EXIT_MAGIC | (code & 0xFFFFu);
    __asm__ volatile("csrw 0x3a0, zero; fence" ::: "memory");
    ((void (*)(void))LOADER_ENTRY)();
    for (;;) {}
}

static inline void uart_puts(const char *s)
{
    while (*s) {
        if (*s == '\n') uart_putc('\r');                       // \n -> \r\n
        uart_putc(*s++);
    }
}
static inline int uart_getc_nb(void)                            // 非阻塞:无字符返回 -1
{
    if (REG32(UART_BASE, UART_STATUS) & UART_ST_RXVALID)
        return (int)(REG32(UART_BASE, UART_RX) & 0xff);
    return -1;
}
static inline void uart_puthex(uint32_t v)                     // 打印 8 位十六进制
{
    uart_puts("0x");
    for (int i = 28; i >= 0; i -= 4) {
        uint32_t nib = (v >> i) & 0xf;
        uart_putc(nib < 10 ? ('0' + nib) : ('a' + nib - 10));
    }
}

//================= GPIO =================
// dir: 1=输出 0=输入(按位)。设方向后用 gpio_write 驱动输出引脚。
static inline void gpio_set_dir(uint32_t mask)  { REG32(GPIO_BASE, GPIO_DIRECTION) = mask; }
static inline void gpio_write(uint32_t val)     { REG32(GPIO_BASE, GPIO_OUTPUT)    = val; }
static inline uint32_t gpio_read(void)          { return REG32(GPIO_BASE, GPIO_INPUT); }

//================= SPI (Xilinx AXI SPI) =================
static inline void spi_init(void)
{
    REG32(SPI_BASE, SPI_SRR) = 0x0000000a;                      // 软复位
    REG32(SPI_BASE, SPI_SSR) = 0xffffffff;                      // 先全不选(低有效)
    // 使能 + 主模式 + 复位收发 FIFO
    REG32(SPI_BASE, SPI_CR)  = SPI_CR_ENABLE | SPI_CR_MASTER | SPI_CR_TXRST | SPI_CR_RXRST;
}
// 选中从设备0、发一字节、收一字节(全双工)
static inline uint8_t spi_xfer(uint8_t tx)
{
    REG32(SPI_BASE, SPI_SSR) = ~1u;                             // 选从0(对应位拉低)
    REG32(SPI_BASE, SPI_DTR) = tx;
    while (REG32(SPI_BASE, SPI_SR) & SPI_SR_RXEMPTY) {}         // 等收到
    uint8_t rx = REG32(SPI_BASE, SPI_DRR) & 0xff;
    REG32(SPI_BASE, SPI_SSR) = 0xffffffff;                      // 取消选中
    return rx;
}

//================= 杂项 =================
static inline uint32_t timer_now(void) { return REG32(TIMER_BASE, TIMER_VALUE); }
static inline void delay(uint32_t n)   { for (volatile uint32_t i = 0; i < n; i++) {} }

#endif // BM_H
