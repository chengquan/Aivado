#!/bin/bash
#-----------------------------------------------------------------
# run.sh —— 裁掉 SPI / GPIO 的整颗 SoC(tb/tb_soc,EXTRA_DEF="+define+DISABLE_SPI +define+DISABLE_GPIO",DRAM 256 位)
#   上跑 periph_cut_test.c:CPU 读写裁掉的两个口不挂死。判据是「PERIPHCUT PASS」。
#
#   bash tb/tb_periph_cut/run.sh               每次重编整颗 SoC(几分钟),二进制在 tb/tb_soc/build_vl_dw256_cut/
#   KEEP_BUILD=1 bash tb/tb_periph_cut/run.sh  复用编好的(改过 RTL 就别用)
#   MAX_CYCLES=... bash tb/tb_periph_cut/run.sh
#
# 负对照(已跑过):组合 tie-off 版的 soc.v 打完「periph_cut: start」就停,跑到 MAX_CYCLES。
# Windows 上在 WSL 里跑(Git Bash 看不见 Verilator)。
#-----------------------------------------------------------------
set -e
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
BM="$ROOT/sdk/baremetal"
. "$BM/riscv_env.sh" || exit 1
OUT="$HERE/build"; mkdir -p "$OUT"

# 1) 固件 -> hex
"${RV}gcc" -march=rv32ima_zicsr -mabi=ilp32 -mcmodel=medany -O2 -ffreestanding -nostdlib -Wall \
    -T "$BM/link.ld" "$BM/crt0.S" "$HERE/periph_cut_test.c" -o "$OUT/periph_cut_test.elf" -lgcc
python3 "$ROOT/scripts/make_hex.py" "$OUT/periph_cut_test.elf" "$OUT/periph_cut_test.hex" 0x80000000 >/dev/null

# 2) 整颗 SoC(裁掉 SPI / GPIO 的那一档,独立的 build 目录)
export DRAM_DW=256 EXTRA_DEF="+define+DISABLE_SPI +define+DISABLE_GPIO"
BIN="$ROOT/tb/tb_soc/build_vl_dw256_cut/tb_soc"
[ -n "${KEEP_BUILD:-}" ] || rm -rf "$ROOT/tb/tb_soc/build_vl_dw256_cut"     # 改过 RTL 别拿旧二进制跑
[ -x "$BIN" ] || ( cd "$ROOT/tb/tb_soc" && ./build.sh > "$OUT/build.log" 2>&1 ) || { tail -20 "$OUT/build.log"; exit 1; }

# 3) 跑
LOG=$("$BIN" +IMAGE="$OUT/periph_cut_test.hex" +MAX_CYCLES="${MAX_CYCLES:-3000000}" 2>&1)
printf '%s\n' "$LOG" | grep -vE '^\[tb_soc\] (心跳|heartbeat)' | tail -15
printf '%s\n' "$LOG" | grep -q "^PERIPHCUT PASS"
