#!/bin/bash
# run_convdw_elab.sh -- 只做【详细编译/elaborate】校验 convdw_shell(融合壳)。
#   派生分四步、每步都要过这一关:编译过就说明端口/位宽/合流接线没有静默错。
#   文件表照 ops/conv/tb/run_e2e_src.sh 的做法:排 build/ 与 tb/,
#   FP16 原语用零值 stub,.sv(ECC/sysmemctrl)也排掉 —— 都是 INT8 路不激活的件。
#
#   iverilog -> Verilator(与全 SoC 层 tb/tb_soc_* 统一)。
#     「只编译不跑」在 Verilator 里就是 --lint-only,比产可执行快得多,语义也更贴切。
set -u
_HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"   # 先取绝对路径:下面 cd 走了就找不着了
cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." || exit 1
. "$_HERE/../../../tb_common/verilator_env.sh" || exit 1
CI8=operator/ops/conv
OUT=${OUT:-/tmp/convdw}; mkdir -p "$OUT"
SRCS="operator/ops/convdw/convdw_shell.v"
for f in $(find $CI8 operator/ops/dw -name '*.v' | grep -v '/build/' | grep -v '/tb/'); do
  case "$(basename "$f")" in
    conv_shell.v|dw_shell.v) continue;;   # 两个独立算子壳:融合壳替换它们,同时编会重名
  esac
  SRCS="$SRCS $f"
done
SRCS="$SRCS $CI8/tb/fp16_stubs_for_int8_sim.v"
YDIRS=""
for d in operator/common/mcif operator/common/dma operator/common/misc operator/common/axi operator/common/core operator/ops/pool; do
  [ -d "$d" ] && YDIRS="$YDIRS -y $d"
done
INCS="+incdir+$CI8 +incdir+operator/common +incdir+operator/group/elem +incdir+operator/group/matrix +incdir+operator/ops/mx +incdir+operator/ops/pool"
TIER=${TIER:-'-DTOUT_T32 -DCI8_TIN_T32 -DTIN_T32 -DCI8_NARROW_ACC -DDRAM_WIDE -DTS_WIDE -DI8_PC_GRP_FROM_DAT -DI8_PC_PARAM_INTERLOCK -DI8_DAT_ADDR'}
$VERILATOR --lint-only -Wno-fatal --top-module convdw_shell $INCS $TIER $SRCS $YDIRS +libext+.v 2>"$OUT/c.err"
if [ $? -ne 0 ]; then echo "=== COMPILE ERRORS ==="; grep -E '^%Error' "$OUT/c.err" | head -25; exit 1; fi
W=$(grep -cE '^%Warning' "$OUT/c.err" || true)
grep -E '^%Warning' "$OUT/c.err" | head -8
# 退出码:走到这里就是 elaborate 通过(编译失败在上面已经 exit 1);判据行放最后,退出码不再是 head 的
echo "===== convdw_shell ELABORATE PASS (warnings=$W) ====="
