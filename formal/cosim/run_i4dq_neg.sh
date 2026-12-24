#!/bin/bash
# run_i4dq_neg.sh —— INT4 解压器握手监视器的反向对照(formal/README.md §5.26):i4dq_mutate.py 的每个变异各编一份 RTL,跑 run_i4dq.sh(种子 1 2 3),
#   要求每个变异都让 LEAN-MON i4dq 或 TB-I4DQ 报 FAIL。全部抓到 → LEAN-COSIM i4dq-neg: PASS,退出 0。
#   用法:bash formal/cosim/run_i4dq_neg.sh [变异名 …](默认全部)。
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
BASE=${OUT:-/tmp/lean_cosim_i4dqneg}
ALL=1
for m in ${*:-SKIPSW DIRSW NGRP ONEPAIR SOVER}; do
  SR="$BASE/src_$m"
  python3 "$HERE/i4dq_mutate.py" "$ROOT" "$SR" "$m" >/dev/null || { echo "$m: mutate failed"; ALL=0; continue; }
  R=$(OUT="$BASE/run_$m" SRCROOT="$SR" bash "$HERE/run_i4dq.sh" 1 2 3 2>&1)
  if echo "$R" | grep -qE "LEAN-MON i4dq Q|TB-I4DQ: FAIL|LEAN-COSIM i4dq: FAIL"; then
    echo "$m: caught ($(echo "$R" | grep -oE "Q1=[0-9]+ Q2=[0-9]+ Q3=[0-9]+" | head -1))"
  else echo "$m: NOT caught"; ALL=0; fi
done
[ "$ALL" = 1 ] && { echo "LEAN-COSIM i4dq-neg: PASS"; exit 0; } || { echo "LEAN-COSIM i4dq-neg: FAIL"; exit 1; }
