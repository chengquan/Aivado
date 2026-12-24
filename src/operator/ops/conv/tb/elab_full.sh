#!/bin/bash
# elab_full.sh —— conv_top 整棵树的 Verilator 展开检查(--lint-only),两档各一遍。
#   源:ops/conv 下全部 .v(tb/ 除外)+ 浮点库 fp(模块名带 _comb 后缀,与文件名对不上,只能显式给);
#   common 下其余目录用 -y 当库(文件名 == 模块名的通用件)。
#   PREC=FP16_INT4 bash elab_full.sh 查 FP 档,不给查 INT8 档。
_HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"   # 先取绝对路径:下面 cd 走了就找不着了
cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." || exit 1
. "$_HERE/../../../tb_common/verilator_env.sh" || exit 1
OUTERR=${OUTERR:-/tmp/ci8pc_elab.err}
CI8=operator/ops/conv
SRCS=""
# 排 build/:里面有冻结的旧 aivado_acc_flat_pc.v(同名 module + 缺 POOL_defines),
#   全仓库其它脚本都排它。排 tb/:tb 自己另行指定。
for f in $(find $CI8 -name '*.v' | grep -v '/build/' | grep -v '/tb/'); do
  SRCS="$SRCS $f"
done

# FP primitives have module name != filename (_comb suffix) -> pass explicitly
for f in $(find operator/common/fp -name '*.v'); do SRCS="$SRCS $f"; done

# common util dirs as libraries
YDIRS=""
for d in $(find operator/common -type d); do YDIRS="$YDIRS -y $d"; done

$VERILATOR --lint-only -Wno-fatal \
  +incdir+$CI8 +incdir+operator/common +incdir+operator/common/misc \
  -GPREC="\"${PREC:-INT8}\"" \
  $SRCS $YDIRS +libext+.v --top-module conv_top 2>$OUTERR
echo "EXIT=$?"
echo "=== error summary (unique, TOP_defines/warning filtered) ==="
grep -E '^%Error' "$OUTERR" | sort | uniq -c | sort -rn | head -40
