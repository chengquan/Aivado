#!/bin/bash
#-----------------------------------------------------------------
# 跑 reg14 硬件 CHout 拆分 bit-exact 自检(acc_reg14_split_test.c)。
#   单层 conv CHIN16/CHOUT32:reg14=0 单趟(golden) vs reg14=1 硬件拆2趟,CPU 逐字节比对。
#-----------------------------------------------------------------
set -e
# 工具链改用定位器找 —— 仓库里 riscv64-unknown-elf-/riscv-none-elf-(xPack)
#   两套三元组并存,一台机器通常只装一套,写死一个会「缺裸机工具链」直接退出。
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/../../sdk/baremetal" && pwd)/riscv_env.sh" || exit 1
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
BM="$ROOT/sdk/baremetal"
CC="${RV}gcc"
BIN="$HERE/build_vl/tb_soc_pool"

OUT="$BM/build"; mkdir -p "$OUT"
ELF="$OUT/reg14_test.elf"; HEX="$OUT/reg14_test.hex"
echo "== 编译 reg14 自检 driver =="
$CC -march=rv32ima_zicsr -mabi=ilp32 -mcmodel=medany -O2 -ffreestanding -nostdlib \
    -Wall -T "$BM/link.ld" \
    "$BM/crt0.S" "$BM/examples/acc_reg14_split_test.c" -o "$ELF" -lgcc
python3 "$ROOT/scripts/make_hex.py" "$ELF" "$HEX" 0x80000000 >/dev/null

[ -x "$BIN" ] || { echo "先建 tb_soc_pool:cd $HERE && ./build.sh"; exit 1; }
: > "$OUT/.in.txt"
cd "$HERE"; exec stdbuf -o0 "$BIN" +IMAGE=$HEX +INPUT=$OUT/.in.txt +MAX_CYCLES=${MAX_CYCLES:-2000000000}
