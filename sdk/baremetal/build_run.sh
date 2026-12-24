#!/bin/bash
#-----------------------------------------------------------------
# 编译一个裸机程序并在 tb_soc 上跑(无 OS,直接在 biriscv 核上)。
#   ./build_run.sh examples/hello_uart.c     编译并运行
#   ./build_run.sh examples/gpio.c
#   ./build_run.sh examples/spi.c
# 仅编译不跑:  ./build_run.sh examples/xxx.c --build-only
# 录波形:      TRACE=1 ./build_run.sh examples/gpio.c   (看 gpio/spi 引脚)
#-----------------------------------------------------------------
set -e
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
SRC="${1:?用法: ./build_run.sh examples/xxx.c}"
. "$HERE/riscv_env.sh" || exit 1          # 两套三元组(riscv64-unknown-elf / xPack riscv-none-elf)都认
CC="${RV}gcc"
TBSOC="$ROOT/tb/tb_soc"

OUT="$HERE/build"; mkdir -p "$OUT"
NAME=$(basename "$SRC" .c)
ELF="$OUT/$NAME.elf"

echo "== 编译裸机 $SRC -> $ELF =="
$CC -march=rv32ima_zicsr -mabi=ilp32 -mcmodel=medany -O2 -ffreestanding -nostdlib \
    -Wall -T "$HERE/link.ld" \
    "$HERE/crt0.S" "$HERE/$SRC" -o "$ELF" -lgcc
"${RV}size" "$ELF" 2>/dev/null || true

[ "$2" = "--build-only" ] && { echo "(仅编译,产物 $ELF)"; exit 0; }

echo "== 转 hex + 在 tb_soc 上跑(reset 从 0x80000000)=="
HEX="$OUT/$NAME.hex"
# python3 在 Windows 的 Git Bash 里常常是应用商店的占位符(一运行就报 "Python was not found");先试 python3,不行用 python。
PY=python3; "$PY" -c "import sys" >/dev/null 2>&1 || PY=python
"$PY" "$ROOT/scripts/make_hex.py" "$ELF" "$HEX" 0x80000000 >/dev/null
[ -x "$TBSOC/build_vl/tb_soc" ] || ( cd "$TBSOC" && ./build.sh )
: > "$OUT/.in.txt"
ARGS="+IMAGE=$HEX +INPUT=$OUT/.in.txt +MAX_CYCLES=${MAX_CYCLES:-3000000}"
[ -n "$TRACE" ] && { [ -x "$TBSOC/build_vl_trace_d1/tb_soc" ] || ( cd "$TBSOC" && ./build.sh verilator-trace ); \
    ARGS="$ARGS +TRACE +VCD=$TBSOC/tb_soc.fst"; BIN="$TBSOC/build_vl_trace_d1/tb_soc"; } || BIN="$TBSOC/build_vl/tb_soc"
echo "(输入:另开终端 echo cmd >> $OUT/.in.txt  喂给裸机 UART)"
echo "------------------------------------------------------------"
cd "$TBSOC"; exec stdbuf -o0 "$BIN" $ARGS