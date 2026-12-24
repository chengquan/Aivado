#!/bin/bash
# run_mvm.sh —— 矩阵乘算子(ops/gemm)的整算子对拍:Lean 生成寄存器值、DRAM 内容和期望输出 →
#   Verilator 跑加速器顶层(aivado_acc_flat + 行为级 DRAM)→ 逐个比写回 DRAM 的输出。
#   在 WSL / Linux 里跑(要 Lean 工具链和 Verilator >= 5):
#       bash formal/cosim/run_mvm.sh
#   判据行:LEAN-COSIM mvm: PASS(数值)、LEAN-MON mvm: PASS(握手监视器 lean_mvm_monitor.v)和
#   LEAN-MON mvm-sched: PASS(两个读循环的次序和地址 = GemmSched.lean 的模型);
#   STALLS="0 20 60 110" SEEDS="1 2" 时跑多组带 DRAM 停顿的,最后一行 LEAN-COSIM mvm matrix: PASS。
#   配置是交付的 transformer 那一档(Tout = 16、DRAM 256 位),文件和宏的取法同 tb/tb_soc_mvm/build.sh:
#   不编 ops/conv 下的模块(卷积的头文件会改写全局宏 AXI_BURST_LEN;目录只留作 include 路径),
#   定义 DISABLE_CONV / DISABLE_CONVINT8。
#   权重缓存取交付 bit 的大小(s_WT_BUF_LOG2BITS=17,512 行;tb/tb_soc_mvm 不传这个宏,是 256 行);WTBITS=16 可以换回 256 行。
#   MVMSET=<集合号> 换一组向量(默认那组之外:20 / 22 / 24 是 F2W 多个输出通道组的,见 formal/README.md §4 第二十四轮;
#   42 = Weight_Head 写成 0,自动带 +refuse=1:应当被起跑检查拒绝;46 = 一批的 B 装不进 WT BUF,同样自动 +refuse=1;
#   47 = 正好装得下的 aw / abt 形状)。
#   每次运行带 +guard=1:加速器写到「期望输出所在的那些拍」之外的写命令也算不通过(PLUS="+guard=0" 可以关掉)。
#   COMPILE_ONLY=1:只编仿真程序(softmax / ln / chpool / elem / filter 用它),不生成向量、不跑;编出可执行文件退出 0,否则非零。
#   OPS=<文件> 时不重新生成向量。SRCROOT=<另一份 src>、EXTRA_DEFS、PLUS(额外的运行参数)、TAG(可执行文件目录的后缀)可选。
#   上面这组宏比交付的 LLM bit(fpga/zcu102_psddr/build_llm_pso.tcl)少两个会改到加速器内部的:
#     MCIF_CREDIT_2X(读口 credit 从 1 个突发变成 2 个 —— 一个读口可以同时有两笔读在途)和 GELU_PIPE7。
#     带上它们、并把 DRAM 换成会排队的模型(lean_axi_qram.v)的跑法:
#       TAG=_q EXTRA_DEFS="-DMCIF_CREDIT_2X -DGELU_PIPE7 -DLEAN_QRAM" PLUS="+rgap=0 +rlat=4" bash formal/cosim/run_mvm.sh
#     (TAG / EXTRA_DEFS / PLUS 对 run_softmax.sh、run_ln.sh、run_filter.sh、run_elem.sh、run_chpool.sh 同样有效。)
#   再夹上 SoC 里加速器出口到 DRAM 之间的两个模块(读口的 4 KB 拆分器 + 宽位仲裁器,接法照 src/soc/biriscv_soc.v),「CPU 一侧」由
#     lean_cpu_traffic.v 扮演(+cpu=<0..127>):
#       TAG=_f2 FABRIC_SRCS="src/soc/axi_rd_4kb_split.v src/soc/axi_arb_wide.v formal/cosim/lean_arb_monitor.v" \
#         EXTRA_DEFS="-DMCIF_CREDIT_2X -DGELU_PIPE7 -DLEAN_QRAM -DLEAN_SOC_FABRIC -DARB_MULTI_OUTSTANDING -DSPLIT_MULTI_OUTSTANDING" \
#         PLUS="+rgap=0 +cpu=40" bash formal/cosim/run_mvm.sh
#     (去掉后两个宏就是 CNN 的 bit 用的「一次一笔读」的档;FABRIC_SRCS 要写成从仓库根目录起的绝对路径或者在仓库根目录下跑。)
#     输出里多出来的行:LEAN-AXI acc / dram(两头的协议检查,见 lean_axi_check.v)、LEAN-MON split(拆出去的每一块 = Split4k.lean 的 spChunk)、
#     LEAN-CPU(CPU 一侧读回来的数对不对)。
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "$HERE/cosim_verdict.sh" || exit 1   # 退出码判定(失败 / 缺 PASS / 计数为 0 都非零退出)
ROOT="$(cd "$HERE/../.." && pwd)"
OUT=${OUT:-/tmp/lean_cosim}
mkdir -p "$OUT"
[ -f "$HOME/.elan/env" ] && . "$HOME/.elan/env"

