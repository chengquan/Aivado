#!/bin/bash
#-----------------------------------------------------------------
# 一键:编译 Pool 裸机驱动 + 在 tb_soc_pool(aivado_acc_flat 5 算子版,+ACC_TOP_5OP)上跑协同验证。
#   tb 负责:生成 $random INT8 输入写 DRAM、算 INT8 池化 golden、读回硬件输出比对(+POOL 触发)。
#   裸机驱动 acc_pool_driver_hs.c 负责:等输入、配 Pool CSR(窗口4)、跑硬件、写 DONE。
#
# 用法:
#   ./build_run_pool.sh                 编译(若需要)并运行(默认 maxpool, method=1)
#   ./build_run_pool.sh --build-only    只编译
#   POOL_METHOD=0/1/2 ./build_run_pool.sh   选 min/max/avg(同步给 driver 和 tb golden 改宏)
#-----------------------------------------------------------------
set -e
# 工具链改用定位器找 —— 仓库里 riscv64-unknown-elf-/riscv-none-elf-(xPack)
#   两套三元组并存,一台机器通常只装一套,写死一个会「缺裸机工具链」直接退出。
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/../../sdk/baremetal" && pwd)/riscv_env.sh" || exit 1
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
DW_SUF=""; [ -n "$DRAM_DW" ] && DW_SUF="_dw$DRAM_DW"
# 阵列档 TOUT_DW=8/16/32:池化的档位宏 POOL_T*(build.sh 同一套);driver 加 -DTOUT 对齐排布。不给 = RTL 缺省 POOL_Tout 16。
#   (2026-12-09 以前这个台子不认 TOUT_DW,给了也是 16 —— 窄平台那一轮的「池化 Tout 8」其实跑的是 16)
TOUT_SUF=""; TOUT_DRVDEF=""
[ -n "$TOUT_DW" ] && { TOUT_SUF="_v$TOUT_DW"; TOUT_DRVDEF="-DTOUT=$TOUT_DW"; }
BIN="$HERE/build_vl$DW_SUF$TOUT_SUF/tb_soc_pool"
BM="$ROOT/sdk/baremetal"
CC="${RV}gcc"
DRIVER="examples/acc_pool_driver_hs.c"
NAME=acc_pool_driver_hs
METHOD="${POOL_METHOD:-1}"

[ "$1" = "--build-only" ] && BUILD_ONLY=1
: # 工具链由 riscv_env.sh 定位并给出安装指引
# 1) 编译裸机驱动 -> ELF -> hex
OUT="$BM/build"; mkdir -p "$OUT"
ELF="$OUT/$NAME.elf"; HEX="$OUT/$NAME.hex"
echo "== 编译裸机 Pool 驱动(POOL_METHOD=$METHOD) =="
$CC -march=rv32ima_zicsr -mabi=ilp32 -mcmodel=medany -O2 -ffreestanding -nostdlib \
    -DPOOL_METHOD=$METHOD $TOUT_DRVDEF -Wall -T "$BM/link.ld" \
    "$BM/crt0.S" "$BM/$DRIVER" -o "$ELF" -lgcc
"${RV}size" "$ELF" 2>/dev/null || true
python3 "$ROOT/scripts/make_hex.py" "$ELF" "$HEX" 0x80000000 >/dev/null

# 2) 编译 tb(若没编过)
[ -x "$BIN" ] || ( cd "$HERE" && ./build.sh )
[ "$BUILD_ONLY" = "1" ] && { echo "(仅编译:tb=$BIN, hex=$HEX)"; exit 0; }

# 3) 跑:+POOL 触发 tb 协同验证
: > "$OUT/.in.txt"
ARGS="+IMAGE=$HEX +INPUT=$OUT/.in.txt +POOL +MAX_CYCLES=${MAX_CYCLES:-2000000000}"
echo "=================================================================="
echo " Pool 协同验证:tb 生成 INT8 输入+golden+比对,裸机驱动加速器(窗口4)"
echo "=================================================================="
cd "$HERE"; exec stdbuf -o0 "$BIN" $ARGS
