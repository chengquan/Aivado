#!/bin/bash
# run_dw_engine.sh -- 整层 depthwise 对拍(行为级内存,不接 AXI)
#   iverilog -> Verilator(与全 SoC 层 tb/tb_soc_* 统一用同一个仿真器)
#   WIN=输入宽 HOUT=输出高 S=步长 PX=横向padding BOFF=base 偏移(推离 4KB 边界)
set -u
_HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"   # 先取绝对路径:下面 cd 走了就找不着了
cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." || exit 1
. "$_HERE/../../../tb_common/verilator_env.sh" || exit 1
OUT=${OUT:-/tmp/dweng}; mkdir -p "$OUT"
WIN=${WIN:-8}; HOUT=${HOUT:-6}; S=${S:-1}; PX=${PX:-0}; BOFF=${BOFF:-0}; STALL=${STALL:-0}; PF=${PF:-5}; RLAT=${RLAT:-60}; NG=${NG:-1}; PY=${PY:-0}; HCUT=${HCUT:-0}; STREAM=${STREAM:-0}
TAG=${TAG:-w${WIN}h${HOUT}s${S}p${PX}b${BOFF}y${PY}c${HCUT}s${STREAM}}
$VERILATOR $VL_COMMON --top-module tb_dw_engine -o "e_$TAG" --Mdir "$OUT/$TAG" \
  $VL_INCS \
  -DTB_WIN=$WIN -DTB_HOUT=$HOUT -DTB_S=$S -DTB_PX=$PX -DTB_BOFF=$BOFF -DTB_STALL=$STALL -DDW_PF_AHEAD=$PF -DTB_RLAT=$RLAT -DTB_NG=$NG -DTB_PY=$PY -DTB_HCUT=$HCUT -DTB_STREAM=$STREAM \
  operator/ops/dw/tb/tb_dw_engine.v \
  operator/ops/dw/dw_engine.v \
  operator/ops/dw/dw_mac_array.v \
  operator/common/core/common_core_requant.v 2>"$OUT/c_$TAG.err"
if [ $? -ne 0 ]; then echo "=== compile errors ==="; grep -E '^%Error' "$OUT/c_$TAG.err" | head -20; exit 1; fi
SIMOUT=$("$OUT/$TAG/e_$TAG" 2>&1)
printf '%s\n' "$SIMOUT" | grep -iE 'ERR|PASS|FAIL|TIMEOUT|VIOLATION|tb_dwe' | head -14
# 退出码 = 判据行在不在(不能拿 `… | grep | head` 的退出码当判据:那是 head 的,失败也是 0;见 formal/cosim/cosim_verdict.sh 的规矩)
printf '%s\n' "$SIMOUT" | grep -qaF "DW ENGINE PASS"
