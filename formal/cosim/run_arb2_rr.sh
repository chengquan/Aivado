#!/bin/bash
# run_arb2_rr.sh —— axi_rd_arb2_rr(平台 512 位读口的两家仲裁器)的单元对拍:几种请求模式各跑一次。
#   用法(WSL,仓库根目录):bash formal/cosim/run_arb2_rr.sh      MUT=<变异后的 .v> 换被测文件(变异检查用)
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
OUT=${OUT:-/tmp/lean_cosim_arb2}; mkdir -p "$OUT"
. "$ROOT/src/operator/tb_common/verilator_env.sh" || exit 1
SRC=${MUT:-$ROOT/src/operator/common/axi/axi_rd_arb2_rr.v}
$VERILATOR $VL_COMMON -Wno-lint -Wno-style -Wno-WIDTH --top-module tb_arb2_rr -o arb2 --Mdir "$OUT/vl" \
  "$ROOT/formal/cosim/tb_arb2_rr.v" "$SRC" >"$OUT/compile.log" 2>&1 || { grep -v -i warning "$OUT/compile.log" | head -20; exit 1; }
ALL=1
for mode in "+seed=1" "+seed=2 +rstall=80" "+seed=3 +busy0" "+seed=4 +busy1" "+seed=5 +busy0 +busy1" "+seed=6 +busy0 +busy1 +rstall=0" "+seed=7 +busy0 +busy1 +rstall=100"; do
  R=$("$OUT/vl/arb2" $mode | grep "ARB2")
  echo "[$mode] $(echo "$R" | grep 'bursts')"
  echo "$R" | grep -E "ARB2 (D|W|S|N)" | head -3
  echo "$R" | grep -q "ARB2: PASS" || ALL=0
done
[ $ALL = 1 ] && echo "LEAN-COSIM arb2_rr: PASS" || echo "LEAN-COSIM arb2_rr: FAIL"
