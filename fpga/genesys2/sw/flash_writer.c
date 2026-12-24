// flash_writer.c —— 烧写 flash 的裸机程序(经 UART 装载器灌进 DDR 跑一次)
// 约定:镜像已由装载器放在 0x81000000:magic 'QFW1' u32 | total_len u32 | 数据...
//   本程序擦除 flash[0..total) 并逐页编程 + 03h 读回校验,串口报进度。
// 用法(host):send_image.py --load flash_image.hdr.bin@0x81000000
//            --load flash_writer.bin@0x80000000 --go 0x80000000(两个 --load 一条命令)
#include "../../../sdk/baremetal/bm.h"
#include "qspi_flash.h"

#define SRC_HDR  0x81000000u
#define MAGIC    0x31574651u    // 'QFW1'

int main(void)
{
    uart_puts("FWRITER\n");
    volatile unsigned int *hdr = (volatile unsigned int *)SRC_HDR;
    if (hdr[0] != MAGIC) { uart_puts("bad magic\n"); for (;;) {} }
    unsigned int total = hdr[1];
    const unsigned char *src = (const unsigned char *)(SRC_HDR + 8);

    uart_puts("erase...\n");
    for (unsigned int off = 0; off < total; off += 65536u) {
        qflash_erase(off);
        uart_putc('.');
    }
    uart_puts("\nprogram...\n");
    for (unsigned int off = 0; off < total; off += 256u) {
        unsigned int n = (total - off) > 256u ? 256u : (total - off);
        qflash_program_page(off, src + off, n);
        if ((off & 0xFFFFu) == 0) uart_putc('#');
    }
    uart_puts("\nverify...\n");
    static unsigned char buf[256];
    for (unsigned int off = 0; off < total; off += 256u) {
        unsigned int n = (total - off) > 256u ? 256u : (total - off);
        qflash_read(off, buf, n);
        for (unsigned int i = 0; i < n; i++)
            if (buf[i] != src[off + i]) {
                uart_puts("MISMATCH @"); uart_puthex(off + i); uart_puts("\n");
                for (;;) {}
            }
        if ((off & 0xFFFFu) == 0) uart_putc('=');
    }
    uart_puts("\nFLASH OK - 拨 SW0 到下,按复位即从 flash 自启动(FBOOT);拨上=UART 装载器(LDR1)\n");
    for (;;) {}
    return 0;
}
