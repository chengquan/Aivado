#!/bin/bash
# run_wfetch_neg.sh —— 卷积权重取数监视器的反向对照(formal/README.md §5.28):wfetch_mutate.py 的每个变异各编一份 RTL,依次跑浮点卷积集合 0 ~ 5(padding、stride、
#   多个通道组),要求每个变异都让 LEAN-MON wfetch 报 FAIL。全部抓到 → LEAN-COSIM wfetch-neg: PASS,退出 0。
#   用法:bash formal/cosim/run_wfetch_neg.sh [变异名 …](默认全部)。
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
BASE=${OUT:-/tmp/lean_cosim_wfetchneg}
ALL=1
# LASTFULL(最后一组也按 T 读)不在默认列表里:所有台和固件都把 chout_max_chan_in 写成补齐到 T 的值,
#   最后一组的「不满 T」那条路从来走不到,这个变异和原样等价(formal/README.md §5.28)。
for m in ${*:-NOREWIND NOBIAS TAPS}; do
  SR="$BASE/src_$m"
  python3 "$HERE/wfetch_mutate.py" "$ROOT" "$SR" "$m" >/dev/null || { echo "$m: mutate failed"; ALL=0; continue; }
  hit=""
  for set in ${NEGSETS:-0 1 2 3 4 5}; do        # 有的变异只在最后一组不满 T 个通道的集合里才有区别:逐个集合试,抓到就停
    OUT="$BASE/run_$m" SRCROOT="$SR" bash "$HERE/run_convfp.sh" $set >/dev/null 2>&1
    if grep -qE "LEAN-MON wfetch .*FAIL|LEAN-MON wfetch W[1234] " "$BASE/run_$m/convfp_run.log" 2>/dev/null; then
      hit="set $set: $(grep -oE "W1=[0-9]+ W2=[0-9]+ W3=[0-9]+ W4=[0-9]+" "$BASE/run_$m/convfp_run.log" | head -1)"; break
    fi
  done
  if [ -n "$hit" ]; then echo "$m: caught ($hit)"; else echo "$m: NOT caught"; ALL=0; fi
done
[ "$ALL" = 1 ] && { echo "LEAN-COSIM wfetch-neg: PASS"; exit 0; } || { echo "LEAN-COSIM wfetch-neg: FAIL"; exit 1; }
