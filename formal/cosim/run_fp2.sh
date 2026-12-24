#!/bin/bash
# run_fp2.sh —— 浮点库第二批对拍:Lean 生成向量和期望值 → Verilator 跑 common/fp 根目录的两输入模块、格式转换、
#   比较器、e^x 近似、平方根倒数(ops/ln/stage1/ln_fp20_recip_sqrt.v),和第六个子库 FPCINT_mac(共 19 个实例)→ 逐拍比。
#   在 WSL / Linux 里跑(要 Lean 工具链和 Verilator >= 5):
#       bash formal/cosim/run_fp2.sh [每个配置的随机向量个数,默认 20000]
#   判据行:LEAN-COSIM fp2: PASS
#   四个单输入模块(FP16→FP20、FP20→FP16、e^x、平方根倒数)不管这个个数,总是把全部输入都跑一遍。
#   VECDIR=<目录> 时不重新生成向量,直接用那个目录里的(反向对照:改掉一行期望值,应当报 FAIL)。
#   生成向量时还会打印:每个配置的覆盖情况;e^x 近似离真值的最大相对误差(浮点数量的,不是证明)。
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "$HERE/cosim_verdict.sh" || exit 1   # 退出码判定(失败 / 缺 PASS / 计数为 0 都非零退出)
ROOT="$(cd "$HERE/../.." && pwd)"
OUT=${OUT:-/tmp/lean_cosim}
N=${1:-20000}
mkdir -p "$OUT"
[ -f "$HOME/.elan/env" ] && . "$HOME/.elan/env"

if [ -z "${VECDIR:-}" ]; then
  VECDIR="$OUT/fp2_vectors"
  mkdir -p "$VECDIR"
  (cd "$ROOT/formal" && lake build i8ref) || exit 1
  cosim_gen "$OUT/fp2_vectors.log" "$ROOT/formal/.lake/build/bin/i8ref" fp2-vectors "$VECDIR" "$N" || exit 1
fi

# SRCROOT=<另一份 src 目录>:拿改过的 RTL 拷贝来跑(反向对照用),默认是仓库里的 src
cd "${SRCROOT:-$ROOT/src}" || exit 1
. "$ROOT/src/operator/tb_common/verilator_env.sh" || exit 1
FP=operator/common/fp
# 根目录的 8 个文件 + shared(比较单元、前导零计数、加法器)+ FPCINT_mac
SRCS="$(ls $FP/*.v | sort) $(find $FP/shared $FP/FPCINT_mac -name '*.v' | sort) operator/ops/ln/stage1/ln_fp20_recip_sqrt.v"
$VERILATOR $VL_COMMON +incdir+operator/common +incdir+operator/group/matrix +incdir+operator/ops/mx ${TIER:-} --top-module tb_fp2_lean -o fp2 --Mdir "$OUT/vl_fp2" \
  "$ROOT/formal/cosim/tb_fp2_lean.v" $SRCS \
  >"$OUT/fp2_compile.log" 2>&1 || { echo "=== compile errors ==="; grep -v -i warning "$OUT/fp2_compile.log" | head -30; exit 1; }
R=$("$OUT/vl_fp2/fp2" +vecdir="$VECDIR" | grep -E "LEAN-COSIM|MISMATCH|lean_fp2|usage|cannot")
echo "$R"
# 退出码 = PASS 判据行在不在(不用 grep 判据行前缀的退出码:FAIL 行也会被匹配到)
echo "$R" | grep -q "LEAN-COSIM fp2: PASS"
