#!/bin/bash
#-----------------------------------------------------------------
# run.sh —— 编 cacheops_test.c、编 tb_cacheops(Verilator),跑两遍:从机等 AW 之后才收 W / 从机可以先收 W(+WFIRST)。
#   每遍的判据是「CACHEOPS PASS」,两遍都过时末行「CACHEOPS ALL PASS」。
#
#   bash tb/tb_cacheops/run.sh                     用工作树的 RTL
#   RTL=/path/to/src bash tb/tb_cacheops/run.sh    换一份 RTL(比如旧版本导出的 src/,做负对照)
#   bash tb/tb_cacheops/run.sh +TRACE              加参数透传给仿真(+TRACE / +SEED= / +LAT= / +MLAT=),两遍都带
#
# 负对照(已跑过):修复前的 RTL(git archive 8acb1b41 src/core src/icache src/dcache src/top)
#   T1 / T2 / T3 不过、T4 / T5 过;只修 biriscv_mmu.v 时只有 T2 不过。
# 负对照(已跑过):修复前的 dcache_axi_axi.v 第一遍照样过,+WFIRST 那一遍在第一次「W 先于 AW 被收下」
#   时就挂死(连「cacheops: start」都打不出来)。交付 SoC 里没有先收 W 的从机,见 docs/rtl-cleanup/2026-12-07-cache-fix.md。
# Windows 上在 WSL 里跑(Git Bash 看不见 Verilator)。
#-----------------------------------------------------------------
set -e
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
SRC="${RTL:-$ROOT/src}"
BM="$ROOT/sdk/baremetal"
. "$ROOT/src/operator/tb_common/verilator_env.sh" || exit 1
. "$BM/riscv_env.sh" || exit 1
OUT="$HERE/build"; mkdir -p "$OUT"

# 1) 固件 -> hex(按字,地址相对 0x80000000)
"${RV}gcc" -march=rv32ima_zicsr -mabi=ilp32 -mcmodel=medany -O2 -ffreestanding -nostdlib -fno-strict-aliasing \
    -Wall -Wno-int-to-pointer-cast -I"$BM/examples" -T "$BM/link_lowstack.ld" \
    "$BM/crt0.S" "$HERE/cacheops_test.c" -o "$OUT/cacheops_test.elf" -lgcc
"${RV}objcopy" -O binary "$OUT/cacheops_test.elf" "$OUT/cacheops_test.bin"
python3 - "$OUT/cacheops_test.bin" "$OUT/cacheops_test.hex" <<'PY'
import struct, sys
b = open(sys.argv[1], "rb").read(); b += b"\0" * (-len(b) % 4)
open(sys.argv[2], "w").write("".join("%08x\n" % w for w in struct.unpack("<%dI" % (len(b) // 4), b)))
PY

# 2) 台
$VERILATOR $VL_COMMON -Wno-lint -Wno-style -Wno-MULTIDRIVEN --top-module tb_cacheops -o tb --Mdir "$HERE/build_vl" \
    +incdir+"$SRC/core" "$HERE/tb_cacheops.v" "$SRC/top/riscv_top.v" "$SRC"/core/*.v "$SRC"/icache/*.v "$SRC"/dcache/*.v \
    > "$OUT/vl.log" 2>&1 || { grep -E '^%Error' "$OUT/vl.log" | head -20; exit 1; }

# 3) 跑两遍(从机等 AW 之后才收 W / 从机可以先收 W);退出码 = 两遍的判据行都在
ok=0
for mode in "" +WFIRST; do
    echo "---- ${mode:-从机等 AW 之后才收 W} ----"
    LOG=$("$HERE/build_vl/tb" +IMAGE="$OUT/cacheops_test.hex" $mode "$@" 2>&1 | grep -v '^- ')
    printf '%s\n' "$LOG"
    #   不用 -x:固件的 uart_puts 把 \n 发成 \r\n,这一行末尾带 \r
    if printf '%s\n' "$LOG" | grep -q "^CACHEOPS PASS"; then ok=$((ok+1)); fi
done
[ "$ok" -eq 2 ] && echo "CACHEOPS ALL PASS"
