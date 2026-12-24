#!/bin/bash
# run_elem.sh —— 逐元素运算(ops/elem,加 / 减 / 乘)的整算子对拍:Lean 生成寄存器值、DRAM 里的 A 和 B、期望输出 →
#   Verilator 跑加速器顶层 → 逐个比写回 DRAM 的输出。用的是矩阵乘那个台(tb_mvm_lean.v);每个 op 自己带窗口号(B4:elem 窗口 2,csr_legacy.py 按旧启动值认出算子)。
#       bash formal/cosim/run_elem.sh [集合号]   默认 0(10 次 op:加 / 减 / 乘、多个突发、多行多通道片、mode 5 / 6、单拍);1 = 两次大一些的
#   判据行:LEAN-COSIM elem: PASS(数值)和 LEAN-MON elem: PASS(监视器 lean_elem_monitor.v:信用、A 突发 FIFO 的配对)
#                                              2 = 9496 个通道片,3 = 1024~3000 片,4 = 固件的形状,
#                                              5 = 4095 片,6 = 4097 片,7 = 4096 片,8 = mode 3(查 SiLU 表再乘)
#                                              片数 n 是 20 位、上限 1,048,560,全部 PASS(n 只有 12 位时 2 只算前 1304 片、
#                                              6 只算 1 片、7 不结束;formal/README.md §4 第三十二轮)。9 ~ 11 要另编,见下面
#   STALLS / SEEDS:DRAM 停顿强度和随机种子的列表(同 run_mvm.sh)。
#   两个编译宏的电路要另编一份(formal/README.md §5.23):
#       TAG=_vla  EXTRA_DEFS=-DELEM_VLA  bash formal/cosim/run_elem.sh 9      mode 4 / 5 / 6 / 7(s、t 在 reg15)
#       TAG=_gelu EXTRA_DEFS=-DELEM_GELU LUT=fpga/zcu102_psddr/gelu_lut.hex bash formal/cosim/run_elem.sh 10   mode 3 = 查 GELU 表(不乘 B)
#       TAG=_gelu EXTRA_DEFS=-DELEM_GELU LUT=fpga/zcu102_psddr/gelu_lut.hex PLUS=+inplace=1 bash formal/cosim/run_elem.sh 11   DeiT / ViT 固件的调用形状(原地运算)
#   mode 3 的表是 fpga/zcu102_psddr/silu_lut.hex(交付的 LLM bit 烤进去的那张);仿真程序在那个目录里跑,elem_silu_shim 的 $readmemh 才找得到它。
#  换档:TOUT=8 bash formal/cosim/run_elem.sh [集合]   或 TOUT=32。整个加速器按那一档编(另一份仿真程序,TAG 自动带 _t<Tout>),
#       向量按 2·Tout 字节一个像素排。默认 16(交付的 transformer bit 的档)。Tout 8 是 GUI 导出的默认档。
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "$HERE/cosim_verdict.sh" || exit 1   # 退出码判定(失败 / 缺 PASS / 计数为 0 都非零退出)
ROOT="$(cd "$HERE/../.." && pwd)"
OUT=${OUT:-/tmp/lean_cosim}
W=${1:-0}
TOUT=${TOUT:-16}
if [ "$TOUT" != 16 ]; then
  case $TOUT in 8) export TOUT_DEF="";; 32) export TOUT_DEF="-DTOUT_T32";; *) echo "bad TOUT"; exit 1;; esac
  export TAG="${TAG:-}_t$TOUT"
