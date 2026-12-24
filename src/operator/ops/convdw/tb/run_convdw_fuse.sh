#!/bin/bash
# run_convdw_fuse.sh -- 级联 tb:fuse_en=1,conv 1x1 的输出【不落 DRAM】直接流给 depthwise。
#   判据:dw 的输出逐字节 == 金标准 depthwise(conv 的 gold) —— 算术逐位不变,只改顺序,
#   这一点已由 models/fuse_ref.py 离线证明,这里是在 RTL 上兑现它。
#   conv 配成 1x1(TB_KX/TB_KY=1)、单通道组(CHIN=CHOUT=32),对应 MobileNetV2 的扩张 pw -> dw。
#
#   iverilog -> Verilator(与全 SoC 层 tb/tb_soc_* 统一);
#     dram128.v 用【仓库内】tb/tb_convint8/dram128.v(不依赖开发机路径)。
set -u
_HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"   # 先取绝对路径:下面 cd 走了就找不着了
cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." || exit 1
. "$_HERE/../../../tb_common/verilator_env.sh" || exit 1
CI8=operator/ops/conv
OUT=${OUT:-/tmp/convdw_fuse}; mkdir -p "$OUT"
SRCS="operator/ops/convdw/convdw_shell.v operator/ops/convdw/tb/axi_rlat_shim.v"
for f in $(find $CI8 operator/ops/dw -name '*.v' | grep -v '/build/' | grep -v '/tb/'); do
  case "$(basename "$f")" in
    conv_shell.v|dw_shell.v) continue;;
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
# conv 形状:1x1、8x8、CHIN=CHOUT=32(一个通道组);dw 在 tb 里固定 3x3 s1 p1
SHAPE=${SHAPE:-'-DTB_KX=1 -DTB_KY=1 -DTB_WIN=8 -DTB_HIN=8 -DTB_CHIN=32 -DTB_CHOUT=32'}
$VERILATOR $VL_COMMON --top-module tb_convdw_fuse -o fuse --Mdir "$OUT" $INCS $TIER $SHAPE \
  operator/ops/convdw/tb/tb_convdw_fuse.v "$VL_DRAM128" \
  $SRCS $YDIRS +libext+.v 2>"$OUT/c.err"
if [ $? -ne 0 ]; then echo "=== COMPILE ERRORS ==="; grep -E '^%Error' "$OUT/c.err" | head -25; exit 1; fi
SIMOUT=$("$OUT/fuse" 2>&1)
printf '%s\n' "$SIMOUT" | grep -iE 'CONVDW|FUSE|PASS|FAIL|TIMEOUT|done @|=====|#####|hist' | head -60
# 退出码 = 判据行在不在(不能以 `… | grep | head` 结尾:那样退出码是 head 的,失败也是 0;见 formal/cosim/cosim_verdict.sh 的规矩)
# 判据和 run_all.sh 一样:第一条 "PASS ( / FAIL ( / TIMEOUT" 行是 PASS。期望 TIMEOUT 的那一档(反证)这里会非零退出,run_all.sh 不看本脚本的退出码。
printf '%s\n' "$SIMOUT" | grep -aE 'PASS \(|FAIL \(|TIMEOUT' | head -1 | grep -q 'PASS'
