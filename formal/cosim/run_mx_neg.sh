#!/bin/bash
# run_mx_neg.sh —— MX 算子对拍的反向对照(formal/README.md §5.21):每个变异一份临时的 src(mx_mutate.py),跑 run_mx.sh quick 那一套,
#   至少一组 FAIL 才算这个变异被抓到。
#       bash formal/cosim/run_mx_neg.sh [变异名 …]        不给名字就跑全部 21 个(15 个算术 + 6 个握手)
#   TMNEXT 是等价变异(取 T_max 永远取队头:formal/AivadoFormal/MxFlow.lean 的 mxt_next_unreachable 证了「取下一项」那一支走不到),
#   它的判据反过来:31 组全部 PASS 才对(按「至少一组 FAIL」判的话整个脚本必然报 FAIL)。
#   环境变量:T=<放临时 src 的目录,默认 /tmp/mx_neg>、OUT(默认 /tmp/lean_cosim_neg/mx)
#   每个变异先打印改动(确认真的落在文件上),再打一行结论和报 FAIL 的用例名;最后一行 LEAN-COSIM mx-neg: PASS / FAIL。
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
T=${T:-/tmp/mx_neg}
export OUT=${OUT:-/tmp/lean_cosim_neg/mx}
mkdir -p "$T" "$OUT"
ALL="AQTIE AQSAT AQNEG AQCLAMP LMAX FP4TAB I8SIGN SHWRAP G16 E2OFF TMAXTREE TOFPTIE TOFPSTK TOFPSUB TOFPINF CREDIT TMNEXT TMPUSH ABADDR RQ4K WLAST"
EQUIV="TMNEXT"   # 等价变异:应当全部 PASS
rc=0
for name in ${@:-$ALL}; do
  python3 "$HERE/mx_mutate.py" "$ROOT" "$T/$name" "$name" > "$T/$name.diff" 2>&1 || { echo "[$name] MUTATION DID NOT APPLY: $(cat "$T/$name.diff")"; rc=1; continue; }
  echo "[$name] $(grep '^  +' "$T/$name.diff" | cut -c1-110)"
  expect=FAIL; case " $EQUIV " in *" $name "*) expect=PASS ;; esac
  SRCROOT="$T/$name" TAG=_$name EXPECT=$expect bash "$HERE/run_mx.sh" quick > "$T/$name.log" 2>&1 || rc=1
  echo "    $(grep 'LEAN-COSIM mx matrix' "$T/$name.log")  报 FAIL 的用例: $(grep -- '-> FAIL' "$T/$name.log" | sed 's/ \[.*//' | sort -u | xargs)"
done
[ $rc = 0 ] && echo "LEAN-COSIM mx-neg: PASS (每个变异都被抓到)" || echo "LEAN-COSIM mx-neg: FAIL"
exit $rc