fi
mkdir -p "$OUT/elem_vectors_$W"
[ -f "$HOME/.elan/env" ] && . "$HOME/.elan/env"
(cd "$ROOT/formal" && lake build i8ref) || exit 1
cosim_gen "$OUT/elem_vectors.log" "$ROOT/formal/.lake/build/bin/i8ref" elem-vectors "$OUT/elem_vectors_$W" "$W" "${LUT:-$ROOT/fpga/zcu102_psddr/silu_lut.hex}" "$TOUT" || exit 1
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
    B4OPS=$(cosim_b4ops elem "$OUT/elem_vectors_$W/elem_ops.txt") || exit 1   # Lean 的旧寄存器号 -> B4 的窗口 + 偏移(csr_legacy.py)
    R=$(cd "$ROOT/fpga/zcu102_psddr" && "$OUT/vl_mvm${TAG:-}/mvm" ${PLUS:-} +guard=1 +ops="$B4OPS" +name=elem +stall=$st +seed=$sd +maxpolls=${MAXPOLLS:-200000} | grep -E "LEAN-MON mcif|LEAN-MON xbar|LEAN-MON dma|LEAN-COSIM|MISMATCH|lean_mvm|LEAN-MON elem|usage|cannot")
    if [ "${STALLS:-0}" = "0" ]; then echo "$R" | grep -v "LEAN-MON dma"; else
      echo "stall=$st seed=$sd: $(echo "$R" | grep -E "lean_mvm: [0-9]+ ops" | sed 's/lean_mvm: //') | $(echo "$R" | grep -E "LEAN-MON elem: ops" | sed 's/LEAN-MON elem: //;s/ | C=D=3//') | $(echo "$R" | grep -E "LEAN-MON elem: (PASS|FAIL)" | sed 's/LEAN-MON elem: /monitor /') | $(echo "$R" | grep LEAN-COSIM | sed 's/LEAN-COSIM elem: /numeric /')"
      echo "$R" | grep -E "LEAN-MON elem: violations" | grep -v "E1=0 E2=0 A1=0 A2=0 A3=0 A4=0" | head -2
    fi
    echo "$R" | grep -q "LEAN-COSIM elem: PASS" || ALLOK=0
    cosim_ops_ok "$R" || ALLOK=0
    if echo "$R" | grep -q "LEAN-MON xbar .*FAIL"; then ALLOK=0; echo "$R" | grep -B1 "LEAN-MON xbar .*FAIL" | cut -c1-460 | head -4; fi
    [ -n "${XBAR:-}" ] && echo "$R" | grep "LEAN-MON xbar" | grep -v ": PASS$" | sed 's/tb_[a-z_]*\.//' | cut -c1-460
    if echo "$R" | grep -q "LEAN-MON mcif[rw] .*FAIL"; then ALLOK=0; echo "$R" | grep -B1 "LEAN-MON mcif[rw] .*FAIL" | cut -c1-400 | head -6; fi
    if echo "$R" | grep -q "LEAN-MON dma .*FAIL"; then ALLOK=0; echo "$R" | grep "LEAN-MON dma" | grep -v ": PASS$" | sed 's/tb_[a-z_]*\.//' | cut -c1-300 | head -8; fi
    [ "${STALLS:-0}" = "0" ] && echo "$R" | grep -q "LEAN-MON dma" && echo "LEAN-MON dma: $(echo "$R" | grep -c 'LEAN-MON dma .*: PASS$') DMA address loops PASS (common_dma_nest vs DmaNest.lean)"
    [ -n "${DMA:-}" ] && echo "$R" | grep "LEAN-MON dma" | sed 's/tb_[a-z_]*\.//' | cut -c1-300
    [ -n "${MCIF:-}" ] && echo "$R" | grep "LEAN-MON mcif" | grep -v ": PASS$" | sed 's/tb_[a-z_]*\.//' | cut -c1-360
    echo "$R" | grep -q "LEAN-MON elem: PASS" || ALLOK=0
  done
done
if [ "$NRUN" -gt 1 ]; then
  [ "$ALLOK" = 1 ] && echo "LEAN-COSIM elem matrix: PASS ($NRUN runs)" || echo "LEAN-COSIM elem matrix: FAIL ($NRUN runs)"
fi
cosim_finish elem
