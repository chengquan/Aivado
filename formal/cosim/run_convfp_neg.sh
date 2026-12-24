#!/bin/bash
# run_convfp_neg.sh —— 浮点卷积对拍的反向对照(formal/README.md §5.22):每个变异一份临时的 src(convfp_mutate.py),跑默认集合(8 个 op;后处理的变异跑集合 3),
#   应当 FAIL(对拍对不上或者超时)。
#       bash formal/cosim/run_convfp_neg.sh [变异名 …]      不给名字就跑全部 17 个(6 个主通路 + 4 个后处理 + 3 个档位 / 切片 + 4 个 reuse)
#   环境变量:T=<放临时 src 的目录,默认 /tmp/convfp_neg>、OUT(默认 /tmp/lean_cosim_neg/convfp)
#   每个变异先打印改动,再打一行结论;最后一行 LEAN-COSIM convfp-neg: PASS / FAIL。
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
T=${T:-/tmp/convfp_neg}
export OUT=${OUT:-/tmp/lean_cosim_neg/convfp}
mkdir -p "$T" "$OUT"
ALL="SCALE LOADNEW RELU PADX STRIDEY KXKY BNSWAP BNRELU BNPIX RESMODE DATW256 SLICES SLICEOLD REUSEDATCLR REUSEWTCLR REUSEDATLOAD REUSEWTLOAD"
rc=0
for name in ${@:-$ALL}; do
  python3 "$HERE/convfp_mutate.py" "$ROOT" "$T/$name" "$name" > "$T/$name.diff" 2>&1 || { echo "[$name] MUTATION DID NOT APPLY: $(cat "$T/$name.diff")"; rc=1; continue; }
  echo "[$name] $(grep '^  +' "$T/$name.diff" | cut -c1-110)"
  set=0; to=16; ti=16
  case "$name" in
    BN*|RES*) set=3 ;;                 # 后处理的变异跑集合 3(BN / 残差)
    DATW256)  set=1; to=16; ti=32 ;;   # 档位的变异跑它管的那一档
    SLICES)   set=1; to=8 ;;
    SLICEOLD) set=125; to=8 ;;         # 寄存器里的 CHin = 25(不补齐)
    REUSE*)   set=5 ;;                 # reuse 的变异跑集合 5
  esac
  TOUT=$to TIN=$ti SRCROOT="$T/$name" TAG=_$name EXPECT=FAIL PLUS="+maxpolls=3000" bash "$HERE/run_convfp.sh" $set > "$T/$name.log" 2>&1 || rc=1
  echo "    $(grep -E '^集合' "$T/$name.log" | cut -c1-150)"
  echo "    $(grep 'LEAN-COSIM convfp matrix' "$T/$name.log")"
done
[ $rc = 0 ] && echo "LEAN-COSIM convfp-neg: PASS (每个变异都被抓到)" || echo "LEAN-COSIM convfp-neg: FAIL"
exit $rc
