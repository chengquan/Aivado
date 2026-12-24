//-----------------------------------------------------------------
// cacheops_test.c —— tb_cacheops 上跑的固件:D-cache 维护命令作用在哪一行,五项,逐项 PASS / FAIL。
//
//   T1  刚写进全局变量的值,紧接着裸 `csrw 0x3a2, zero` 之后还在(板上 VGG-16 测时固件丢计数的那个形状)
//   T2  裸 `csrw 0x3a2, A`:「加速器」改了 DRAM 里的 A 之后,作废 A 那一行,再读到的是新值
//   T3  裸 `csrw 0x3a1, B`:B 那一行的脏数据写回 DRAM(经台里的不可缓存别名 0x85xx_xxxx 看 DRAM)
//   T4  bm.h 的 dcache_invalidate():刚写的全局变量不丢
//   T5  bm.h 的 dcache_writeback_line(p):p 那一行写回 DRAM
//
//   T1..T3 测的是 RTL 本身:MMU 必须给维护命令送本条指令的地址(送上一次 load/store 的地址时三项都不过),
//   dcache_core 进 INVALIDATE 时必须按本条命令的地址读标签(否则 T2 不过)。T4、T5 是 bm.h 的两个函数,
//   不论 RTL 有没有这两处问题都要过 —— 这正是它们的用处。末行「CACHEOPS PASS」或「CACHEOPS FAIL n」。
//-----------------------------------------------------------------
#include "../bm.h"          // 经 -I sdk/baremetal/examples 找到 sdk/baremetal/bm.h
#include "acc_addr_map.h"
#include "acc_csr.h"

static void phex(uint32_t v){ uart_puts("0x"); for(int i=28;i>=0;i-=4){ int d=(v>>i)&15; uart_putc(d<10?'0'+d:'a'+d-10); } }
static int fails;
static void verdict(int ok){ if(ok) uart_puts(" PASS\n"); else { fails++; uart_puts(" FAIL\n"); } }
static volatile uint32_t g_x[8] __attribute__((aligned(32)));   // 占满一行,T1 / T4 用

int main(void)
{
    uart_puts("\ncacheops: start\n");

    // T1:写进去,紧接着作废(作废前最后一次访存就是这条 store)
    dcache_flush();
    g_x[3] = 0x12345678u;
    __asm__ volatile ("csrw 0x3a2, zero" ::: "memory");
    dcache_flush();
    { uint32_t v = g_x[3]; uart_puts("T1 global after csrw 0x3a2,zero = "); phex(v); verdict(v == 0x12345678u); }

    // T2:A 先进缓存(干净的旧值),「加速器」改 DRAM,作废 A,再读
    { volatile uint32_t *A = (volatile uint32_t *)0x80200040u;
      dcache_flush();
      *A = 0x11111111u; dcache_flush();                          // DRAM 里是 0x11111111
      (void)*A;                                                  // 缓存里留一份
      acc_csr_start(ACC_WIN_CONVI8, 1);                          // 台在起跑时往 DRAM 的 A 写 0x22222222
      while (!acc_csr_done(ACC_WIN_CONVI8)) {}
      __asm__ volatile ("csrw 0x3a2, %0" :: "r"(A) : "memory");
      uint32_t v = *A; uart_puts("T2 A after csrw 0x3a2,A = "); phex(v); verdict(v == 0x22222222u); }

    // T3:B 写脏,读一次别名(DRAM 里还是 0),写回 B,再看别名
    { volatile uint32_t *B = (volatile uint32_t *)0x80200080u, *Bu = (volatile uint32_t *)0x85200080u;
      dcache_flush();
      *B = 0x33333333u;
      uint32_t v0 = *Bu;
      __asm__ volatile ("csrw 0x3a1, %0" :: "r"(B) : "memory");
      uint32_t v1 = *Bu; uart_puts("T3 DRAM of B: "); phex(v0); uart_puts(" -> "); phex(v1); verdict(v1 == 0x33333333u); }

    // T4:bm.h 的 dcache_invalidate()
    dcache_flush();
    g_x[5] = 0x44444444u;
    dcache_invalidate();
    dcache_flush();
    { uint32_t v = g_x[5]; uart_puts("T4 global after dcache_invalidate() = "); phex(v); verdict(v == 0x44444444u); }

    // T5:bm.h 的 dcache_writeback_line()
    { volatile uint32_t *C = (volatile uint32_t *)0x802000c0u, *Cu = (volatile uint32_t *)0x852000c0u;
      dcache_flush();
      *C = 0x55555555u;
      uint32_t v0 = *Cu;
      dcache_writeback_line(C);
      uint32_t v1 = *Cu; uart_puts("T5 DRAM of C: "); phex(v0); uart_puts(" -> "); phex(v1); verdict(v1 == 0x55555555u); }

    if (fails) { uart_puts("CACHEOPS FAIL "); uart_putc('0' + fails); uart_puts("\n"); }
    else uart_puts("CACHEOPS PASS\n");
    sim_exit(fails);
    return 0;
}
