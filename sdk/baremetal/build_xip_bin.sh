#!/bin/bash
#-----------------------------------------------------------------
# build_xip_bin.sh —— 把一个 XIP 裸机示例编成 .bin(链接 0xA0000000),固定输出到
#   sdk/baremetal/build/<名>.bin。给 GUI「更新flash+清cache+跑(XIP)」按钮在「文件…」框选。
#
#   用法:  ./sdk/baremetal/build_xip_bin.sh [示例名,默认 xip_helloworld]
#           示例名 = sdk/baremetal/examples/<名>.c(去掉 .c)
#   输出:  sdk/baremetal/build/<名>.bin   <- GUI 浏览到这个目录选它
#-----------------------------------------------------------------
set -e
HERE=$(cd "$(dirname "$0")" && pwd)        # sdk/baremetal
SEL="${1:-xip_helloworld}"
. "$HERE/riscv_env.sh" || exit 1          # 两套三元组(riscv64-unknown-elf / xPack riscv-none-elf)都认
CC="${RV}gcc"
SRC="$HERE/examples/$SEL.c"
OUTDIR="$HERE/build"
ELF="$OUTDIR/$SEL.elf"
BIN="$OUTDIR/$SEL.bin"

[ -f "$SRC" ] || { echo "✗ 找不到 $SRC"; echo "可选的 XIP 示例:"; ls "$HERE/examples/"xip*.c 2>/dev/null | sed 's#.*/##;s/\.c$//;s/^/   /'; exit 1; }

mkdir -p "$OUTDIR"
echo "== 编译 $SEL.c(XIP,链接 0xA0000000)=="
$CC -march=rv32ima_zicsr -mabi=ilp32 -mcmodel=medany -O2 -ffreestanding -nostdlib -Wall \
    -T "$HERE/link_xip.ld" "$HERE/crt0_xip.S" "$SRC" -o "$ELF" -lgcc
"${RV}objcopy" -O binary "$ELF" "$BIN"

echo "✅ 生成 -> $BIN  ($(stat -c%s "$BIN") 字节)"
echo "   GUI 用法:连 OpenOCD → 点开「▶ QSPI flash 高级」→ 第 3 行「文件…」选上面这个 .bin、「@」填 0x0"
echo "            → 点「更新flash+清cache+跑(XIP)」。"
