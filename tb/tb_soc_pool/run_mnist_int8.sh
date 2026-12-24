#!/bin/bash
#-----------------------------------------------------------------
# 在 tb_soc_pool(含 aivado_acc_flat 的 5 算子版(+ACC_TOP_5OP),POOL@window4)上跑 MNIST 全硬件 driver。
#   网络:convint8 Conv1 → POOL → convint8 Conv2 → POOL → convint8 FC(1×1) → argmax(CPU)。
#   除 argmax 外全部计算在加速器。driver 自带权重/图、自算 argmax,不需 +POOL cosim。
#
# 用法:
#   ./run_mnist_int8.sh                  跑全部 20 图(默认)
#   N=4 ./run_mnist_int8.sh              只跑 4 图(快)
#   DBG=1 ./run_mnist_int8.sh            带阶段标记([c1.s/d][p1...][fc...])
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

DEFS=""
[ -n "$N" ]   && DEFS="$DEFS -DMNIST_NTEST=$N"
[ -n "$DBG" ] && DEFS="$DEFS -DMN_DBG"

OUT="$BM/build"; mkdir -p "$OUT"
ELF="$OUT/mnist_int8.elf"; HEX="$OUT/mnist_int8.hex"
echo "== 编译 MNIST 全硬件 driver $DEFS =="
$CC -march=rv32ima_zicsr -mabi=ilp32 -mcmodel=medany -O2 -ffreestanding -nostdlib \
    $DEFS -Wall -T "$BM/link.ld" \
    "$BM/crt0.S" "$BM/examples/acc_mnist_int8.c" -o "$ELF" -lgcc
python3 "$ROOT/scripts/make_hex.py" "$ELF" "$HEX" 0x80000000 >/dev/null

[ -x "$BIN" ] || { echo "先建 tb_soc_pool:cd $HERE && ./build.sh"; exit 1; }
: > "$OUT/.in.txt"
echo "=================================================================="
echo " MNIST 全硬件(convint8 + POOL + convint8-FC):每图几分钟,UART 打 pred"
echo "=================================================================="
cd "$HERE"; exec stdbuf -o0 "$BIN" +IMAGE=$HEX +INPUT=$OUT/.in.txt +MAX_CYCLES=${MAX_CYCLES:-4000000000}
