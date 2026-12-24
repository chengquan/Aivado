#!/bin/bash
# run_filter.sh —— Filter 算子(ops/filter)的整算子对拍:Lean 生成寄存器值、DRAM 里的输入和权重、期望输出 →
#   Verilator 跑加速器顶层 → 逐个比写回 DRAM 的卷积输出和命中索引。用的是矩阵乘那个台(tb_mvm_lean.v),
#   每个 op 自己带窗口号(B4:filter 窗口 9,csr_legacy.py 按旧启动值认出 S0 / S1 / S2);一次完整的运算 = S0 一个 op + S1 每片一个 op + S2 一个 op。
#       bash formal/cosim/run_filter.sh [集合号]
#           0 = 默认:两次完整的运算(固件的形状 8 组权重 104 片;3 组权重 62 片),约 2 万个卷积输出 + 命中索引
#           1 = 第一次运算的命中数恰是 16 的整数倍,期望值按「索引 FIFO 里剩一拍、排到下一次最前面」算(应当 PASS)
#           2 = 与 1 同样的输入,期望值按「没有残留」算(数值会报 FAIL,见 formal/README.md §4 第十一轮)
#           3 = 第一次运算命中数为 0,接着再跑一次(第二次的 S2 会超时,见 formal/README.md §4 第十一轮)
#           4 = 另外三种形状(1 组权重不填充不对齐、5 组、2 组;中间片的 mode 用 0/2/3/5/6/7)
#   判据行:LEAN-COSIM filter: PASS(数值)和 LEAN-MON filter: PASS(监视器 lean_filter_monitor.v)
#   STALLS / SEEDS:DRAM 停顿强度和随机种子的列表(同 run_mvm.sh)。VERBOSE=1 时每个 op 打一行。
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "$HERE/cosim_verdict.sh" || exit 1   # 退出码判定(失败 / 缺 PASS / 计数为 0 都非零退出)
ROOT="$(cd "$HERE/../.." && pwd)"
OUT=${OUT:-/tmp/lean_cosim}
W=${1:-0}
# 换档:TOUT=8 / TOUT=32(默认 16)。整个加速器按那一档编(TAG 自动带 _t<Tout>);
#   一组权重占 ceil(21 / Tout) 拍,命中索引每拍 Tout 个;这一档放不下的运算生成器会跳过并说明。
#   PARTIAL_LAST=1:末片的输出点数可以不是 Tout 的整数倍(Tout 32 时只能这样切 10000 个点)。
TOUT=${TOUT:-16}
if [ "$TOUT" != 16 ]; then
  case $TOUT in 8) export TOUT_DEF="";; 32) export TOUT_DEF="-DTOUT_T32";; *) echo "bad TOUT"; exit 1;; esac
  export TAG="${TAG:-}_t$TOUT"
fi
mkdir -p "$OUT/filter_vectors_$W"
[ -f "$HOME/.elan/env" ] && . "$HOME/.elan/env"
(cd "$ROOT/formal" && lake build i8ref) || exit 1
cosim_gen "$OUT/filter_vectors.log" "$ROOT/formal/.lake/build/bin/i8ref" filter-vectors "$OUT/filter_vectors_$W" "$W" "$TOUT" ${PARTIAL_LAST:+1} || exit 1
# 编译交给 run_mvm.sh(同一个仿真程序),这里只用它编出来的可执行文件
if ! cosim_mvm_fresh "$ROOT" "$OUT/vl_mvm${TAG:-}" || [ -n "${REBUILD:-}" ] || [ -n "${SRCROOT:-}" ]; then   # 源码 / 宏变了就重编
  COMPILE_ONLY=1 bash "$HERE/run_mvm.sh" >"$OUT/mvm_build.log" 2>&1 \
    || { echo "mvm simulator build failed:"; tail -20 "$OUT/mvm_build.log"; exit 1; }
