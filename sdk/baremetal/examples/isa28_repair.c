//-----------------------------------------------------------------
// isa28_repair.c —— ISA-28 三层修复闭环演示(全剧本)
//
//   故障一(上电即错):victim1 入口取指字翻 1 bit,由 inject_demo.py 离线打进镜像
//   故障二(运行中错):victim2 入口取指字翻 2 bit,程序自己在 ③ 步注入
//
//   剧本:
//    ① 调 victim1:硬件取指实时纠正,算对;CSR 0xFC0 计数、0xFC1 首错 PC 可见
//    ② 清道夫扫 .text:软件用 ECC 自身信息定位+纠正+写回 → 内存修净 → 快照金源
//    ③ 运行时把 victim2 入口打翻 2 bit;调 victim2 → fatal → 非法指令陷入 →
//       handler 按 mepc 定位、确认双 bit、金源恢复 → fence.i → mret 原地重试
//    ④ 终检全 .text 无残错 → PASS
//
//   软件 SECDED 与 RTL/isa28.py 同一套码(物理位映射按同一规则构造)。
//-----------------------------------------------------------------
#include "../bm.h"

#define CSR_ISA28_CNT 0xFC0   // {fatal[15:0], corrected[15:0]} 只读
#define CSR_ISA28_PC  0xFC1   // 复位后首个错误的取指 PC       只读

extern char _etext[];                     // link_isa28.ld 提供(.text 末,8B 对齐)
#define TEXT_BASE 0x80000000u
#define MAX_WORDS 4096u

static inline uint32_t csr_cnt(void) { uint32_t v; __asm__ volatile("csrr %0, 0xFC0" : "=r"(v)); return v; }
static inline uint32_t csr_pc(void)  { uint32_t v; __asm__ volatile("csrr %0, 0xFC1" : "=r"(v)); return v; }
static inline void     ifence(void)  { __asm__ volatile(".word 0x0000100f" ::: "memory"); } // fence.i(march 无 zifencei,用裸编码)

//---------------------------------------------------------- 软件 SECDED --
// 物理位映射(与 isa28.py 的 _PHYS 构造规则逐位一致)
static uint8_t phys[64];
static void secded_init(void)
{
    static const uint8_t chk[6]  = {1, 2, 4, 8, 16, 32};
    static const uint8_t chkp[6] = {1, 2, 3, 32, 33, 34};
    uint8_t dp = 0, j, k, is_chk;
    phys[0] = 0;  phys[63] = 35;
    for (k = 0; k < 6; k++) phys[chk[k]] = chkp[k];
    for (j = 1; j < 63; j++) {
        is_chk = 0;
        for (k = 0; k < 6; k++) if (j == chk[k]) is_chk = 1;
        if (is_chk) continue;
        phys[j] = (uint8_t)(dp < 28 ? 4 + dp : 36 + (dp - 28));
        dp++;
    }
}

// 检一个 8B 对齐取指字。返回 0=干净 1=单bit已修复(调用方写回) -1=不可纠
static int secded_check_fix(uint32_t *lo, uint32_t *hi)
{
    uint64_t raw = ((uint64_t)*hi << 32) | *lo;
    uint32_t syn = 0, par = 0, j;
    for (j = 0; j < 64; j++) {
        uint32_t b = (uint32_t)((raw >> phys[j]) & 1u);
        par ^= b;
        if (j >= 1 && b) syn ^= j;
    }
    if (!par && !syn) return 0;
    if (par) {                                  // 单位错:翻回 syndrome 指的位
        raw ^= (uint64_t)1u << phys[syn & 63];
        *lo = (uint32_t)raw;
        *hi = (uint32_t)(raw >> 32);
        return 1;
    }
    return -1;                                  // 双位错:检出不可纠
}

//---------------------------------------------------------- 三层修复 --
static uint32_t golden[MAX_WORDS];              // .text 金源(转码形态原样)

static int scrub_text(void)                     // 清道夫:单bit 全修,返回修复数
{
    volatile uint32_t *p = (volatile uint32_t *)TEXT_BASE;
    uint32_t words = ((uint32_t)_etext - TEXT_BASE) / 4, i;
    int fixed = 0;
    for (i = 0; i < words; i += 2) {
        uint32_t lo = p[i], hi = p[i + 1];
        int r = secded_check_fix(&lo, &hi);
        if (r == 1) {
            p[i] = lo; p[i + 1] = hi;
            dcache_writeback_line(&p[i]);       // 修好的这一行写回 DRAM,取指从 DRAM 重读才是对的
            uart_puts("  [scrub] 单bit修复 @"); uart_puthex(TEXT_BASE + i * 4); uart_puts("\n");
            fixed++;
        }
    }
    if (fixed) ifence();
    return fixed;
}

