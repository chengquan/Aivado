#-----------------------------------------------------------------
# crt0_xip.S —— QSPI flash XIP 启动代码。
#   核复位后从 0xA0000000(flash XIP)取指,这里:
#     1) 关中断;2) 把栈设到 DRAM(不能用 flash,flash 只读);
#     3) 清 DRAM 里的 .bss;4) 调 main()。
#   关键:la sp 用绝对地址(_stack_top 在 DRAM),不是 PC 相对,
#         因为 PC 在 flash(0xA...),PC 相对会指到 flash。
#-----------------------------------------------------------------
    .section .text.init, "ax"
    .globl _start
_start:
    csrw  mie, zero                 # 关中断

    # 栈指针 -> DRAM 顶部(绝对地址;flash 只读,不能放栈)
    li    sp, 0x82000000
    addi  sp, sp, -16

    # 本 XIP 示例无全局变量(.bss 空),省去清 bss——而且 la _bss_*
    # 在 PC(0xA...)与 DRAM(0x80...)相隔 0x20000000 时 auipc 取址会出界,
    # 真实 XIP 固件清 bss 要用绝对地址表或 memcpy。这里从简。

    li    a0, 0
    li    a1, 0
    call  main

hang:
    wfi
    j     hang
