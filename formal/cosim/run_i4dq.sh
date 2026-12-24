#!/bin/bash
# run_i4dq.sh —— INT4 权重解压器 gemm_int4_dequant 的握手单元台(tb_i4dq.v + lean_i4dq_monitor.v;formal/README.md §5.26)。
#   随机流(短组)、随机上下游节奏;判据:TB-I4DQ: PASS 且 LEAN-MON i4dq … PASS。
#   用法:bash formal/cosim/run_i4dq.sh [种子 …](默认 1 2 3 4 5)。OUT 缺省 /tmp/lean_cosim_i4dq;SRCROOT=<另一份 src>(反向对照)。
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
. "$HERE/cosim_verdict.sh" || exit 1
. "$ROOT/src/operator/tb_common/verilator_env.sh" || exit 1
OUT=${OUT:-/tmp/lean_cosim_i4dq}
SRC="${SRCROOT:-$ROOT/src}/operator"
mkdir -p "$OUT"
$VERILATOR $VL_COMMON -Wno-lint -Wno-style -Wno-WIDTH --timing --top-module tb_i4dq -o tb --Mdir "$OUT/vl" \
  -DTOUT_T16 -DMATRIX_TOUT_T16 +incdir+"$SRC/group/matrix" +incdir+"$SRC/common" \
  "$HERE/tb_i4dq.v" "$HERE/lean_i4dq_monitor.v" "$SRC/ops/gemm/dma/gemm_int4_dequant.v" \
  "$SRC/common/fp/common_fp_appx_fp16multfp16_out_fp16.v" \
  >"$OUT/compile.log" 2>&1 || { echo "=== compile errors ==="; grep -v -i warning "$OUT/compile.log" | head -30; exit 1; }
ALLOK=1; NRUN=0
for sd in ${*:-1 2 3 4 5}; do
  NRUN=$((NRUN+1))
  R=$("$OUT/vl/tb" +seed=$sd | grep -E "TB-I4DQ|LEAN-MON i4dq")
  echo "seed=$sd: $(echo "$R" | grep -E "TB-I4DQ: groups" | sed 's/TB-I4DQ: //') | $(echo "$R" | grep -E "LEAN-MON i4dq .*scale beats" | sed 's/.*: scale/scale/')"
  echo "$R" | grep -E "LEAN-MON i4dq Q" | head -3
  echo "$R" | grep -q "TB-I4DQ: PASS" || ALLOK=0
  echo "$R" | grep -q "LEAN-MON i4dq .*: PASS" || ALLOK=0
done
[ "$ALLOK" = 1 ] && echo "LEAN-COSIM i4dq: PASS" || echo "LEAN-COSIM i4dq: FAIL"
cosim_finish i4dq
