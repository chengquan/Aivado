#!/bin/bash
# run_dma_neg.sh —— 公共 DMA 地址循环监视器(lean_dma_monitor.v)的反向对照:dma_mutate.py 的每个变异各编一份 RTL,
#   跑矩阵乘的集合(MVMSET,默认 0)、逐元素的集合(ELEMSET,默认 0)和单元台 run_dma_nest.sh(随机层表,突发层 4 拍、行长随机,
#   覆盖整数倍的行长),要求每个变异至少在一处让 LEAN-MON dma(或单元台的命令数)报 FAIL。
#   全部被抓到 → 最后一行 LEAN-COSIM dma-neg: PASS,退出 0;有没被抓到的 → FAIL,退出 1。
#   用法:bash formal/cosim/run_dma_neg.sh [变异名 …](默认全部)。OUT 缺省 /tmp/lean_cosim_dmaneg(每个变异各自一个 TAG)。
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
export OUT=${OUT:-/tmp/lean_cosim_dmaneg}
MUTS=${*:-"NOCLR CARRY TAIL LASTALL BRAD"}
ALL=1
for m in $MUTS; do
  SR="$OUT/src_$m"
  python3 "$HERE/dma_mutate.py" "$ROOT" "$SR" "$m" >/dev/null || { echo "$m: mutate failed"; ALL=0; continue; }
  hit=""
  for job in "mvm ${MVMSET:-0}" "elem ${ELEMSET:-0}" "nest 1"; do
    set -- $job
    if [ "$1" = mvm ]; then R=$(SRCROOT="$SR" TAG="_dneg_$m" MVMSET=$2 bash "$HERE/run_mvm.sh" 2>&1)
    elif [ "$1" = elem ]; then R=$(SRCROOT="$SR" TAG="_dneg_$m" bash "$HERE/run_elem.sh" $2 2>&1)
    else R=$(SRCROOT="$SR" OUT="$OUT/nest_$m" bash "$HERE/run_dma_nest.sh" $2 2>&1); fi
    echo "$R" | grep -qE "LEAN-MON dma .*FAIL|LEAN-MON dma E[1-4] |TB-DMA-NEST: FAIL" && hit="$hit $job"
  done
  if [ -n "$hit" ]; then echo "$m: caught by LEAN-MON dma in:$hit"; else echo "$m: NOT caught"; ALL=0; fi
done
[ "$ALL" = 1 ] && { echo "LEAN-COSIM dma-neg: PASS"; exit 0; } || { echo "LEAN-COSIM dma-neg: FAIL"; exit 1; }
