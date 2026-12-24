/* link_isa28.ld —— ISA28(取指字 SECDED)专用链接脚本。
 *   与公用 link.ld 的唯一差别:.text 末尾 `. = ALIGN(8)` + 导出 `_etext`。
 *   ISA28 的取指字 = 2 条指令,所以 .text 必须 8B 对齐、尾部不能和 .rodata 拼进同一个字;
 *   `_etext` 给 examples/isa28_repair.c 的软件 SECDED 清道夫扫 .text 用。
 * 单独成文件的原因:这两行放进公用 link.ld 会改变所有裸机固件的链接布局 —— .text 长度
 *   不是 8 的倍数的固件会被插入填充(如 acc_deit 14488→14492 字节),交付固件 md5 对不上
 *   部署清单(踩坑总账 §9.28)。交付固件用 link.ld、ISA28 用本文件;build_qwen.sh 按固件名自动选。
 */
/*-----------------------------------------------------------------
 * link.ld —— 裸机链接脚本。程序放在 DRAM 起始 0x80000000(= 核 reset_vector),
 * 栈放 DRAM 高处。DRAM 共 32MB(0x80000000~0x82000000)。
 *-----------------------------------------------------------------*/
OUTPUT_ARCH("riscv")
ENTRY(_start)

MEMORY
{
    DRAM (rwx) : ORIGIN = 0x80000000, LENGTH = 32M
}

_stack_top = ORIGIN(DRAM) + LENGTH(DRAM) - 16;   /* 栈顶放 DRAM 顶部往下 */

SECTIONS
{
    . = ORIGIN(DRAM);

    .text : {
        *(.text.init)          /* crt0 的 _start 必须在最前(reset_vector 落点)*/
        *(.text .text.*)
        . = ALIGN(8);          /* ISA28:取指字=2条指令,.text 须 8B 对齐,尾对不与
                                  .rodata 拼字(尾部零填充由转码器替换为 NOP)*/
        _etext = .;            /* ISA28:代码段末(scrub/修复工具用) */
    } > DRAM

    .rodata : { *(.rodata .rodata.*) *(.srodata*) } > DRAM
    .data   : { *(.data .data.*) *(.sdata*) } > DRAM

    .bss : {
        _bss_start = .;
        *(.bss .bss.*) *(.sbss*) *(COMMON)
        _bss_end = .;
    } > DRAM

    _end = .;
}
