#!/bin/bash
# run_requant.sh —— 重量化对拍:Lean 生成向量和期望值 → Verilator 跑真正的 common_core_requant(pc_mode 0 / 1)→ 逐行比。
#   (整层右移件 convi8_requantize 不在 RTL 里;pc_mode = 0 的输出和它的 Lean 模型 requantRtl 比,见 tb 文件头。)
#   在 WSL / Linux 里跑(要 Lean 工具链和 Verilator >= 5):
#       bash formal/cosim/run_requant.sh [随机向量个数,默认 200000]
#   判据行:LEAN-COSIM requant: PASS
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
OUT=${OUT:-/tmp/lean_cosim}
N=${1:-200000}
mkdir -p "$OUT"
[ -f "$HOME/.elan/env" ] && . "$HOME/.elan/env"

(cd "$ROOT/formal" && lake build i8ref) || exit 1
"$ROOT/formal/.lake/build/bin/i8ref" requant-vectors "$OUT/requant_vectors.txt" "$N" || exit 1

cd "$ROOT/src" || exit 1
. operator/tb_common/verilator_env.sh || exit 1
CORE=operator/common/core
$VERILATOR $VL_COMMON --top-module tb_requant_lean -o requant --Mdir "$OUT/vl_requant" \
  "$ROOT/formal/cosim/tb_requant_lean.v" $CORE/common_core_requant.v \
  >"$OUT/requant_compile.log" 2>&1 || { echo "=== compile errors ==="; grep -v -i warning "$OUT/requant_compile.log" | head -20; exit 1; }
R=$("$OUT/vl_requant/requant" +vec="$OUT/requant_vectors.txt" | grep -E "LEAN-COSIM|MISMATCH")
echo "$R"
# 退出码 = PASS 判据行在不在(不用 grep 判据行前缀的退出码:FAIL 行也会被匹配到)
echo "$R" | grep -q "LEAN-COSIM requant: PASS"
