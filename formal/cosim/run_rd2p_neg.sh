#!/bin/bash
# run_rd2p_neg.sh —— 拆路模块监视器的反向对照(第五十六轮):rd2p_mutate.py 的每个变异各编一份,跑 MX 单元台 quick(拆路模式),
#   只跑 5 个用例(NEG_ONLY;单 token 长 K、多 token、特征图布局 —— 预留顶满 128 项、在途顶满 8 笔的那几种),
#   要求每个变异都让 LEAN-MON rd2p 报违例(MXTB ERROR: LEAN-MON rd2p …)。全部抓到 → LEAN-COSIM rd2p-neg: PASS,退出 0。
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
BASE=${OUT:-/tmp/lean_cosim_rd2pneg}
ALL=1
#   RRESP0 / RRESPLO 要有读错误才看得出来:第 0 条路第 4 拍(低半)回 SLVERR(+rerr_path=0 +rerr_beat=4)。
for m in ${*:-NOSEL ARLEN0 HALF0 NORSV0 LAST NOORD HEAD RRESP0 RRESPLO}; do
  case $m in RRESP*) XPLUS="+rerr_path=0 +rerr_beat=4" ;; *) XPLUS="" ;; esac
  SR="$BASE/src_$m"
  python3 "$HERE/rd2p_mutate.py" "$ROOT" "$SR" "$m" >/dev/null || { echo "$m: mutate failed"; ALL=0; continue; }
  R=$(OUT="$BASE/run_$m" MXSRC="$SR" MAXSHOW=40 XPLUS="$XPLUS" ONLY="${NEG_ONLY:-q_fp4_896 q_int8_feat2 q_fp4_feat3 q_fp4_8192 q_int8_ctg9}" bash "$HERE/run_rd2p.sh" quick 2>&1)
  hit=$(echo "$R" | grep -oE "LEAN-MON rd2p [A-Z][0-9] [a-z0-9/ ]+" | sort | uniq -c | sort -rn | head -2 | awk '{$1=$1; print}' | tr '\n' ';')
  if [ -n "$hit" ]; then echo "$m: caught ($hit)"; else echo "$m: NOT caught"; echo "$R" | tail -3; ALL=0; fi
done
[ "$ALL" = 1 ] && { echo "LEAN-COSIM rd2p-neg: PASS"; exit 0; } || { echo "LEAN-COSIM rd2p-neg: FAIL"; exit 1; }
