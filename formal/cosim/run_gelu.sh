#!/bin/bash
# run_gelu.sh —— 矩阵乘输出侧的 GELU 单元 gemm_gelu 对 Lean 模型(AivadoFormal/Gelu.lean):
#   Lean 生成全部 65536 个输入的期望值和一批随机的拍(带 bias、两个开关)→ Verilator 跑 gemm_gelu(16 路)和仓库自己的组合参考模型 → 逐位比。
#   两种流水各编一次:默认 5 级、-DGELU_PIPE7 7 级(交付的 LLM bit 带这个宏)。
#       bash formal/cosim/run_gelu.sh [随机的拍数,默认 20000]
#   环境变量:GAPS(in_vld 不给的概率 /128 的列表,默认 "0 40 100")、SEEDS(默认 "1")、
#     VECDIR=<目录>(不重新生成向量)、SRCROOT=<另一份 src>(反向对照用)、TAG
#   每组一行;最后一行 LEAN-COSIM gelu matrix: PASS / FAIL。生成向量时另有一行 LEAN-COSIM gelu-props(全部输入上数的几条性质)。
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "$HERE/cosim_verdict.sh" || exit 1   # 退出码判定(失败 / 缺 PASS / 计数为 0 都非零退出)
ROOT="$(cd "$HERE/../.." && pwd)"
OUT=${OUT:-/tmp/lean_cosim}
N=${1:-20000}
mkdir -p "$OUT"
[ -f "$HOME/.elan/env" ] && . "$HOME/.elan/env"
rc=0
if [ -z "${VECDIR:-}" ]; then
  VECDIR="$OUT/gelu_vectors"
  mkdir -p "$VECDIR"
  (cd "$ROOT/formal" && lake build i8ref) || exit 1
  cosim_gen "$OUT/gelu_vectors.log" "$ROOT/formal/.lake/build/bin/i8ref" gelu-vectors "$VECDIR" "$N" || rc=1
fi
cd "${SRCROOT:-$ROOT/src}" || exit 1
. "$ROOT/src/operator/tb_common/verilator_env.sh" || exit 1
FP=operator/common/fp
SRCS="operator/ops/gemm/gemm_gelu.v $(ls $FP/*.v | sort) $(find $FP/shared -name '*.v' | sort)"
n=0
for pipe in 5 7; do
  D=""; [ $pipe = 7 ] && D="-DGELU_PIPE7"
  BIN="$OUT/vl_gelu_p${pipe}${TAG:-}"
  $VERILATOR $VL_COMMON +incdir+operator/common +incdir+operator/group/matrix +incdir+operator/ops/mx $D --top-module tb_gelu_lean -o gelu --Mdir "$BIN" \
    "$HERE/tb_gelu_lean.v" $SRCS >"$OUT/gelu_compile_p$pipe.log" 2>&1 || { echo "=== compile errors ==="; grep -v -i warning "$OUT/gelu_compile_p$pipe.log" | head -30; exit 1; }
  for g in ${GAPS:-0 40 100}; do for sd in ${SEEDS:-1}; do
    n=$((n+1))
    "$BIN/gelu" +vecdir="$VECDIR" +gap=$g +seed=$sd > "$OUT/gelu_run.log" 2>&1
    grep -q "LEAN-COSIM gelu: PASS" "$OUT/gelu_run.log" || rc=1
    echo "流水 $pipe 级 gap=$g seed=$sd: $(grep -E "^lean_gelu" "$OUT/gelu_run.log" | sed 's/lean_gelu: //') -> $(grep -oE "LEAN-COSIM gelu: (PASS|FAIL)" "$OUT/gelu_run.log" | sed 's/LEAN-COSIM gelu: //')"
    grep -E "MISMATCH|usage|cannot" "$OUT/gelu_run.log" | head -${MAXSHOW:-6}
  done; done
done
[ "$n" -gt 0 ] || rc=1   # 一组都没跑也算失败
[ $rc = 0 ] && echo "LEAN-COSIM gelu matrix: PASS ($n runs)" || echo "LEAN-COSIM gelu matrix: FAIL ($n runs)"
exit $rc
