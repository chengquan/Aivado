#!/bin/bash
# run_flowq.sh —— 同 run_flow.sh(INT8 卷积:两个监视器 + tb 自己的 golden + i8ref 重算),但 DRAM 换成会排队的模型 lean_dram128_q.v:
#   AR 可以排队、读 burst 可以一拍不空地接上(run_flow.sh 用的 tb/tb_convint8/dram128.v 一次只处理一笔读)。
#   编译命令照抄 src/operator/ops/conv/tb/run_e2e_src.sh,只把 DRAM 那个文件换掉(不改 src/ 下的任何东西)。
#       RGAP="1 0" RLAT="1 4 12" bash formal/cosim/run_flowq.sh           # 默认档 Tin16/Tout8
#       TIER='-DTOUT_T32 -DCI8_TIN_T32 -DTIN_T32 -DCI8_NARROW_ACC -DI8_PC_GRP_FROM_DAT -DI8_PC_PARAM_INTERLOCK -DI8_DAT_ADDR -DSPLIT_POW2_SHIFT' \
#           bash formal/cosim/run_flowq.sh                                # 交付的 CNN bit 的配置
#   环境变量:RGAP / RLAT(各一个列表,默认 "0" / "1")、STALLS(默认 "0 60")、SEEDS(默认 "1")、EXTRA(额外运行参数)
#            FAB=1:DRAM 前面夹上 SoC 的读拆分器和宽位仲裁器(lean_dram128_q.v 的 LEAN_DRAM_FABRIC;CNN 的 bit 的档),判据多一项 arb
#   判据行(每组一行):tb 自己的「端到端 PASS」、LEAN-COSIM flow / buf / conv: PASS;最后一行 LEAN-COSIM flowq matrix: PASS / FAIL
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
OUT=${OUT:-/tmp/lean_cosim/flowq}
mkdir -p "$OUT"
[ -f "$HOME/.elan/env" ] && . "$HOME/.elan/env"
(cd "$ROOT/formal" && lake build i8ref) || exit 1

cd "${SRCROOT:-$ROOT/src}" || exit 1   # SRCROOT=<另一份 src>(反向对照用)
. "$ROOT/src/operator/tb_common/verilator_env.sh" || exit 1
CI8=operator/ops/conv
SRCS=""
for f in $(find $CI8 -name '*.v' | grep -v '/build/' | grep -v '/tb/'); do
  SRCS="$SRCS $f"
done
SRCS="$SRCS $CI8/tb/fp16_stubs_for_int8_sim.v"
YDIRS=""
# soc:权重宽读口(TB_WT_RD512)用的 4 KB 拆分器
for d in operator/common/mcif operator/common/dma operator/common/misc operator/common/axi operator/common/core soc; do
  [ -d "$d" ] && YDIRS="$YDIRS -y $d"
done
INCS="+incdir+$CI8 +incdir+operator/common +incdir+operator/group/elem +incdir+operator/group/matrix +incdir+operator/ops/mx +incdir+operator/ops/pool"
FABX=""; FABSRC=""
[ "${FAB:-0}" != "0" ] && { FABX="-DLEAN_DRAM_FABRIC"; FABSRC="$ROOT/src/soc/axi_rd_4kb_split.v $ROOT/src/soc/axi_arb_wide.v $HERE/lean_arb_monitor.v"; }
$VERILATOR $VL_COMMON --top-module tb_convint8_pc -o e2e --Mdir "$OUT/vl" $INCS ${TIER:-} $FABX \
  -DLEAN_FLOW_MON "$HERE/lean_flow_monitor.v" "$HERE/lean_buf_monitor.v" \
  "$CI8/tb/tb_convint8_pc.v" "$HERE/lean_dram128_q.v" "$HERE/lean_axi_check.v" "$HERE/lean_mcif_monitor.v" "$HERE/lean_dma_monitor.v" "$HERE/lean_cfetch_monitor.v" "$HERE/lean_wfetch_monitor.v" -DLEAN_MCIF_NO_1R -DLEAN_MCIF_NO_2R $FABSRC \
  $SRCS $YDIRS +libext+.v 2>"$OUT/compile.err" >/dev/null || { echo "=== compile errors ==="; grep -viE 'warning' "$OUT/compile.err" | head -25; exit 1; }

