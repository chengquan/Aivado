#!/bin/bash
# run_poolrd_neg.sh —— 池化读命令监视器的反向对照(formal/README.md §5.30):poolrd_mutate.py 的每个变异各编一份 RTL,依次跑池化集合 0 ~ 4、7,
#   抓到就停;要求每个变异都让 LEAN-MON poolrd 报 FAIL。全部抓到 → LEAN-COSIM poolrd-neg: PASS,退出 0。
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
BASE=${OUT:-/tmp/lean_cosim_poolrdneg}
ALL=1
for m in ${*:-OVX HKYCLR LEN15 CHSTR}; do
  SR="$BASE/src_$m"
  python3 "$HERE/poolrd_mutate.py" "$ROOT" "$SR" "$m" >/dev/null || { echo "$m: mutate failed"; ALL=0; continue; }
  hit=""
  for set in ${NEGSETS:-0 1 2 3 4 7}; do
    R=$(OUT="$BASE/run_$m" SRCROOT="$SR" bash "$HERE/run_pool.sh" $set 2>&1)
    if echo "$R" | grep -qE "LEAN-MON poolrd P1 |LEAN-MON poolrd .*P1=[1-9]"; then hit="set $set: $(echo "$R" | grep -oE "P1=[0-9]+ P2=[0-9]+" | head -1)"; break; fi
  done
  if [ -n "$hit" ]; then echo "$m: caught ($hit)"; else echo "$m: NOT caught"; ALL=0; fi
done
[ "$ALL" = 1 ] && { echo "LEAN-COSIM poolrd-neg: PASS"; exit 0; } || { echo "LEAN-COSIM poolrd-neg: FAIL"; exit 1; }
