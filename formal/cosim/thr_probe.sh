#!/bin/bash
# thr_probe.sh —— (multi-hp 分支,2026-12-04)矩阵算子读通路吞吐探针:交付 LLM bit 的宏集 + SoC 的读拆分器和宽位仲裁器,
#   DRAM 换成会排队的模型(lean_axi_qram.v),读延迟 rlat 扫一遍,看解码形状(1 个 token、512 输入 × 768 输出,F2W 多 head)
#   每拍收到多少读数据(满速 = 1 拍 / 周期 = 32 B/cyc @256 位)。数值对拍仍由 run_mvm.sh 的判据管(PASS 才算)。
#   用法(WSL,在仓库根目录):bash formal/cosim/thr_probe.sh ["4 16 32 64 96 128"]
#   i8ref 默认用本仓库 formal/ 编出来的(I8REF=… 可以指别处)。向量是 B4 之前的寄存器号,run_mvm.sh 译成 <名字>_b4.txt,扫延迟时直接用译好的那份。
set -u
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
OUT=${OUT:-/tmp/hp2_thr}
mkdir -p "$OUT/mvm_vectors"
I8REF=${I8REF:-$ROOT/formal/.lake/build/bin/i8ref}   # 先在 formal/ 里 lake build i8ref
"$I8REF" mvm-vectors "$OUT/mvm_vectors" ${MVMSET:-37} 16 > "$OUT/mvm_vectors.log" || exit 1
export OUT TAG=${TAG:-_thr} OPS="$OUT/mvm_vectors/mvm_ops.txt"
export FABRIC_SRCS="$ROOT/src/soc/axi_rd_4kb_split.v $ROOT/src/soc/axi_arb_wide.v $ROOT/formal/cosim/lean_arb_monitor.v ${FABRIC_EXTRA:-}"   # FABRIC_EXTRA:再加的台件(ACC_WT_HP3 时是 lean_axi_rd_shadow.v)
export EXTRA_DEFS="-DMCIF_CREDIT_2X -DGELU_PIPE7 -DLEAN_QRAM -DLEAN_SOC_FABRIC -DARB_MULTI_OUTSTANDING -DSPLIT_MULTI_OUTSTANDING ${MORE_DEFS:-}"
export PLUS="+rgap=0 +rlat=8"
bash "$ROOT/formal/cosim/run_mvm.sh" 2>&1 | grep -E "LEAN-COSIM|LEAN-MON|LEAN-AXI|MISMATCH|TIMEOUT|compile" | head -8
for L in ${1:-4 16 32 64 96 128}; do
  echo "== rlat $L"
  "$OUT/vl_mvm$TAG/mvm" +rgap=0 +rlat=$L +rlat2=$L +ops="${OPS%.txt}_b4.txt" +stall=0 +seed=1 +guard=1 | grep -E "LEAN-THR|LEAN-COSIM|TIMEOUT"
done
