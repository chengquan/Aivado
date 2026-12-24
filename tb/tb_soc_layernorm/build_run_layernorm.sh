#!/bin/bash
#-----------------------------------------------------------------
# 一键:编译 Softmax 裸机驱动 + 在 tb_soc_layernorm 上跑协同验证。
#
#   tb 负责:生成 $random 输入写进 DRAM、算 $exp golden、读回硬件输出比对。
#   裸机驱动负责:等 tb 填好输入、配 17 个 Softmax 寄存器(250/4)、跑硬件、
#                 写 SMAX_DONE 通知 tb。
#
# 用法:
#   ./build_run_softmax.sh                 编译(若需要)并运行
#   ./build_run_softmax.sh --build-only    只编译,不跑
#   MAX_CYCLES=... ./build_run_softmax.sh  限制最大周期(默认很大,等 250/4 跑完)
#-----------------------------------------------------------------
set -e
# 工具链改用定位器找 —— 仓库里 riscv64-unknown-elf-/riscv-none-elf-(xPack)
#   两套三元组并存,一台机器通常只装一套,写死一个会「缺裸机工具链」直接退出。
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/../../sdk/baremetal" && pwd)/riscv_env.sh" || exit 1
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
# DRAM 位宽档:DRAM_DW=64/128/256 时用对应 Mdir(build_vl_dw128/…),默认 32=build_vl。
# 默认 = 交付配置(Tout16 + 256 位 DDR);与 build.sh 同值,产物目录名才对得上。
: "${TOUT_DW:=16}"; : "${DRAM_DW:=256}"; export TOUT_DW DRAM_DW
DW_SUF=""; [ -n "$DRAM_DW" ] && DW_SUF="_dw$DRAM_DW"
# 阵列档:TOUT_DW=16/32 → tb 用 build_vl_v16/v32(由 build.sh 编),driver 加 -DTOUT 对齐排布。
TOUT_SUF=""; TOUT_DRVDEF=""
[ -n "$TOUT_DW" ] && { TOUT_SUF="_v$TOUT_DW"; TOUT_DRVDEF="-DTOUT=$TOUT_DW"; }
# 与 build.sh 一致:EXTRA_DEFS 参与 Mdir 命名,避免跑到别档的陈旧产物
EXTRA_SUF=""
[ -n "$EXTRA_DEFS" ] && EXTRA_SUF="_$(echo "$EXTRA_DEFS" | tr -cd '[:alnum:]' | tr 'A-Z' 'a-z')"
BIN="$HERE/build_vl$DW_SUF$TOUT_SUF$EXTRA_SUF/tb_soc_layernorm"
BM="$ROOT/sdk/baremetal"
CC="${RV}gcc"
DRIVER="examples/acc_layernorm_driver_hs.c"   # handshake version (tb computes golden)
NAME=acc_layernorm_driver_hs



command -v $CC >/dev/null || { echo "缺裸机工具链: sudo apt install -y gcc-riscv64-unknown-elf"; exit 1; }

# 1) 编译裸机驱动 -> ELF -> hex
OUT="$BM/build"; mkdir -p "$OUT"
ELF="$OUT/$NAME.elf"; HEX="$OUT/$NAME.hex"
echo "== 编译裸机驱动 $DRIVER =="
$CC -march=rv32ima_zicsr -mabi=ilp32 -mcmodel=medany -O2 -ffreestanding -nostdlib \
    $TOUT_DRVDEF -Wall -T "$BM/link.ld" \
    "$BM/crt0.S" "$BM/$DRIVER" -o "$ELF" -lgcc
"${RV}size" "$ELF" 2>/dev/null || true
python3 "$ROOT/scripts/make_hex.py" "$ELF" "$HEX" 0x80000000 >/dev/null

# 2) 编译 tb(若没编过)
[ -x "$BIN" ] || ( cd "$HERE" && ./build.sh )

[ "$1" = "--build-only" ] && { echo "(仅编译:tb=$BIN, hex=$HEX)"; exit 0; }

# 3) 跑:+LAYERNORM 触发 tb 的协同验证;裸机驱动当 IMAGE 启动
: > "$OUT/.in.txt"
ARGS="+IMAGE=$HEX +INPUT=$OUT/.in.txt +LAYERNORM +MAX_CYCLES=${MAX_CYCLES:-2000000000}"
echo "=================================================================="
echo " Softmax 协同验证:tb 生成输入+golden+比对,裸机驱动加速器"
echo " 注意:250/4 全规模,Verilator 下需要较长时间(可调 MAX_CYCLES)"
echo "=================================================================="
cd "$HERE"; exec stdbuf -o0 "$BIN" $ARGS
