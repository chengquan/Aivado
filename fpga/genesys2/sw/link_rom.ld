/* 装载器 ROM 链接脚本:8KB BRAM @0x8F000000(boot ROM 窗口,顶层地址分流) */
OUTPUT_ARCH("riscv")
ENTRY(_start)
MEMORY
{
    ROM (rwx) : ORIGIN = 0x8F000000, LENGTH = 8K
}
_stack_top = ORIGIN(ROM) + LENGTH(ROM) - 16;
SECTIONS
{
    .text   : { *(.text.init) *(.text*) } > ROM
    .rodata : { *(.rodata*) *(.srodata*) } > ROM
    .data   : { *(.data*) *(.sdata*) } > ROM
    .bss    : {
        _bss_start = .;
        *(.bss*) *(.sbss*) *(COMMON)
        _bss_end = .;
    } > ROM
}
