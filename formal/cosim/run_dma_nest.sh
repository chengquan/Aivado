#!/bin/bash
# run_dma_nest.sh —— common_dma_nest 的单元台(tb_dma_nest.v + lean_dma_monitor.v):随机层表(含次数为 0 的层)、随机 step 节奏。
#   判据:TB-DMA-NEST: PASS(每次运算的命令数 = DmaNest.lean 的总数)且 LEAN-MON dma … PASS(每条命令的偏移 / last / 突发)。
#   用法:bash formal/cosim/run_dma_nest.sh [种子 …](默认 1 2 3)。OUT 缺省 /tmp/lean_cosim_dmanest;SRCROOT=<另一份 src>(反向对照用)。
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
. "$HERE/cosim_verdict.sh" || exit 1
. "$ROOT/src/operator/tb_common/verilator_env.sh" || exit 1
OUT=${OUT:-/tmp/lean_cosim_dmanest}
mkdir -p "$OUT"
$VERILATOR $VL_COMMON -Wno-lint -Wno-style -Wno-WIDTH --top-module tb_dma_nest -o tb --Mdir "$OUT/vl" \
  "$HERE/tb_dma_nest.v" "$HERE/lean_dma_monitor.v" "${SRCROOT:-$ROOT/src}/operator/common/dma/common_dma_nest.v" \
  >"$OUT/compile.log" 2>&1 || { echo "=== compile errors ==="; grep -v -i warning "$OUT/compile.log" | head -30; exit 1; }
ALLOK=1; NRUN=0
for sd in ${*:-1 2 3}; do
  NRUN=$((NRUN+1))
  R=$("$OUT/vl/tb" +seed=$sd | grep -E "TB-DMA-NEST|LEAN-MON dma")
  echo "seed=$sd: $(echo "$R" | grep -E "TB-DMA-NEST: runs") | $(echo "$R" | grep -E "LEAN-MON dma .*commands=" | sed 's/.*: commands/commands/')"
  echo "$R" | grep -E "TB-DMA-NEST: run |LEAN-MON dma E" | head -6
  echo "$R" | grep -q "TB-DMA-NEST: PASS" || ALLOK=0
  echo "$R" | grep -q "LEAN-MON dma .*: PASS" || ALLOK=0
done
[ "$ALLOK" = 1 ] && echo "LEAN-COSIM dma-nest: PASS" || echo "LEAN-COSIM dma-nest: FAIL"
cosim_finish dma-nest
