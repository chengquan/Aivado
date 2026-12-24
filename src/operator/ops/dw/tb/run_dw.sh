#!/bin/bash
# run_dw.sh -- depthwise MAC 阵列逐位对拍。全部源自 src/(单一真相源)。
#   用法: bash src/operator/ops/dw/tb/run_dw.sh
#   旋钮: LANES=128 K=3 VEC=800 bash .../run_dw.sh
#   iverilog -> Verilator(与全 SoC 层 tb/tb_soc_* 统一用同一个仿真器)
set -u
_HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"   # 先取绝对路径:下面 cd 走了就找不着了
cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." || exit 1
. "$_HERE/../../../tb_common/verilator_env.sh" || exit 1
OUT=${OUT:-/tmp/dwmac}; mkdir -p "$OUT"
LANES=${LANES:-64}; K=${K:-3}; VEC=${VEC:-400}
D="-DTB_DW_LANES=$LANES -DTB_DW_K=$K -DTB_DW_VEC=$VEC"
$VERILATOR $VL_COMMON --top-module tb_dw_mac_array -o dw --Mdir "$OUT" \
  +incdir+operator/ops/conv +incdir+operator/common +incdir+operator/top \
  ${TIER:-} $D \
  operator/ops/dw/tb/tb_dw_mac_array.v \
  operator/ops/dw/dw_mac_array.v \
  operator/common/core/common_core_requant.v 2>"$OUT/c.err"
if [ $? -ne 0 ]; then echo "=== compile errors ==="; grep -E '^%Error' "$OUT/c.err" | head -20; exit 1; fi
SIMOUT=$("$OUT/dw" 2>&1)
printf '%s\n' "$SIMOUT" | grep -iE 'ERR|PASS|FAIL|TIMEOUT|tb_dw' | head -20
# 退出码 = 判据行在不在(不能拿 `… | grep | head` 的退出码当判据:那是 head 的,失败也是 0;见 formal/cosim/cosim_verdict.sh 的规矩)
printf '%s\n' "$SIMOUT" | grep -qaF "DEPTHWISE MAC ARRAY PASS"
