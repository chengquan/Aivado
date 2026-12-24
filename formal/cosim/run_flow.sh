#!/bin/bash
# run_flow.sh —— 握手对拍:在真正的 RTL 仿真里逐拍核对 Credit.lean / WtSwitch.lean / ParamAlign.lean / BufReady.lean 的结论。
#   现有的 tb_convint8_pc 加上两个监视器 lean_flow_monitor.v、lean_buf_monitor.v(-DLEAN_FLOW_MON),给 DRAM 的 W / R 通道加随机停顿,
#   让「下游不收」「数据晚到」这些情况真的发生;每组停顿同时导出数据,用 i8ref 再核一遍数值。
#   在 WSL / Linux 里跑:
#       bash formal/cosim/run_flow.sh                         # 默认档 Tin16/Tout8
#       # 交付的 CNN bit 的配置(阵列档位 + 三个 pcfix 宏):
#       TIER='-DTOUT_T32 -DCI8_TIN_T32 -DTIN_T32 -DCI8_NARROW_ACC -DI8_PC_GRP_FROM_DAT -DI8_PC_PARAM_INTERLOCK -DI8_DAT_ADDR -DSPLIT_POW2_SHIFT' \
#           bash formal/cosim/run_flow.sh
#       STALLS="0 30 100" SEEDS="1 2" bash formal/cosim/run_flow.sh    # 换停顿强度(0..127)和随机种子
#       EXTRA="+lean_no_init" KEEP_GOING=1 bash formal/cosim/run_flow.sh   # 反向对照:第 2 趟起不给 buf_init
#   判据行(每组一行):LEAN-COSIM flow: PASS、LEAN-COSIM buf: PASS、LEAN-COSIM conv: PASS,以及 tb 自己的 PASS 行
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
export OUT=${OUT:-/tmp/lean_cosim/flow}
mkdir -p "$OUT"
[ -f "$HOME/.elan/env" ] && . "$HOME/.elan/env"

(cd "$ROOT/formal" && lake build i8ref) || exit 1

# 编译(带监视器)+ 不加停顿跑一遍
export TIER="${TIER:-} -DLEAN_FLOW_MON $HERE/lean_flow_monitor.v $HERE/lean_buf_monitor.v"
rm -f "$OUT/vl/e2e"
bash "$ROOT/src/operator/ops/conv/tb/run_e2e_src.sh" > "$OUT/first.log" 2>&1
[ -x "$OUT/vl/e2e" ] || { grep -E "compile errors|%Error" -A8 "$OUT/first.log" | head -30; echo "run_flow: 编译没有通过"; exit 1; }
# 不加停顿的首跑没过就不往下跑;KEEP_GOING=1 时照样跑(做反向对照、要看监视器报什么的时候用)
if grep -qE "FAIL|TIMEOUT" "$OUT/first.log" && [ -z "${KEEP_GOING:-}" ]; then
  grep -E "FAIL|TIMEOUT" "$OUT/first.log" | head -5
  echo "run_flow: 不加停顿的首跑没有通过(上面是匹配到的行),不再往下跑"; exit 1
fi

rc=0; n=0
for st in ${STALLS:-0 20 60 110}; do
  for sd in ${SEEDS:-1 2 3}; do
    [ "$st" = 0 ] && [ "$sd" != 1 ] && continue
    echo "----- stall=$st seed=$sd"; n=$((n+1))
    rm -f "$OUT/lean_dump.txt"
    (cd "$ROOT/src" && "$OUT/vl/e2e" +lean_stall=$st +lean_seed=$sd +lean_dump="$OUT/lean_dump.txt" ${EXTRA:-} > "$OUT/run.log" 2>&1)
    grep -E "端到端 PASS|FAIL|TIMEOUT|lean_mon\]|lean_buf\]|LEAN-COSIM flow|LEAN-COSIM buf" "$OUT/run.log"
    grep -q "LEAN-COSIM flow: PASS" "$OUT/run.log" || rc=1
    grep -q "LEAN-COSIM buf: PASS" "$OUT/run.log" || rc=1
    grep -q "端到端 PASS" "$OUT/run.log" || rc=1
    if [ -s "$OUT/lean_dump.txt" ]; then
      CV=$("$ROOT/formal/.lake/build/bin/i8ref" conv "$OUT/lean_dump.txt"); echo "$CV" | grep -E "LEAN-COSIM|≠"
      echo "$CV" | grep -q "LEAN-COSIM conv: PASS" || rc=1
    else
      echo "没有导出 lean_dump.txt"; rc=1
    fi
  done
done
[ $n -gt 0 ] || rc=1   # 一组都没跑也算失败
[ $rc = 0 ] && echo "LEAN-COSIM flow matrix: PASS ($n runs)" || echo "LEAN-COSIM flow matrix: FAIL ($n runs)"
exit $rc
