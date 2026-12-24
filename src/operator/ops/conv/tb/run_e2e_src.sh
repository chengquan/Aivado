#!/bin/bash
# run_e2e_src.sh —— 卷积 INT8 档(逐通道重量化)的端到端仿真:tb_convint8_pc + 行为级 DRAM(tb/tb_convint8/dram128.v),
#   可综合的 RTL 全部取自 src/operator/ops/conv(tb/ 除外)。
set -u
_HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"   # 先取绝对路径:下面 cd 走了就找不着了
cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." || exit 1
. "$_HERE/../../../tb_common/verilator_env.sh" || exit 1
# dram128.v 改用仓库内 tb/tb_convint8/dram128.v($VL_DRAM128),两份逐字节相同
OUT=${OUT:-/tmp/ci8pc}
mkdir -p "$OUT"
CI8=operator/ops/conv

# ops/conv 下全部 .v,排掉 build/(旧的平铺顶层副本)和 tb/(台另行给)。
SRCS=""
for f in $(find $CI8 -name '*.v' | grep -v '/build/' | grep -v '/tb/'); do
  SRCS="$SRCS $f"
done
# fp is the FP16 arithmetic library. convint8 instantiates three of its primitives on paths
# INT8 never activates, and iverilog rejects the real sources (indefinite-width concatenations that
# Vivado accepts as an extension), so the sim uses zero-valued stubs with identical ports.
SRCS="$SRCS $CI8/tb/fp16_stubs_for_int8_sim.v"

YDIRS=""
# soc:权重宽读口(conv_shell 的 WT_RD_DW > 激活宽)用的 4 KB 拆分器 axi_rd_4kb_split_mo 在 src/soc
for d in operator/common/mcif operator/common/dma operator/common/misc operator/common/axi operator/common/core soc; do
  [ -d "$d" ] && YDIRS="$YDIRS -y $d"
done
INCS="+incdir+$CI8 +incdir+operator/common +incdir+operator/group/elem +incdir+operator/group/matrix +incdir+operator/ops/mx +incdir+operator/ops/pool"

# TIER selects the array tier. The board runs Tout=32 with the narrow INT8 AXI, so reproducing a
# board-only failure needs:
#   TIER='-DTOUT_T32 -DCI8_TIN_T32 -DTIN_T32 -DCI8_NARROW_ACC'
$VERILATOR $VL_COMMON --top-module tb_convint8_pc -o e2e --Mdir "$OUT/vl" $INCS ${TIER:-} \
  "$CI8/tb/tb_convint8_pc.v" "$VL_DRAM128" \
  $SRCS $YDIRS +libext+.v 2>"$OUT/compile.err"
CE=$?
if [ $CE -ne 0 ]; then
  echo "=== compile errors ==="; grep -viE 'warning' "$OUT/compile.err" | head -25; exit 1
fi
echo "=== compiled, running ==="
SIMOUT=$("$OUT/vl/e2e" ${PLUS:-} 2>&1)   # PLUS:额外运行参数(例:+rerr_beat=N +expect_berr=1 注入一次读错误)
# 逐行的 [ERR] 最多印 40 行;判据行(===== / #####)不受这个限制,永远印出来 —— 若整串 head -40,
#   反向对照(TB_EXPECT_SCALE_ERR:输出本来就该错)四趟的 [ERR] 会把判据行挤出前 40 行,看起来像台没有判据
printf '%s\n' "$SIMOUT" | grep -iE 'PASS|FAIL|TIMEOUT|done @|ERR' | grep -vE '=====|#####' | head -40
printf '%s\n' "$SIMOUT" | grep -aE '=====|#####'
# 退出码 = 判据行在不在(不能以 `… | grep | head` 结尾:那样退出码是 head 的,失败也是 0;见 formal/cosim/cosim_verdict.sh 的规矩)
printf '%s\n' "$SIMOUT" | grep -qaF "端到端 PASS"
