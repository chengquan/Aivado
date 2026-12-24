// loader.c —— boot ROM 里的 UART 装载器(阶段②:把 Linux 镜像/磁盘灌进 DDR 再跳转)
// 跑在 0x8F000000 的 8KB BRAM ROM(reset_vector 指到这),链接脚本 link_rom.ld。
// 二进制协议(host 侧 send_image.py 驱动,全部小端):
//   'R' addr[4] len[4] data[len] csum[4]   → 写一段;csum=数据逐字节累加和
//                                            回 'K'=OK / 'E'=校验错
//   'T' addr[4] len[4]                      → DDR 自测(写地址模式再读回)
//                                            回 'K'=PASS / 'E'=FAIL
//   'G' addr[4]                             → 跳转执行(不回);仿 reset 入口
// 波特率 = 综合期 UART_BIT_DIV 决定(阶段② BIT_DIV=24 → 50MHz/25 = 2M baud)。
#include "../../../sdk/baremetal/bm.h"
#include "qspi_flash.h"

// ★统一 boot:硬件恒不搬 flash,本 loader 读 GPIO bit0(SW0)自行分支:
//   SW0=1(gpio bit0=1) → UART 装载器(等 host,LDR1);
//   SW0=0(gpio bit0=0) → 软件读 flash 段表把 Linux 搬进 DDR 跳转(FBOOT)。
// 这样 BRAM 里始终是本 loader,永不被 stub 覆盖 → 切 SW0+复位可任意来回切换。
#define FB_TAB_OFF  8192u
#define FB_MAGIC    0x31424651u   // 'QFB1'
static void flash_boot(void)      // == 原 flashboot.c 逻辑,并进 loader
{
    uart_puts("FBOOT\n");
    unsigned int hdr[2];
    qflash_read(FB_TAB_OFF, (unsigned char *)hdr, 8);
    if (hdr[0] != FB_MAGIC) { uart_puts("FBOOT: bad magic\n"); for (;;) {} }
    unsigned int n = hdr[1], ent[3];
    for (unsigned int i = 0; i < n; i++) {
        qflash_read(FB_TAB_OFF + 8 + i * 12, (unsigned char *)ent, 12);
        uart_puts("seg "); uart_puthex(ent[1]); uart_puts(" len "); uart_puthex(ent[2]); uart_puts("\n");
        qflash_read(ent[0], (unsigned char *)ent[1], ent[2]);
    }
    unsigned int entry;
    qflash_read(FB_TAB_OFF + 8 + n * 12, (unsigned char *)&entry, 4);
    uart_puts("go "); uart_puthex(entry); uart_puts("\n");
    dcache_flush();
    __asm__ volatile("fence.i");
    ((void (*)(void))entry)();
}

static int uart_getc(void)                    // 阻塞读(bm.h 只有非阻塞版)
{
    int c;
    while ((c = uart_getc_nb()) < 0) {}
    return c;
}

static unsigned rd_u32(void)
{
    unsigned v = 0;
    for (int i = 0; i < 4; i++) v |= ((unsigned)(unsigned char)uart_getc()) << (i * 8);
    return v;
}

int main(void)
{
    // ★读 GPIO bit0(=SW0):0=flash 自启动,1=UART 装载器。硬件不再搬 flash,分支全在软件。
    if ((gpio_read() & 1u) == 0u) { flash_boot(); for (;;) {} }   // flash 模式:读 flash 跳转(不返回)
    uart_puts("LDR1\n");                      // host 侧握手标志(UART 模式)
    for (;;) {
        int c = uart_getc();
        if (c == 'R') {
            unsigned addr = rd_u32(), len = rd_u32(), sum = 0;
            volatile unsigned char *p = (volatile unsigned char *)addr;
            for (unsigned i = 0; i < len; i++) {
                unsigned char b = (unsigned char)uart_getc();
                p[i] = b; sum += b;
            }
            uart_putc(sum == rd_u32() ? 'K' : 'E');
        } else if (c == 'T') {
            unsigned addr = rd_u32(), len = rd_u32();
            volatile unsigned *p = (volatile unsigned *)addr;
            unsigned n = len / 4, ok = 1;
            for (unsigned i = 0; i < n; i++) p[i] = addr + i * 4;      // 地址模式
            for (unsigned i = 0; i < n; i++) if (p[i] != addr + i * 4) { ok = 0; break; }
            uart_putc(ok ? 'K' : 'E');
        } else if (c == 'G') {
            unsigned addr = rd_u32();
            dcache_flush();                    // 灌进去的镜像落 DRAM + 清指令视野
            __asm__ volatile("fence.i");
            ((void (*)(void))addr)();
        }
        // 其它字节忽略(容忍串口噪声)
    }
    return 0;
}
