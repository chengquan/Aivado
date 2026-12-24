#!/bin/bash
# run_convfp_tiers.sh —— 浮点卷积按档位跑全矩阵(formal/README.md §5.22「各档和 reuse」那张表)。
#   每个档(Tout/Tin)× 集合 0 / 2 / 3 / 5 × 普通 DRAM 停顿 0 / 40 / 90 × 2 个种子,集合 0、5 再加会排队的 DRAM 2 组;
#   然后是寄存器里的 CHin 不补齐的若干个值(每个值单独跑,挂死不连累别的)。
#       bash formal/cosim/run_convfp_tiers.sh            五个档全跑(约 15 ~ 40 分钟,看机器)
#       TIERS="16/32 32/32" bash formal/cosim/run_convfp_tiers.sh
#       QUICK=1 bash formal/cosim/run_convfp_tiers.sh    每个档只跑集合 1(最小的一个 op)和集合 5,不停顿 —— 改完 ops/conv 先跑这个
#   环境变量:OUT(默认 /tmp/lean_cosim_tiers)、SRCROOT(另一份 src,同 run_convfp.sh)
#   每组一行(run_convfp.sh 的输出);最后汇总,末行 LEAN-COSIM convfp-tiers: PASS / FAIL。
#   为什么要有它:这个算子的端口、搬运、阵列都跟着 Tout / Tin 走,只在一档上对拍覆盖不到别的档
#   (例如 conv_buf.v 的选择器写死 256 位时 Tin = 32 / 64 输出全错,16 / 16 看不出来;变异 DATW256)。别的算子还没有这样的矩阵。
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export OUT=${OUT:-/tmp/lean_cosim_tiers}
mkdir -p "$OUT"
L="$OUT/tiers.log"; : > "$L"
chin_for() {   # 每个档挑的 CHin:余 1、余 Tout + 1、不满一片、正好一片、跨组
  case "$1" in
    8/16)  echo "25 17 9 1 24 3 31 32 20 8 16" ;;
    16/16) echo "17 1 3 24 16" ;;
    16/32) echo "17 33 1 20 49 64" ;;
    32/32) echo "33 1 20 40" ;;
    32/64) echo "33 1 65 40 97" ;;
    *)     echo "1 17" ;;
  esac
}
for tier in ${TIERS:-8/16 16/16 16/32 32/32 32/64}; do
  to=${tier%/*}; ti=${tier#*/}
  if [ -n "${QUICK:-}" ]; then
    for s in 1 5; do TOUT=$to TIN=$ti bash "$HERE/run_convfp.sh" $s >> "$L" 2>&1; done
  else
    for s in 0 2 3 5; do
      TOUT=$to TIN=$ti STALLS="0 40 90" SEEDS="1 2" bash "$HERE/run_convfp.sh" $s >> "$L" 2>&1
    done
    for s in 0 5; do
      TOUT=$to TIN=$ti QRAM=1 STALLS="0 60" PLUS="+rgap=3 +rlat=40 +blat=60" bash "$HERE/run_convfp.sh" $s >> "$L" 2>&1
    done
  fi
  for c in $(chin_for "$tier"); do
    TOUT=$to TIN=$ti PLUS="+maxpolls=4000" MAXSHOW=0 bash "$HERE/run_convfp.sh" $((100 + c)) >> "$L" 2>&1
  done
  echo "档 $tier 跑完:累计 $(grep -c '^集合' "$L") 组,其中 FAIL $(grep '^集合' "$L" | grep -c -- '-> FAIL')"
done
grep '^集合' "$L" | grep -- '-> FAIL' | cut -c1-200
n=$(grep -c '^集合' "$L"); bad=$(grep '^集合' "$L" | grep -c -- '-> FAIL')
outs=$(grep '^集合' "$L" | sed -E 's/.*: [0-9a-f]+ ops, ([0-9]+) outputs.*/\1/' | awk '{s+=$1} END {print s+0}')
echo "合计 $n 组、$outs 个输出;日志 $L"
[ "$n" -gt 0 ] && [ "$bad" = 0 ] && echo "LEAN-COSIM convfp-tiers: PASS ($n runs)" || echo "LEAN-COSIM convfp-tiers: FAIL ($bad / $n runs)"
[ "$n" -gt 0 ] && [ "$bad" = 0 ]