if [ -z "${OPS:-}" ] && [ -z "${COMPILE_ONLY:-}" ]; then
  mkdir -p "$OUT/mvm_vectors"
  (cd "$ROOT/formal" && lake build i8ref) || exit 1
  cosim_gen "$OUT/mvm_vectors.log" "$ROOT/formal/.lake/build/bin/i8ref" mvm-vectors "$OUT/mvm_vectors" ${MVMSET:-0} ${TOUT:-16} || exit 1
  OPS="$OUT/mvm_vectors/mvm_ops.txt"
fi

SRC="${SRCROOT:-$ROOT/src}"
. "$ROOT/src/operator/tb_common/verilator_env.sh" || exit 1
ACCDIR="$SRC/operator"
ACC=$(find "$ACCDIR" -name '*.v' \
        ! -path '*/tb/*' ! -path '*test*' ! -path '*/ops/conv/*' \
        ! -name 'tb_*.v' ! -name 'aivado_acc_flat_?*.v' | sort)
TB="$ROOT/formal/cosim/tb_mvm_lean.v $ROOT/formal/cosim/lean_mcif_monitor.v $ROOT/formal/cosim/lean_dma_monitor.v $ROOT/formal/cosim/lean_i4dq_monitor.v $ROOT/formal/cosim/lean_xbar_monitor.v $ROOT/formal/cosim/lean_mvm_monitor.v $ROOT/formal/cosim/lean_softmax_monitor.v $ROOT/formal/cosim/lean_ln_monitor.v $ROOT/formal/cosim/lean_filter_monitor.v $ROOT/formal/cosim/lean_elem_monitor.v $ROOT/formal/cosim/lean_chpool_monitor.v $ROOT/formal/cosim/lean_axi_qram.v $ROOT/formal/cosim/lean_axi_check.v $ROOT/formal/cosim/lean_cpu_traffic.v ${FABRIC_SRCS:-} $ROOT/tb/tb_acc_csrdrop/stub_mmio_ctrl.v $ROOT/tb/common/axi4_ram_wide.v"
INCS="+incdir+$HERE +incdir+$ROOT/tb/common +incdir+$ACCDIR +incdir+$ACCDIR/common +incdir+$ACCDIR/ops/gemm +incdir+$ACCDIR/ops/conv +incdir+$ACCDIR/group/elem +incdir+$ACCDIR/group/matrix +incdir+$ACCDIR/ops/mx +incdir+$ACCDIR/ops/pool +incdir+$ACCDIR/common/04_Perip"
# 换档:TOUT=8 / TOUT=32(默认 16)。别的 run_*.sh 调过来时已经设好 TOUT_DEF / TAG,这里不再动。
TOUT=${TOUT:-16}
if [ "$TOUT" != 16 ] && [ -z "${TOUT_DEF+x}" ]; then
  case $TOUT in 8) TOUT_DEF="";; 32) TOUT_DEF="-DTOUT_T32";; *) echo "bad TOUT"; exit 1;; esac
  TAG="${TAG:-}_t$TOUT"
