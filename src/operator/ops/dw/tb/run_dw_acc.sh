#!/bin/bash
# run_dw_acc.sh -- dw_shell 端到端(AXI-Lite 配置 + 真 AXI 数据 + dram128)
#   Verilator;dram128.v 用【仓库内】那份($VL_DRAM128,见 tb_common/verilator_env.sh),
#   不依赖开发机上的路径
set -u
_HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"   # 先取绝对路径:下面 cd 走了就找不着了
cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." || exit 1
. "$_HERE/../../../tb_common/verilator_env.sh" || exit 1
OUT=${OUT:-/tmp/dwacc}; mkdir -p "$OUT"
WIN=${WIN:-8}; HOUT=${HOUT:-6}; ST=${ST:-1}; PX=${PX:-0}; BOFF=${BOFF:-0}; PY=${PY:-0}
TIER=${TIER:-'-DTOUT_T32 -DCI8_TIN_T32 -DTIN_T32 -DCI8_NARROW_ACC -DDRAM_WIDE -DTS_WIDE'}
$VERILATOR $VL_COMMON --top-module tb_dw_acc -o a --Mdir "$OUT" \
  $VL_INCS \
  $TIER -DTB_WIN=$WIN -DTB_BOFF=$BOFF -DTB_HOUT=$HOUT -DTB_S=$ST -DTB_PX=$PX -DTB_PY=$PY \
  operator/ops/dw/tb/tb_dw_acc.v \
  operator/ops/dw/dw_shell.v \
  operator/ops/dw/dw_csr.v \
  operator/ops/dw/dw_engine.v \
  operator/ops/dw/dw_mac_array.v \
  operator/common/core/common_core_requant.v \
  operator/common/mcif/mcif_rd_1r.v \
  operator/common/mcif/mcif_wr_1w.v \
  operator/common/misc/common_misc_hs_fifo.v \
  operator/common/misc/common_misc_fifo_dff.v \
  "$VL_DRAM128" 2>"$OUT/c.err"
if [ $? -ne 0 ]; then echo "=== compile errors ==="; grep -E '^%Error' "$OUT/c.err" | head -20; exit 1; fi
SIMOUT=$("$OUT/a" 2>&1)
printf '%s\n' "$SIMOUT" | grep -iE 'ERR|PASS|FAIL|TIMEOUT|tb_dwacc' | head -14
# 退出码 = 判据行在不在(不能拿 `… | grep | head` 的退出码当判据:那是 head 的,失败也是 0;见 formal/cosim/cosim_verdict.sh 的规矩)
printf '%s\n' "$SIMOUT" | grep -qaF "DEPTHWISE_ACC PASS"
