#!/bin/bash
# run_wsplit.sh —— 写突发 4KB 拆分器 axi_wr_4kb_split 单独的测试台(tb_wsplit_lean.v)。
#       bash formal/cosim/run_wsplit.sh
#   环境变量:SEEDS(默认 "1 2 3")、STALLS(默认 "0 50 110")、MAXLENS(默认 "256 128 16")、SRCROOT、TAG
#   每组一行;最后一行 LEAN-COSIM wsplit matrix: PASS / FAIL。
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
OUT=${OUT:-/tmp/lean_cosim}
mkdir -p "$OUT"
SRC="${SRCROOT:-$ROOT/src}"
. "$ROOT/src/operator/tb_common/verilator_env.sh" || exit 1
BIN="$OUT/vl_wsplit${TAG:-}"
$VERILATOR $VL_COMMON -Wno-lint -Wno-style -Wno-WIDTH --top-module tb_wsplit_lean -o wsplit --Mdir "$BIN" \
  "$HERE/tb_wsplit_lean.v" "$SRC/soc/axi_wr_4kb_split.v" > "$OUT/wsplit_compile.log" 2>&1 \
  || { echo "=== compile errors ==="; grep -v -i warning "$OUT/wsplit_compile.log" | head -30; exit 1; }
n=0; nbad=0
for ml in ${MAXLENS:-256 128 16}; do for st in ${STALLS:-0 50 110}; do for sd in ${SEEDS:-1 2 3}; do
  n=$((n+1))
  r=$("$BIN/wsplit" +seed=$sd +stall=$st +maxlen=$ml 2>&1)
  v=FAIL; echo "$r" | grep -q "LEAN-COSIM wsplit: PASS" && v=PASS
  [ $v = PASS ] || nbad=$((nbad+1))
  echo "$(echo "$r" | grep '^lean_wsplit:' | sed 's/lean_wsplit: //' | cut -c1-230) -> $v"
done; done; done
[ $nbad = 0 ] && echo "LEAN-COSIM wsplit matrix: PASS ($n runs)" || echo "LEAN-COSIM wsplit matrix: FAIL ($nbad / $n runs)"
[ $n -gt 0 ] && [ $nbad = 0 ]   # 一组都没跑也算失败
