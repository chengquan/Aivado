//-----------------------------------------------------------------
// xip_helloworld.c —— 最简单的 flash XIP "Hello, World!" 裸机示例。
//   .text/.rodata 链接在 0xA0000000(片外 QSPI flash),CPU 复位即从 flash
//   经 0xEB 四线原地取指执行;栈在 DRAM。不拷到 RAM。
//
//   用 link_xip.ld + crt0_xip.S 编译(GUI「QSPI XIP启动」或命令行,见 README)。
//-----------------------------------------------------------------
#include "../bm.h"

int main(void)
{
    uart_puts("Hello, World! —— 我从 QSPI flash 原地(XIP)跑起来了。\n");
    return 0;
}