static volatile int g_restored = 0;             // fatal 兜底次数
void __attribute__((interrupt("machine"))) trap_handler(void)
{
    uint32_t mepc, mcause;
    __asm__ volatile("csrr %0, mepc"   : "=r"(mepc));
    __asm__ volatile("csrr %0, mcause" : "=r"(mcause));
    if (mcause == 2) {                          // 非法指令(fatal 喂全 0 所致)
        uint32_t a = mepc & ~7u;
        volatile uint32_t *p = (volatile uint32_t *)a;
        uint32_t lo = p[0], hi = p[1];
        if (secded_check_fix(&lo, &hi) < 0) {   // 确认双bit ECC 错,非真非法指令
            uint32_t off = (a - TEXT_BASE) / 4;
            p[0] = golden[off]; p[1] = golden[off + 1];
            dcache_writeback_line(p); ifence();
            g_restored++;
            uart_puts("  [trap] 双bit@"); uart_puthex(a);
            uart_puts(" 金源恢复,mret 重试\n");
            return;                             // mepc 不动:原地重试
        }
    }
    uart_puts("  [trap] 非 ECC 异常 mcause="); uart_puthex(mcause);
    uart_puts(" mepc="); uart_puthex(mepc); uart_puts(",停机\n");
    sim_exit(1);
}

//---------------------------------------------------------- 受害函数 --
uint32_t __attribute__((noinline, aligned(8))) victim1(uint32_t x)
{
    return x * 3u + 7u;                         // 入口字由镜像注错(1 bit)
}
uint32_t __attribute__((noinline, aligned(8))) victim2(uint32_t x)
{
    return x * 5u + 11u;                        // 入口字由 ③ 运行时注错(2 bit)
}

int main(void)
{
    uint32_t words = ((uint32_t)_etext - TEXT_BASE) / 4;
    volatile uint32_t *text = (volatile uint32_t *)TEXT_BASE;
    uint32_t c0, c1, i;

    secded_init();
    uart_puts("== ISA-28 修复闭环演示 ==\n");
    if (words > MAX_WORDS) { uart_puts("text 过大\n"); sim_exit(1); }
    __asm__ volatile("csrw mtvec, %0" :: "r"(trap_handler));

    // ① 上电即错的单 bit:硬件取指实时纠正,victim1 照常算对
    c0 = csr_cnt();
    uint32_t r1 = victim1(10);
    c1 = csr_cnt();
    uart_puts("[1] victim1(10)="); uart_puthex(r1);
    uart_puts(r1 == 37 ? " 正确(硬件边纠边跑)\n" : " 错!\n");
    uart_puts("    CSR纠错计数 "); uart_puthex(c0 & 0xffff);
    uart_puts(" -> "); uart_puthex(c1 & 0xffff);
    uart_puts("  首错PC="); uart_puthex(csr_pc()); uart_puts("\n");

    // ② 清道夫修净内存,然后快照干净金源
    int fixed = scrub_text();
    uart_puts("[2] scrub 修复 "); uart_puthex((uint32_t)fixed);
    uart_puts(" 个取指字,快照金源\n");
    for (i = 0; i < words; i++) golden[i] = text[i];

    // ③ 运行时注入双 bit(翻 victim2 入口字物理位 4 和 12,均为数据位)
    {
        volatile uint32_t *v2 = (volatile uint32_t *)(((uint32_t)&victim2) & ~7u);
        v2[0] ^= (1u << 4) | (1u << 12);
        dcache_writeback_line(v2); ifence();
    }
    uint32_t r2 = victim2(10);
    uart_puts("[3] victim2(10)="); uart_puthex(r2);
    uart_puts(r2 == 61 ? " 正确(trap 金源自救)\n" : " 错!\n");

    // ④ 终检:全 .text 干净
    int left = 0;
    for (i = 0; i < words; i += 2) {
        uint32_t lo = text[i], hi = text[i + 1];
        if (secded_check_fix(&lo, &hi) != 0) left++;
    }
    uart_puts("[4] 终检残错 "); uart_puthex((uint32_t)left);
    int pass = (left == 0 && r1 == 37 && r2 == 61 && fixed >= 1 && g_restored == 1);
    uart_puts(pass ? "  === 全部 PASS ===\n" : "  === FAIL ===\n");
    sim_exit(!pass);
    return 0;
}
