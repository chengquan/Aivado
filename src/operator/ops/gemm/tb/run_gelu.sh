#!/bin/bash
# run_gelu.sh -- gemm_gelu(流水版)对拍 gemm_gelu_comb(纯组合版)。判据是独立的参考实现,不是和某个旧版本比。
#   流水错一拍在板上表现为 token 全错、很难定位,所以改流水级之前先跑这个台。
#
#   用法(WSL):
#     bash src/operator/ops/gemm/tb/run_gelu.sh          # 现行 5 级
#     LAT=7 DEFS=-DGELU_PIPE7 bash .../run_gelu.sh                  # 7 级
#     LAT=4 bash .../run_gelu.sh                                    # 负对照:期望延迟写错一拍,必须 FAIL
#   旋钮:LAT(期望流水延迟,默认 5)/ VEC(向量数,默认 2000)/ TOUT(lane 数,默认 16)
set -u
_HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"   # 先取绝对路径:下面 cd 走了就找不着了
cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." || exit 1
. "$_HERE/../../../tb_common/verilator_env.sh" || exit 1
OUT=${OUT:-/tmp/gelu}; mkdir -p "$OUT"
LAT=${LAT:-5}; VEC=${VEC:-2000}; TOUT=${TOUT:-16}; DEFS=${DEFS:-}
$VERILATOR $VL_COMMON --top-module tb_gelu -o gelu --Mdir "$OUT" \
  +incdir+operator/common +incdir+operator/top +incdir+operator/group/matrix +incdir+operator/ops/mx \
  -DTB_LAT=$LAT -DTB_VEC=$VEC -DTB_TOUT=$TOUT $DEFS \
  operator/ops/gemm/tb/tb_gelu.v \
  operator/ops/gemm/gemm_gelu.v \
  operator/common/fp/common_fp_appx_fp16multfp16_out_fp16.v \
  operator/common/fp/common_fp_appx_fp16addfp16_out_fp16.v 2>"$OUT/c.err"
if [ $? -ne 0 ]; then echo "=== COMPILE ERRORS ==="; grep -E '^%Error' "$OUT/c.err" | head -20; exit 1; fi
SIMOUT=$("$OUT/gelu" 2>&1)
printf '%s\n' "$SIMOUT" | grep -iE 'tb_gelu|GELU (PASS|FAIL|TIMEOUT)|MISMATCH' | head -20
# 退出码 = 判据行在不在(不能拿 `… | grep | head` 的退出码当判据:那是 head 的,失败也是 0;见 formal/cosim/cosim_verdict.sh 的规矩)
printf '%s\n' "$SIMOUT" | grep -qaF "GELU PASS"
