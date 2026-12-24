/*-----------------------------------------------------------------
 * link_xip.ld —— QSPI flash XIP 链接脚本。
 *   .text/.rodata 放 XIP 窗口 0xA0000000(片外 flash,只读,原地执行);
 *   .data/.bss/栈 放 DRAM 0x80000000(可写)。
 *   注:本精简示例无可写初始化数据(.data),.bss 清零在 DRAM;
 *       栈顶放 DRAM 高处。crt0_xip.S 负责把 sp 设到 DRAM。
 *-----------------------------------------------------------------*/
OUTPUT_ARCH("riscv")
ENTRY(_start)

MEMORY
{
    XIP  (rx)  : ORIGIN = 0xA0000000, LENGTH = 16M     /* flash XIP 区(取指/rodata)*/
    DRAM (rw)  : ORIGIN = 0x80000000, LENGTH = 32M     /* RAM(栈/.bss/.data)*/
}

_stack_top = ORIGIN(DRAM) + LENGTH(DRAM) - 16;

SECTIONS
{
    . = ORIGIN(XIP);

    .text : {
        *(.text.init)          /* crt0 的 _start 必须最前(reset_vector=0xA0000000 落点)*/
        *(.text .text.*)
    } > XIP

    .rodata : { *(.rodata .rodata.*) *(.srodata*) } > XIP

    /* 可写段放 DRAM。本示例 .data 为空;.bss 清零。*/
    .bss (NOLOAD) : {
        _bss_start = .;
        *(.bss .bss.*) *(.sbss*) *(COMMON)
        _bss_end = .;
    } > DRAM

    _end = .;
}
