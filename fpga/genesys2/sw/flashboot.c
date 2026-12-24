// flashboot.c —— flash 自引导 stub(SW0=上 时由 qspi_boot 硬件搬到 0x8F000000 执行)
// flash 布局(pack_flash.py 生成):
//   [0..8K)    本 stub(qspi_boot 硬件用 03h 搬运)
//   [8K..)     段表:magic 'QFB1' u32 | n u32 | n×{flash_off,dest,len} | entry u32
//   之后       各段数据
// 职责:按段表把 Linux(SBI/内核/dtb)从 flash 读进 DDR,刷 cache 后跳转 —— 脱机自启动。
#include "../../../sdk/baremetal/bm.h"
#include "qspi_flash.h"

#define TAB_OFF   8192u
#define MAGIC     0x31424651u   // 'QFB1' 小端

int main(void)
{
    uart_puts("FBOOT\n");
    unsigned int hdr[2];
    qflash_read(TAB_OFF, (unsigned char *)hdr, 8);
    if (hdr[0] != MAGIC) { uart_puts("FBOOT: bad magic\n"); for (;;) {} }
    unsigned int n = hdr[1];
    unsigned int ent[3];
    for (unsigned int i = 0; i < n; i++) {
        qflash_read(TAB_OFF + 8 + i * 12, (unsigned char *)ent, 12);
        uart_puts("seg "); uart_puthex(ent[1]); uart_puts(" len "); uart_puthex(ent[2]); uart_puts("\n");
        qflash_read(ent[0], (unsigned char *)ent[1], ent[2]);
    }
    unsigned int entry;
    qflash_read(TAB_OFF + 8 + n * 12, (unsigned char *)&entry, 4);
    uart_puts("go "); uart_puthex(entry); uart_puts("\n");
    dcache_flush();
    __asm__ volatile("fence.i");
    ((void (*)(void))entry)();
    return 0;
}