fi
[ -x "$OUT/vl_mvm${TAG:-}/mvm" ] || { echo "simulator not built; run formal/cosim/run_mvm.sh first"; exit 1; }
ALLOK=1; NRUN=0
for st in ${STALLS:-0}; do
  for sd in ${SEEDS:-1}; do
    NRUN=$((NRUN+1))
    B4OPS=$(cosim_b4ops elem "$OUT/filter_vectors_$W/filter_ops.txt") || exit 1   # Lean 的旧寄存器号 -> B4 的窗口 + 偏移(csr_legacy.py)
    R=$("$OUT/vl_mvm${TAG:-}/mvm" ${PLUS:-} +ops="$B4OPS" +name=filter +stall=$st +seed=$sd +maxpolls=${MAXPOLLS:-60000} | grep -E "LEAN-MON mcif|LEAN-MON xbar|LEAN-MON dma|LEAN-COSIM|MISMATCH|lean_mvm|LEAN-MON filter|usage|cannot")
    if [ -n "${VERBOSE:-}" ]; then echo "$R"
    elif [ "${STALLS:-0}" = "0" ]; then
      echo "$R" | grep -E "MISMATCH" | head -${MAXSHOW:-8}
      echo "$R" | grep -E "lean_mvm: op" | grep -v " 0 mismatches" | head -8
      echo "$R" | grep -E "TIMEOUT" | head -4
      echo "$R" | grep -E "lean_mvm: [0-9]+ ops|LEAN-MON filter|LEAN-COSIM"
    else
      echo "stall=$st seed=$sd: $(echo "$R" | grep -E "lean_mvm: [0-9]+ ops" | sed 's/lean_mvm: //') | $(echo "$R" | grep -E "LEAN-MON filter: S1" | sed 's/LEAN-MON filter: //') | $(echo "$R" | grep -E "LEAN-MON filter: (PASS|FAIL)" | sed 's/LEAN-MON filter: /monitor /') | $(echo "$R" | grep LEAN-COSIM | sed 's/LEAN-COSIM filter: /numeric /')"
      echo "$R" | grep -E "LEAN-MON filter F1" | grep -v "F1=0 W1=0 (credit+R != 2K+K\*Dq while reading: 0) W2=0 V1=0" | head -2
    fi
    echo "$R" | grep -q "LEAN-COSIM filter: PASS" || ALLOK=0
    cosim_ops_ok "$R" || ALLOK=0
    if echo "$R" | grep -q "LEAN-MON xbar .*FAIL"; then ALLOK=0; echo "$R" | grep -B1 "LEAN-MON xbar .*FAIL" | cut -c1-460 | head -4; fi
    [ -n "${XBAR:-}" ] && echo "$R" | grep "LEAN-MON xbar" | grep -v ": PASS$" | sed 's/tb_[a-z_]*\.//' | cut -c1-460
    if echo "$R" | grep -q "LEAN-MON mcif[rw] .*FAIL"; then ALLOK=0; echo "$R" | grep -B1 "LEAN-MON mcif[rw] .*FAIL" | cut -c1-400 | head -6; fi
    if echo "$R" | grep -q "LEAN-MON dma .*FAIL"; then ALLOK=0; echo "$R" | grep "LEAN-MON dma" | grep -v ": PASS$" | sed 's/tb_[a-z_]*\.//' | cut -c1-300 | head -8; fi
    [ "${STALLS:-0}" = "0" ] && echo "$R" | grep -q "LEAN-MON dma" && echo "LEAN-MON dma: $(echo "$R" | grep -c 'LEAN-MON dma .*: PASS$') DMA address loops PASS (common_dma_nest vs DmaNest.lean)"
    [ -n "${DMA:-}" ] && echo "$R" | grep "LEAN-MON dma" | sed 's/tb_[a-z_]*\.//' | cut -c1-300
    [ -n "${MCIF:-}" ] && echo "$R" | grep "LEAN-MON mcif" | grep -v ": PASS$" | sed 's/tb_[a-z_]*\.//' | cut -c1-360
    echo "$R" | grep -q "LEAN-MON filter: PASS" || ALLOK=0
  done
done
if [ "$NRUN" -gt 1 ]; then
  [ "$ALLOK" = 1 ] && echo "LEAN-COSIM filter matrix: PASS ($NRUN runs)" || echo "LEAN-COSIM filter matrix: FAIL ($NRUN runs)"
fi
cosim_finish filter
