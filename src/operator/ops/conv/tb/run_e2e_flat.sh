#!/bin/bash
# run_e2e_flat.sh —— INT8 卷积的系统级仿真:被测的是 CNN bit 用的生成顶层 aivado_acc_flat_pc.v(不是单独的 conv_shell),
#   tb_convint8_pc 的 TB_FLAT_TOP 档:CSR 从 csr_* 写(控制窗口 1)、激活 / 输出 / 参数经 dma_* 进行为级 DRAM;
#   配 WT512=1 时再开 ACC_CONV_WT_RD512 + TB_WT_RD512:权重走平铺顶层的 dmax_* → axi_rd_2path(板级顶层同一个模块)
#   → 两条 256 位读路(行为级从机,读同一块 DRAM)。判据同 run_e2e_src.sh(tb 的「端到端 PASS」),外加 [WTRD] 读口检查。
#       WT512=1 TIER='…' bash src/operator/ops/conv/tb/run_e2e_flat.sh
#   环境变量:TIER(档位宏,默认交付的 64×32 CNN bit)、WT512(1 = 512 位权重口)、EXTRA(追加编译宏,如 -DTB_WT_BASE_REG=… -DTB_EXPECT_REFUSE)、
#            PLUS(运行参数,如 +lean_stall=60 +wt_lat=20 +wt_rerr_beat=5 +expect_berr=1)、OUT(输出目录)。
#   宏集照 fpga/zcu102_psddr/build_cnn_pso_p64.tcl(平铺顶层要的 DISABLE_* / POOL_T32 / DRAM_WIDE / TS_WIDE 也给上)。
set -u
_HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$_HERE/../../../.." || exit 1            # → src
. "$_HERE/../../../tb_common/verilator_env.sh" || exit 1
OUT=${OUT:-/tmp/ci8flat}
mkdir -p "$OUT"
TIER=${TIER:--DTOUT_T32 -DCI8_TIN_T64 -DTIN_T64 -DCI8_ARR_TIN=64 -DCI8_ARR_TOUT=32 -DCI8_NARROW_ACC -DI8_PC_GRP_FROM_DAT -DI8_PC_PARAM_INTERLOCK -DI8_DAT_ADDR -DSPLIT_POW2_SHIFT -DWT_BUF_LOG2_OVR=23}
PLAT="-DDRAM_WIDE -DTS_WIDE -DPOOL_T32 -DDISABLE_CONV -DDISABLE_ELEM -DDISABLE_MATRIX -DDISABLE_DEPTHWISE"
W=""; [ "${WT512:-0}" = "1" ] && W="-DACC_CONV_WT_RD512 -DTB_WT_RD512"
# src/operator 下全部 RTL(tb/ 和 build/ 除外);三份同名的平铺顶层只留生成的 _pc 那份
SRCS=$(find operator -name '*.v' -o -name '*.sv' | grep -v '/tb/' | grep -v '/build/' | grep -vE '/aivado_acc_flat(_fuse)?[.]v$' | LC_ALL=C sort)
INCS=""
for d in operator/common operator/common/fmt operator/group/elem operator/group/matrix operator/ops/conv operator/ops/mx operator/ops/pool soc; do INCS="$INCS +incdir+$d"; done
$VERILATOR $VL_COMMON -Wno-WIDTH -Wno-lint -Wno-style -Wno-CASEINCOMPLETE --unroll-count 512 --top-module tb_convint8_pc -o e2e --Mdir "$OUT/vl" \
  $INCS $TIER $PLAT $W -DTB_FLAT_TOP ${EXTRA:-} \
  operator/ops/conv/tb/tb_convint8_pc.v "$VL_DRAM128" soc/axi_rd_2path.v soc/axi_rd_4kb_split_mo.v $SRCS 2>"$OUT/compile.err"
CE=$?
if [ $CE -ne 0 ]; then
  echo "=== compile errors ==="; grep -viE 'warning' "$OUT/compile.err" | head -25; exit 1
fi
SIMOUT=$("$OUT/vl/e2e" ${PLUS:-} 2>&1)
printf '%s\n' "$SIMOUT" > "$OUT/run.log"
printf '%s\n' "$SIMOUT" | grep -aE '\[WTRATE\]|\[OPCYC\]|\[RD2P\]|\[WTRD|berr runs|TIMEOUT' | head -20
printf '%s\n' "$SIMOUT" | grep -aE '=====|#####'
printf '%s\n' "$SIMOUT" | grep -qaF "端到端 PASS"
