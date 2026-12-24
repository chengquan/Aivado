#!/bin/bash
# run_mxrd_neg.sh —— MX 读 DMA 监视器(lean_mxrd_monitor.v)的反向对照(formal/README.md §5.25):mxrd_mutate.py 的每个变异各编一份 RTL,
#   以 ROWS = 3 跑 run_mx.sh quick(含 11 个 token 的 multitok / fmaptok / pagetok),要求每个变异都让 LEAN-MON mxrd 报 FAIL。
#   全部抓到 → LEAN-COSIM mxrd-neg: PASS,退出 0。用法:bash formal/cosim/run_mxrd_neg.sh [变异名 …](默认全部)。
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
BASE=${OUT:-/tmp/lean_cosim_mxrdneg}
ALL=1
for m in ${*:-PAGE TSTRIDE GROUP GSTRIDE}; do
  SR="$BASE/src_$m"
  python3 "$HERE/mxrd_mutate.py" "$ROOT" "$SR" "$m" >/dev/null || { echo "$m: mutate failed"; ALL=0; continue; }
  OUT="$BASE/run_$m" SRCROOT="$SR" EXTRA_DEFS="-DMX_ROWS=3" bash "$HERE/run_mx.sh" >/dev/null 2>&1
  n=$(cat "$BASE/run_$m"/*/sim.log 2>/dev/null | grep -c "LEAN-MON mxrd .*: FAIL")
  if [ "$n" -gt 0 ]; then echo "$m: caught by LEAN-MON mxrd in $n run(s)"; else echo "$m: NOT caught"; ALL=0; fi
done
[ "$ALL" = 1 ] && { echo "LEAN-COSIM mxrd-neg: PASS"; exit 0; } || { echo "LEAN-COSIM mxrd-neg: FAIL"; exit 1; }
