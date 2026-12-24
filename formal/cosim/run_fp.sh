#!/bin/bash
# run_fp.sh —— 浮点库对拍:Lean 生成向量和期望值 → Verilator 跑 common/fp 里五个子库的真模块(共 21 个实例)→ 逐拍比。
#   在 WSL / Linux 里跑(要 Lean 工具链和 Verilator >= 5):
#       bash formal/cosim/run_fp.sh [每个配置的随机向量个数,默认 20000]
#   判据行:LEAN-COSIM fp: PASS
#   VECDIR=<目录> 时不重新生成向量,直接用那个目录里的(反向对照:改掉一行期望值,应当报 FAIL)。
#   生成向量时每个配置打印一行覆盖情况(几行落在 和为 0 / 下溢 / 饱和 / 正常、对阶有没有丢位)。
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "$HERE/cosim_verdict.sh" || exit 1   # 退出码判定(失败 / 缺 PASS / 计数为 0 都非零退出)
ROOT="$(cd "$HERE/../.." && pwd)"
OUT=${OUT:-/tmp/lean_cosim}
N=${1:-20000}
mkdir -p "$OUT"
[ -f "$HOME/.elan/env" ] && . "$HOME/.elan/env"

if [ -z "${VECDIR:-}" ]; then
  VECDIR="$OUT/fp_vectors"
  mkdir -p "$VECDIR"
  (cd "$ROOT/formal" && lake build i8ref) || exit 1
  cosim_gen "$OUT/fp_vectors.log" "$ROOT/formal/.lake/build/bin/i8ref" fp-vectors "$VECDIR" "$N" || exit 1
fi

# SRCROOT=<另一份 src 目录>:拿改过的 RTL 拷贝来跑(反向对照用),默认是仓库里的 src
cd "${SRCROOT:-$ROOT/src}" || exit 1
. "$ROOT/src/operator/tb_common/verilator_env.sh" || exit 1
FP=operator/common/fp
# FPCINT_mac(第六个子库)和根目录的两输入模块不在本对拍范围内,不编进来
SRCS=$(find $FP/shared $FP/FP16FP16_mac $FP/FP16FP16_mac_21ACC $FP/Tout_FP16_acc $FP/Tout_FP16_square_acc \
            $FP/Tout_FP20_acc -name '*.v' | sort)
$VERILATOR $VL_COMMON +incdir+operator/common ${TIER:-} --top-module tb_fp_lean -o fp --Mdir "$OUT/vl_fp" \
  "$ROOT/formal/cosim/tb_fp_lean.v" $SRCS \
  >"$OUT/fp_compile.log" 2>&1 || { echo "=== compile errors ==="; grep -v -i warning "$OUT/fp_compile.log" | head -30; exit 1; }
R=$("$OUT/vl_fp/fp" +vecdir="$VECDIR" | grep -E "LEAN-COSIM|MISMATCH|lean_fp|usage|cannot")
echo "$R"
# 退出码 = PASS 判据行在不在(不用 grep 判据行前缀的退出码:FAIL 行也会被匹配到)
echo "$R" | grep -q "LEAN-COSIM fp: PASS"
