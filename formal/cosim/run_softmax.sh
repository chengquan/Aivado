#!/bin/bash
# run_softmax.sh —— Softmax 算子(ops/softmax)的整算子对拍:Lean 生成寄存器值、DRAM 里的输入和期望输出 →
#   Verilator 跑加速器顶层 → 逐个比写回 DRAM 的输出。用的是矩阵乘那个台(tb_mvm_lean.v,op 的格式相同,启动位不同)。
#       bash formal/cosim/run_softmax.sh [集合号]      默认 0;1 = 150 行(两段),2 = 只有 1 行(KV_cache_mode),3 = 300 行带掩码
#   判据行:LEAN-COSIM softmax: PASS(数值)和 LEAN-MON softmax: PASS(信用监视器 lean_softmax_monitor.v)
#   STALLS / SEEDS:DRAM 停顿强度和随机种子的列表(同 run_mvm.sh)。生成向量时还会打印模型离真正的 softmax 多远(浮点数量的)。
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "$HERE/cosim_verdict.sh" || exit 1   # 退出码判定(失败 / 缺 PASS / 计数为 0 都非零退出)
ROOT="$(cd "$HERE/../.." && pwd)"
OUT=${OUT:-/tmp/lean_cosim}
W=${1:-0}
# 换档:TOUT=8 / TOUT=32(默认 16)。整个加速器按那一档编(TAG 自动带 _t<Tout>),向量按 2·Tout 字节一拍排,
#   通道组数按 16 路时的通道数折算(有效通道数不变)。
TOUT=${TOUT:-16}
if [ "$TOUT" != 16 ]; then
  case $TOUT in 8) export TOUT_DEF="";; 32) export TOUT_DEF="-DTOUT_T32";; *) echo "bad TOUT"; exit 1;; esac
  export TAG="${TAG:-}_t$TOUT"
fi
mkdir -p "$OUT/softmax_vectors_$W"
[ -f "$HOME/.elan/env" ] && . "$HOME/.elan/env"
(cd "$ROOT/formal" && lake build i8ref) || exit 1
cosim_gen "$OUT/softmax_vectors.log" "$ROOT/formal/.lake/build/bin/i8ref" softmax-vectors "$OUT/softmax_vectors_$W" "$W" "$TOUT" || exit 1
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
    B4OPS=$(cosim_b4ops matrix "$OUT/softmax_vectors_$W/softmax_ops.txt") || exit 1   # Lean 的旧寄存器号 -> B4 的窗口 + 偏移(csr_legacy.py)
    R=$("$OUT/vl_mvm${TAG:-}/mvm" ${PLUS:-} +ops="$B4OPS" +amx="$OUT/softmax_vectors_$W/softmax_amx.txt" +name=softmax +stall=$st +seed=$sd +maxpolls=${MAXPOLLS:-400000} | grep -E "LEAN-MON mcif|LEAN-MON xbar|LEAN-MON dma|LEAN-COSIM|MISMATCH|lean_mvm|LEAN-MON softmax|usage|cannot")
    if [ "${STALLS:-0}" = "0" ]; then echo "$R" | grep -v "LEAN-MON dma"; else
      echo "stall=$st seed=$sd: $(echo "$R" | grep -E "lean_mvm: [0-9]+ ops" | sed 's/lean_mvm: //') | $(echo "$R" | grep -E "LEAN-MON softmax: reloads" | sed 's/LEAN-MON softmax: //;s/ | C=D=5//') | $(echo "$R" | grep -E "LEAN-MON softmax: (PASS|FAIL)" | sed 's/LEAN-MON softmax: /monitor /') | $(echo "$R" | grep LEAN-COSIM | sed 's/LEAN-COSIM softmax: /numeric /')"
      echo "$R" | grep -E "LEAN-MON softmax (S1|SQ)" | head -3
    fi
    echo "$R" | grep -q "LEAN-COSIM softmax: PASS" || ALLOK=0
    cosim_ops_ok "$R" || ALLOK=0
    if echo "$R" | grep -q "LEAN-MON xbar .*FAIL"; then ALLOK=0; echo "$R" | grep -B1 "LEAN-MON xbar .*FAIL" | cut -c1-460 | head -4; fi
    [ -n "${XBAR:-}" ] && echo "$R" | grep "LEAN-MON xbar" | grep -v ": PASS$" | sed 's/tb_[a-z_]*\.//' | cut -c1-460
    if echo "$R" | grep -q "LEAN-MON mcif[rw] .*FAIL"; then ALLOK=0; echo "$R" | grep -B1 "LEAN-MON mcif[rw] .*FAIL" | cut -c1-400 | head -6; fi
    if echo "$R" | grep -q "LEAN-MON dma .*FAIL"; then ALLOK=0; echo "$R" | grep "LEAN-MON dma" | grep -v ": PASS$" | sed 's/tb_[a-z_]*\.//' | cut -c1-300 | head -8; fi
    [ "${STALLS:-0}" = "0" ] && echo "$R" | grep -q "LEAN-MON dma" && echo "LEAN-MON dma: $(echo "$R" | grep -c 'LEAN-MON dma .*: PASS$') DMA address loops PASS (common_dma_nest vs DmaNest.lean)"
    [ -n "${DMA:-}" ] && echo "$R" | grep "LEAN-MON dma" | sed 's/tb_[a-z_]*\.//' | cut -c1-300
    [ -n "${MCIF:-}" ] && echo "$R" | grep "LEAN-MON mcif" | grep -v ": PASS$" | sed 's/tb_[a-z_]*\.//' | cut -c1-360
    echo "$R" | grep -q "LEAN-MON softmax: PASS" || ALLOK=0
  done
done
if [ "$NRUN" -gt 1 ]; then
  [ "$ALLOK" = 1 ] && echo "LEAN-COSIM softmax matrix: PASS ($NRUN runs)" || echo "LEAN-COSIM softmax matrix: FAIL ($NRUN runs)"
fi
cosim_finish softmax
