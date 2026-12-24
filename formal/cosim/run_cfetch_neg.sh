#!/bin/bash
# run_cfetch_neg.sh —— 卷积激活取数监视器的反向对照(formal/README.md §5.27):cfetch_mutate.py 的每个变异各编一份 RTL,跑浮点卷积集合 0(padding、stride、
#   多个通道组),要求每个变异都让 LEAN-MON cfetch 报 FAIL。全部抓到 → LEAN-COSIM cfetch-neg: PASS,退出 0。
#   用法:bash formal/cosim/run_cfetch_neg.sh [变异名 …](默认全部)。
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
BASE=${OUT:-/tmp/lean_cosim_cfetchneg}
ALL=1
for m in ${*:-RESTART ROWWRAP LASTLEN PADY KXKY}; do
  SR="$BASE/src_$m"
  python3 "$HERE/cfetch_mutate.py" "$ROOT" "$SR" "$m" >/dev/null || { echo "$m: mutate failed"; ALL=0; continue; }
  OUT="$BASE/run_$m" SRCROOT="$SR" bash "$HERE/run_convfp.sh" 0 >/dev/null 2>&1
  if grep -qE "LEAN-MON cfetch .*FAIL|LEAN-MON cfetch F[12] " "$BASE/run_$m/convfp_run.log" 2>/dev/null; then
    echo "$m: caught ($(grep -oE "F1=[0-9]+ F2=[0-9]+" "$BASE/run_$m/convfp_run.log" | head -1))"
  else echo "$m: NOT caught"; ALL=0; fi
done
[ "$ALL" = 1 ] && { echo "LEAN-COSIM cfetch-neg: PASS"; exit 0; } || { echo "LEAN-COSIM cfetch-neg: FAIL"; exit 1; }
