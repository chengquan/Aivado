#!/bin/bash
# run_elem_vla_neg.sh —— 逐元素部件 ELEM_VLA 对拍的反向对照(formal/README.md §5.23):每个变异一份临时的 src(elem_mutate.py),
#   带 -DELEM_VLA 跑集合 9(不停顿和停顿 100 各一组),应当 FAIL。
#       bash formal/cosim/run_elem_vla_neg.sh [变异名 …]      不给名字就跑全部 4 个
#   环境变量:T=<放临时 src 的目录,默认 /tmp/elem_neg>、OUT(默认 /tmp/lean_cosim_neg/elem)
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
T=${T:-/tmp/elem_neg}
export OUT=${OUT:-/tmp/lean_cosim_neg/elem}
mkdir -p "$T" "$OUT"
rc=0
for name in ${@:-M5A M7VLD M4ONE M6RELU}; do
  python3 "$HERE/elem_mutate.py" "$ROOT" "$T/$name" "$name" > "$T/$name.diff" 2>&1 || { echo "[$name] MUTATION DID NOT APPLY: $(cat "$T/$name.diff")"; rc=1; continue; }
  echo "[$name] $(grep '^  +' "$T/$name.diff" | cut -c1-110)"
  SRCROOT="$T/$name" TAG=_neg_$name EXTRA_DEFS=-DELEM_VLA STALLS="0 100" MAXPOLLS=3000 bash "$HERE/run_elem.sh" 9 > "$T/$name.log" 2>&1
  grep -E "^stall=" "$T/$name.log" | sed -E 's/ \| ops=.*//' | sed 's/^/    /' | cut -c1-140
  if grep -q "LEAN-COSIM elem matrix: FAIL" "$T/$name.log"; then echo "    抓到了"; else echo "    ★没有抓到"; rc=1; fi
done
[ $rc = 0 ] && echo "LEAN-COSIM elem-vla-neg: PASS (每个变异都被抓到)" || echo "LEAN-COSIM elem-vla-neg: FAIL"
exit $rc
