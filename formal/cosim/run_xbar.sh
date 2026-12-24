#!/bin/bash
# run_xbar.sh —— 顶层汇流模块 axi_xbar_Nto1 单独的测试台(tb_xbar_lean.v,三个口同时抢)+ 监视器(lean_xbar_monitor.v,X2 / X3 已进判据)。
#       bash formal/cosim/run_xbar.sh
#   环境变量:SEEDS(默认 "1 2 3")、STALLS(从机 READY 压的强度,默认 "0 60 110")、SRCROOT=<另一份 src>(反向对照用的变异 RTL)、EXPECT=FAIL、TAG
#   每组一行;最后一行 LEAN-COSIM xbar matrix: PASS / FAIL。
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
OUT=${OUT:-/tmp/lean_cosim}
mkdir -p "$OUT"
SRC="${SRCROOT:-$ROOT/src}"
. "$ROOT/src/operator/tb_common/verilator_env.sh" || exit 1
BIN="$OUT/vl_xbar${TAG:-}"
$VERILATOR $VL_COMMON -Wno-lint -Wno-style -Wno-WIDTH +incdir+$SRC/operator/common +incdir+$SRC/operator \
  --top-module tb_xbar_lean -o xbar --Mdir "$BIN" "$HERE/tb_xbar_lean.v" "$HERE/lean_xbar_monitor.v" "$SRC/operator/common/axi/axi_xbar_Nto1.v" \
  > "$OUT/xbar_compile.log" 2>&1 || { echo "=== compile errors ==="; grep -v -i warning "$OUT/xbar_compile.log" | head -30; exit 1; }
n=0; nbad=0
for st in ${STALLS:-0 60 110}; do for sd in ${SEEDS:-1 2 3}; do
  n=$((n+1))
  r=$("$BIN/xbar" +seed=$sd +rstall=$st +mstall=30 2>&1)
  v=FAIL; echo "$r" | grep -q "LEAN-COSIM xbar: PASS" && echo "$r" | grep -q "LEAN-MON xbar.*: PASS" && v=PASS
  [ $v = PASS ] || nbad=$((nbad+1))
  echo "stall=$st seed=$sd: $(echo "$r" | grep '^lean_xbar:' | sed 's/lean_xbar: //' | cut -c1-120) | $(echo "$r" | grep -oE 'X2=[0-9]+, AR X3=[0-9]+') -> $v"
done; done
if [ "${EXPECT:-PASS}" = FAIL ]; then
  [ $nbad -gt 0 ] && { echo "LEAN-COSIM xbar matrix: PASS (反向对照:$nbad / $n 组 FAIL,应当如此)"; exit 0; }
  echo "LEAN-COSIM xbar matrix: FAIL (反向对照:没有一组 FAIL)"; exit 1
fi
[ $nbad = 0 ] && echo "LEAN-COSIM xbar matrix: PASS ($n runs)" || echo "LEAN-COSIM xbar matrix: FAIL ($nbad / $n runs)"
[ $n -gt 0 ] && [ $nbad = 0 ]   # 一组都没跑也算失败
