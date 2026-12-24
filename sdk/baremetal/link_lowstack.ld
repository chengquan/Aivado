/*-----------------------------------------------------------------
 * link_lowstack.ld —— 与公用 link.ld 完全相同,只是 DRAM LENGTH 为 16M(link.ld 是 32M),
 *   好让 `_stack_top` 落到 **0x80FFFFF0**(而不是 0x81FFFFF0)。
 *
 * 为什么需要它(踩坑总账 §9.32):
 *   VGG 的权重 blob 装在 **0x81000000**,而它有 21.7MB(t32)/ 28.3MB(t64)——
 *   占到 0x824AF100 / 0x82AF2280,**把公用脚本的 `_stack_top`(0x81FFFFF0)包在里面**。
 *   用公用脚本时裸机栈和 blob 里的**测试图像数据**(blob 段表里的 seg[26]/testx,不是 4KB 填充)
 *   共用同一块 DRAM:脏栈行若被全 dcache invalidate 丢掉,图像不受影响;栈行若被容量替换
 *   先写回,就会改掉一张测试图 —— 随机的字节不符,只在 blob 够大的配置上出现。
 *
 * 为什么不改公用 link.ld:那会**重链接每一个裸机固件**,部署清单的 `firmware_md5`
 *   全体漂移(§9.28)。和 `link_isa28.ld` 一样单独一份,只有需要的固件换布局。
 *
 * 16M 够用:VGG 固件镜像才 ~7.4KB(@0x80000000),激活乒乓 HBUF0/HBUF1 在
 *   0x80100000 / 0x80300000、各实际只用 ~64KB(最大层输出 64ch×32×32)。栈顶
 *   0x80FFFFF0 距 HBUF1 尾部约 12.8MB,距 blob 起点 0x81000000 差 16B —— 栈**向下**生长,
 *   所以是在远离 blob。固件里另一组 0x83000000 的乒乓在 blob 尾之后,与本脚本无关。
 *
 * 谁在用:build_qwen.sh 按固件名里有没有 `vgg16` 自动选本脚本(见该脚本的 case)。
 *-----------------------------------------------------------------*/
OUTPUT_ARCH("riscv")
ENTRY(_start)

MEMORY
{
    DRAM (rwx) : ORIGIN = 0x80000000, LENGTH = 16M   /* 与 link.ld 的唯一差别 */
}

_stack_top = ORIGIN(DRAM) + LENGTH(DRAM) - 16;   /* = 0x80FFFFF0,在 blob 起点之下 */

SECTIONS
{
    . = ORIGIN(DRAM);

    .text : {
        *(.text.init)          /* crt0 的 _start 必须在最前(reset_vector 落点)*/
        *(.text .text.*)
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