fi
# GEMM 宽装载(EXTRA_DEFS 里有 -DACC_GEMM_WT_RD512):平台 512 位读口那一段(axi_rd_2path + 两条只读的 DRAM 模型,板上是 HP2 / HP3)
#   和 matrix_mcif 读口 2 里的 4 KB 拆分器要的源文件;FABRIC_SRCS 已经带了拆分器时不重复加
case " ${EXTRA_DEFS:-} " in *" -DACC_GEMM_WT_RD512 "*)
  case " ${FABRIC_SRCS:-} " in *axi_rd_4kb_split.v*) ;; *) TB="$TB $ROOT/src/soc/axi_rd_4kb_split.v";; esac
  case " ${FABRIC_SRCS:-} " in *lean_axi_rd_shadow.v*) ;; *) TB="$TB $ROOT/formal/cosim/lean_axi_rd_shadow.v";; esac
  TB="$TB $ROOT/src/soc/axi_rd_2path.v";;
esac
# DRAM_DW=512:主 DMA 口和 DRAM 模型都换成 512 位(Tout 32 一行就是 512 位,看平台位宽本身的影响);默认 256 = 交付
DEFS="-DDRAM_WIDE -DDRAM_DW=${DRAM_DW:-256} ${TOUT_DEF--DTOUT_T16} -DDISABLE_CONV -DDISABLE_CONVINT8 -Ds_WT_BUF_LOG2BITS=${WTBITS:-17} -DLEAN_MVM_MON -DLEAN_MCIF_NO_4R ${EXTRA_DEFS:-}"
# NOCOMPILE=1:同一个 TAG 的仿真程序已经编好(同一批宏)时跳过编译,只换向量跑(扫很多个集合时用;源码改了就别带)
if [ -n "${NOCOMPILE:-}" ] && [ -x "$OUT/vl_mvm${TAG:-}/mvm" ]; then :; else
$VERILATOR $VL_COMMON -Wno-lint -Wno-style -Wno-WIDTH -Wno-CASEINCOMPLETE --unroll-count 512 \
  --top-module tb_mvm_lean -o mvm --Mdir "$OUT/vl_mvm${TAG:-}" $DEFS $INCS $TB $ACC \
  >"$OUT/mvm_compile.log" 2>&1 || { echo "=== compile errors ==="; grep -v -i warning "$OUT/mvm_compile.log" | head -40; exit 1; }
cosim_mvm_stamp "$ROOT" >"$OUT/vl_mvm${TAG:-}/.src_stamp"   # softmax / ln / chpool / elem / filter 据此判断能不能复用
fi
if [ -n "${COMPILE_ONLY:-}" ]; then
  [ -x "$OUT/vl_mvm${TAG:-}/mvm" ] || { echo "mvm simulator not built"; exit 1; }
  echo "mvm simulator built: $OUT/vl_mvm${TAG:-}/mvm"; exit 0
