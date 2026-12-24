#!/bin/bash
#-----------------------------------------------------------------
# build_dse_bench.sh —— 编 acc_mnist_int8.c 的 DSE bench 版(-DDSE_BENCH),
#   链接 0x80000000,产出 build/dse_bench.bin,并拷到 stage2 目录烤上板。
#   bench 主体依次跑 conv/fc/pool/mvm/softmax/ln/chpool/elementwise/filter 各多规模,读硬件性能计数(reg34-37/25/23),
#   打印 [bench] <name> <op>_cyc=<拍数> 供 dse.py 校准。
#
#   用法:  ./sdk/baremetal/build_dse_bench.sh
#   产物:  sdk/baremetal/build/dse_bench.bin
#          (若存在)拷到 /mnt/c/qsoc_fpga/stage2/dse_bench.bin
#-----------------------------------------------------------------
set -e
HERE=$(cd "$(dirname "$0")" && pwd)
. "$HERE/riscv_env.sh" || exit 1          # 两套三元组(riscv64-unknown-elf / xPack riscv-none-elf)都认
CC="${RV}gcc"
SRC="$HERE/examples/acc_mnist_int8.c"
OUT="$HERE/build"; mkdir -p "$OUT"
ELF="$OUT/dse_bench.elf"; BIN="$OUT/dse_bench.bin"

echo "== 编 DSE bench (-DDSE_BENCH,链接 0x80000000) =="
$CC -march=rv32ima_zicsr -mabi=ilp32 -mcmodel=medany -O2 -ffreestanding -nostdlib -Wall \
    -DDSE_BENCH \
    -T "$HERE/link.ld" "$HERE/crt0.S" "$SRC" -o "$ELF" -lgcc
"${RV}objcopy" -O binary "$ELF" "$BIN"
"${RV}size" "$ELF" 2>/dev/null || true
echo "✅ -> $BIN ($(stat -c%s "$BIN") 字节)"

DST="${DST:-/mnt/c/qsoc_fpga/stage2}"   # Genesys2 的 Vivado 工作区;不存在就跳过拷贝
if [ -d "$DST" ]; then
    cp "$BIN" "$DST/dse_bench.bin"
    echo "✅ 已拷到 $DST/dse_bench.bin"
fi
