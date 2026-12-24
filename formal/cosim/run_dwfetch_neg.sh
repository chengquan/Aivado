#!/bin/bash
# run_dwfetch_neg.sh —— 深度可分卷积读写命令监视器的反向对照(formal/README.md §5.32):dwfetch_mutate.py 的每个变异各编一份 RTL,依次跑 dw 集合 0、2,
#   抓到就停;要求每个变异都让 LEAN-MON dwfetch 报 FAIL。全部抓到 → LEAN-COSIM dwfetch-neg: PASS,退出 0。
#   BLCAP / WBLCAP(突发不封顶到 2^LOG2_BL 拍,2026-12-10 冻结回归 D1)在 Tout 32 上是等价的(一页正好 128 拍),
#   所以这两个用 T=16 跑集合 6、0(一笔超过 128 拍的读 / 写都在里面)。
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
BASE=${OUT:-/tmp/lean_cosim_dwfetchneg}
ALL=1
for m in ${*:-INGRP PARGRP FROW SRCPY RPAGE WPAGE NPALL OUTGRP BLCAP WBLCAP}; do
  SR="$BASE/src_$m"
  python3 "$HERE/dwfetch_mutate.py" "$ROOT" "$SR" "$m" >/dev/null || { echo "$m: mutate failed"; ALL=0; continue; }
  hit=""
  case $m in BLCAP|WBLCAP) TT=16; SETS="6 0";; *) TT=${T:-32}; SETS=${NEGSETS:-0 2};; esac
  for set in $SETS; do
    R=$(OUT="$BASE/run_$m" SRCROOT="$SR" T=$TT bash "$HERE/run_dw.sh" $set 2>&1)
    if echo "$R" | grep -q "LEAN-MON dwfetch .*FAIL"; then hit="set $set: $(echo "$R" | grep -oE "R1=[0-9]+ R2=[0-9]+ R3=[0-9]+ R4=[0-9]+ W1=[0-9]+ W2=[0-9]+ W3=[0-9]+ W4=[0-9]+ W5=[0-9]+ E=[0-9]+" | head -1)"; break; fi
  done
  if [ -n "$hit" ]; then echo "$m: caught ($hit)"; else echo "$m: NOT caught"; ALL=0; fi
done
[ "$ALL" = 1 ] && { echo "LEAN-COSIM dwfetch-neg: PASS"; exit 0; } || { echo "LEAN-COSIM dwfetch-neg: FAIL"; exit 1; }
