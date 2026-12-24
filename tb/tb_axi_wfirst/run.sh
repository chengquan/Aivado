#!/bin/bash
#-----------------------------------------------------------------
# run.sh —— 编 tb_axi_wfirst(Verilator),按几个种子跑;判据是末行「AXI_WFIRST ALL PASS」。
#
#   bash tb/tb_axi_wfirst/run.sh                          工作树的 RTL,种子 1..8(从机可以先收 W)+ 1 次 +NOWFIRST
#   SEEDS="1 2 3" bash tb/tb_axi_wfirst/run.sh            换种子
#   RTL=/path/to/src bash tb/tb_axi_wfirst/run.sh         换一份 RTL(要有 dcache/dcache_axi*.v 和 soc/axi4_arb.v),做负对照
#   bash tb/tb_axi_wfirst/run.sh +NA=20000                其余参数透传给仿真
#
# 负对照(已跑过,见 docs/rtl-cleanup/2026-12-07-cache-fix.md):用修复前的 dcache_axi_axi.v、修复前的
#   axi4_arb.v、或两者都用修复前的,三种都是 8 个种子全不过(写错地址 / 读回不对 / 挂死),+NOWFIRST 那一次都过。
# Windows 上在 WSL 里跑(Git Bash 看不见 Verilator)。
#-----------------------------------------------------------------
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
SRC="${RTL:-$ROOT/src}"
. "$ROOT/src/operator/tb_common/verilator_env.sh" || exit 1
OUT="$HERE/build"; mkdir -p "$OUT"

$VERILATOR $VL_COMMON -Wno-lint -Wno-style --top-module tb_axi_wfirst -o tb --Mdir "$HERE/build_vl" \
    "$HERE/tb_axi_wfirst.v" "$SRC/dcache/dcache_axi.v" "$SRC/dcache/dcache_axi_axi.v" "$SRC/soc/axi4_arb.v" \
    > "$OUT/vl.log" 2>&1 || { grep -E '^%Error' "$OUT/vl.log" | head -20; exit 1; }

pass=0; fail=0
run_one() {   # $1 = 说明,其余透传
    local tag="$1"; shift
    local line
    line=$("$HERE/build_vl/tb" "$@" 2>&1 | grep -v '^- ' | grep -E '^\[tb\]|^AXI_WFIRST' | tr '\n' ' ')
    printf '%-16s %s\n' "$tag" "$line"
    case "$line" in *"AXI_WFIRST PASS"*) pass=$((pass+1));; *) fail=$((fail+1));; esac
}
for s in ${SEEDS:-1 2 3 4 5 6 7 8}; do run_one "seed=$s" +SEED=$s "$@"; done
run_one "seed=1 NOWFIRST" +SEED=1 +NOWFIRST "$@"

if [ "$fail" -eq 0 ]; then echo "AXI_WFIRST ALL PASS ($pass 次)"; else echo "AXI_WFIRST FAIL ($fail / $((pass+fail)) 次不过)"; exit 1; fi