rc=0; n=0
for g in ${RGAP:-0}; do for l in ${RLAT:-1}; do for st in ${STALLS:-0 60}; do for sd in ${SEEDS:-1}; do
  n=$((n+1))
  rm -f "$OUT/lean_dump.txt"
  "$OUT/vl/e2e" +rgap=$g +rlat=$l +lean_stall=$st +lean_seed=$sd +lean_dump="$OUT/lean_dump.txt" ${EXTRA:-} > "$OUT/run.log" 2>&1
  V=""
  grep -q "端到端 PASS" "$OUT/run.log" && V="$V tb:PASS" || { V="$V tb:FAIL"; rc=1; }
  grep -q "LEAN-COSIM flow: PASS" "$OUT/run.log" && V="$V flow:PASS" || { V="$V flow:FAIL"; rc=1; }
  grep -q "LEAN-COSIM buf: PASS" "$OUT/run.log" && V="$V buf:PASS" || { V="$V buf:FAIL"; rc=1; }
  if grep -q "LEAN-MON mcif[rw] .*FAIL" "$OUT/run.log"; then V="$V mcif:FAIL"; rc=1; elif grep -q "LEAN-MON mcifw .*PASS" "$OUT/run.log"; then V="$V mcif:PASS"; else V="$V mcif:(none)"; rc=1; fi
  if grep -q "LEAN-MON wfetch .*FAIL" "$OUT/run.log"; then V="$V wfetch:FAIL"; rc=1; elif grep -q "LEAN-MON wfetch .*PASS" "$OUT/run.log"; then V="$V wfetch:PASS"; else V="$V wfetch:(none)"; rc=1; fi
  if grep -q "LEAN-MON cfetch .*FAIL" "$OUT/run.log"; then V="$V cfetch:FAIL"; rc=1; elif grep -q "LEAN-MON cfetch .*PASS" "$OUT/run.log"; then V="$V cfetch:PASS"; else V="$V cfetch:(none)"; rc=1; fi
  if grep -q "LEAN-MON dma .*FAIL" "$OUT/run.log"; then V="$V dma:FAIL"; rc=1; elif grep -q "LEAN-MON dma .*PASS" "$OUT/run.log"; then V="$V dma:$(grep -c "LEAN-MON dma .*: PASS" "$OUT/run.log")PASS"; else V="$V dma:(none)"; rc=1; fi
  if [ "${FAB:-0}" != "0" ]; then if grep -q "LEAN-MON arb .*FAIL" "$OUT/run.log"; then V="$V arb:FAIL"; rc=1; elif grep -q "LEAN-MON arb .*PASS" "$OUT/run.log"; then V="$V arb:PASS"; else V="$V arb:(none)"; rc=1; fi; fi
  if [ -s "$OUT/lean_dump.txt" ] && "$ROOT/formal/.lake/build/bin/i8ref" conv "$OUT/lean_dump.txt" | grep -q "LEAN-COSIM conv: PASS"; then V="$V conv:PASS"; else V="$V conv:FAIL"; rc=1; fi
  echo "rgap=$g rlat=$l stall=$st seed=$sd:$V | $(grep LEAN-QRAM "$OUT/run.log" | sed 's/LEAN-QRAM: rgap=[0-9]* rlat=[0-9]* | //')"
  [ -n "${VERBOSE:-}" ] && grep -E "FAIL|TIMEOUT|lean_mon\]|lean_buf\]|LEAN-FAB" "$OUT/run.log" | head -12
  [ -n "${MCIF:-}" ] && grep "LEAN-MON mcif" "$OUT/run.log" | grep -v ": PASS$" | sed 's/tb_[a-z0-9_]*\.//' | cut -c1-360
done; done; done; done
[ "$n" -gt 0 ] || rc=1   # 一组都没跑也算失败
[ $rc = 0 ] && echo "LEAN-COSIM flowq matrix: PASS ($n runs)" || echo "LEAN-COSIM flowq matrix: FAIL ($n runs)"
exit $rc