fi
# Lean 写的向量(和 OPS=<文件> 给的)用旧寄存器号:翻成 B4 的窗口 + 偏移 + CTRL(csr_legacy.py)
OPS=$(cosim_b4ops matrix "$OPS") || exit 1
# STALLS / SEEDS:停顿强度(0..127)和随机种子的列表,默认只跑不停顿的一组
# 集合 42 = Weight_Head 写成 0:起跑检查拦下(gemm_csr 的 start_ok_i),判据换成「每个 op 都被拒绝、输出区一个字都没写」
RF=""; case "${MVMSET:-0}" in 42|46) RF="+refuse=1";; esac   # 46 = 一批的 B 装不进 WT BUF(改进清单 §23)
ALLOK=1; NRUN=0
for st in ${STALLS:-0}; do
  for sd in ${SEEDS:-1}; do
    NRUN=$((NRUN+1))
    R=$("$OUT/vl_mvm${TAG:-}/mvm" ${PLUS:-} $RF +ops="$OPS" +stall=$st +seed=$sd +guard=1 | grep -E "LEAN-COSIM|MISMATCH|lean_mvm|LEAN-MON|LEAN-AXI|LEAN-QRAM|LEAN-CPU|usage|cannot")
    if [ -n "${VERBOSE:-}" ]; then echo "$R"; elif [ "${STALLS:-0}" = "0" ]; then echo "$R" | grep -v "LEAN-MON mcif\|LEAN-MON xbar\|LEAN-MON dma"; else
      echo "stall=$st seed=$sd: $(echo "$R" | grep -E "lean_mvm: [0-9]+ ops" | sed 's/lean_mvm: //') | $(echo "$R" | grep -E "LEAN-MON mvm: C=" | sed 's/LEAN-MON mvm: //') | $(echo "$R" | grep -E "LEAN-MON mvm: (PASS|FAIL)" | sed 's/LEAN-MON mvm: /monitor /') | $(echo "$R" | grep -E "LEAN-COSIM" | sed 's/LEAN-COSIM mvm: /numeric /')"
      echo "$R" | grep -E "LEAN-MON mvm (A1|Q1|B4)|violations" | grep -v "A1=0 A2=0 A3=0 A4=0 Q1=0 B1=0 B3=0 B4=0" | head -4
    fi
    echo "$R" | grep -q "LEAN-COSIM mvm: PASS" || ALLOK=0
    cosim_ops_ok "$R" || ALLOK=0
    if echo "$R" | grep -q "LEAN-MON arb .*FAIL"; then ALLOK=0; echo "$R" | grep -B1 "LEAN-MON arb .*FAIL" | cut -c1-400 | head -4; fi
    if echo "$R" | grep -q "LEAN-MON xbar .*FAIL"; then ALLOK=0; echo "$R" | grep -B1 "LEAN-MON xbar .*FAIL" | cut -c1-460 | head -4; fi
    [ -n "${XBAR:-}" ] && echo "$R" | grep "LEAN-MON xbar" | grep -v ": PASS$" | sed 's/tb_[a-z_]*\.//' | cut -c1-460
    if echo "$R" | grep -q "LEAN-MON mcif[rw] .*FAIL"; then ALLOK=0; echo "$R" | grep -B1 "LEAN-MON mcif[rw] .*FAIL" | cut -c1-400 | head -6; fi
    if echo "$R" | grep -q "LEAN-MON i4dq .*FAIL"; then ALLOK=0; echo "$R" | grep "LEAN-MON i4dq" | sed 's/tb_[a-z_]*\.//' | cut -c1-300 | head -6; fi
    if echo "$R" | grep -q "LEAN-MON dma .*FAIL"; then ALLOK=0; echo "$R" | grep "LEAN-MON dma" | grep -v ": PASS$" | sed 's/tb_[a-z_]*\.//' | cut -c1-300 | head -8; fi
    [ "${STALLS:-0}" = "0" ] && echo "$R" | grep -q "LEAN-MON dma" && echo "LEAN-MON dma: $(echo "$R" | grep -c 'LEAN-MON dma .*: PASS$') DMA address loops PASS (common_dma_nest vs DmaNest.lean)"
    [ -n "${DMA:-}" ] && echo "$R" | grep "LEAN-MON dma" | sed 's/tb_[a-z_]*\.//' | cut -c1-300
    [ -n "${MCIF:-}" ] && echo "$R" | grep "LEAN-MON mcif" | grep -v ": PASS$" | sed 's/tb_[a-z_]*\.//' | cut -c1-360
    if [ -n "$RF" ]; then
      # 拒绝模式:引擎一次都不该起跑 —— 监视器只在起跑过时出判据行,所以这里要求它没有出现
      if echo "$R" | grep -q "LEAN-MON mvm: starts="; then ALLOK=0; echo "$R" | grep "LEAN-MON mvm: starts="; fi
    else
      echo "$R" | grep -q "LEAN-MON mvm: PASS" || ALLOK=0
    fi
    if echo "$R" | grep -q "LEAN-MON mvm-sched: FAIL"; then ALLOK=0; echo "$R" | grep "LEAN-MON mvm C[12] \|mvm-sched" | head -4; fi
  done
done
if [ "$NRUN" -gt 1 ]; then
  [ "$ALLOK" = 1 ] && echo "LEAN-COSIM mvm matrix: PASS ($NRUN runs)" || echo "LEAN-COSIM mvm matrix: FAIL ($NRUN runs)"
fi
cosim_finish mvm
