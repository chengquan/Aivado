#!/bin/bash
# run_rsz.sh —— 位宽转换器 axi_width_resizer 单独的对拍(AivadoFormal/Resizer.lean;formal/README.md §5.20):
#   随机主机 → 被测的转换器 → 带停顿的行为级从机;判据见 tb_rsz_lean.v 文件头;lean_rsz_monitor 挂在被测模块上。
#       bash formal/cosim/run_rsz.sh
#   环境变量:
#     CFGS   位宽组合的列表,每项 "S_DW:M_DW:RD_PIPE"。默认 = 仓库里实际例化的那几种 + 两种没人用的比值:
#              128:32:0(导出工程的 u_dma_wide)、256:128:0 / 256:128:1(u_rsz_out,LLM 的 bit 开 RD_PIPE)、256:64:0、64:32:0、
#              32:128:0(u_cpu_upsizer)、32:64:0、32:256:0、64:128:0(池化 Tout8 的 u_rsz)、128:256:0,
#              以及升宽开 UP_RD_PIPE 的 32:128:1、32:256:1、64:128:1、128:256:1(Tout 8 + 256 位 DRAM 时 u_dma_wide 就是 128:256:1)。
#              第三项:降宽时是 RD_PIPE,升宽时是 UP_RD_PIPE。
#              升宽 UP_RD_PIPE=1 只在同 ID 时叠加在途:要 PLUS="+aridmod=1"(全部同 ID)或 "+aridmod=2" 才测得到。
#     TIMES  从机 / 主机时序的列表,每项是一串 plusarg(用引号包起来,项与项之间用 | 分开)。默认 6 组,见下面 DEF_TIMES。
#     SEEDS(默认 "1 2")、BMODES(默认 "1 0 2":1 = 看到 BVALID 的下一拍才给 BREADY)、PLUS(追加的 plusarg,排在最前,先出现的为准)
#     SRCROOT=<另一份 src>(反向对照:比如 rsz_mutate.py 的变异)、EXPECT=FAIL(反向对照:每一组都应当 FAIL)、TAG
#   每组一行;最后一行 LEAN-COSIM rsz matrix: PASS / FAIL。
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
OUT=${OUT:-/tmp/lean_cosim}
mkdir -p "$OUT"
cd "${SRCROOT:-$ROOT/src}" || exit 1
. "$ROOT/src/operator/tb_common/verilator_env.sh" || exit 1
RSZ=operator/common/axi/axi_width_resizer.v
CFGS=${CFGS:-"128:32:0 256:128:0 256:128:1 256:64:0 64:32:0 32:128:0 32:64:0 32:256:0 64:128:0 128:256:0 32:128:1 32:256:1 64:128:1 128:256:1"}
DEF_TIMES="+rlat=1|+rlat=1 +blat=3 +swstall=40 +srgap=40|+rlat=8 +blat=20 +mwgap=50 +mrstall=50|+sawstall=90 +sarstall=90 +swstall=100 +srgap=100 +mrstall=100|+blat=60 +bwait=1 +maxlen=64|+rlat=30 +srgap=20 +mrstall=110 +maxlen=64"
TIMES=${TIMES:-$DEF_TIMES}
EXPECT=${EXPECT:-PASS}
rc=0; n=0; nbad=0
for cfg in $CFGS; do
  IFS=: read -r S M P <<< "$cfg"
  BIN="$OUT/vl_rsz_${S}_${M}_${P}${TAG:-}"
  $VERILATOR $VL_COMMON +incdir+operator/common -DRSZ_S_DW=$S -DRSZ_M_DW=$M -DRSZ_RD_PIPE=$P ${EXTRA_DEFS:-} \
    --top-module tb_rsz_lean -o rsz --Mdir "$BIN" "$HERE/tb_rsz_lean.v" "$HERE/lean_rsz_monitor.v" $RSZ \
    >"$OUT/rsz_compile_${S}_${M}_${P}.log" 2>&1 || { echo "=== compile errors ($cfg) ==="; grep -v -i warning "$OUT/rsz_compile_${S}_${M}_${P}.log" | head -30; exit 1; }
  bad=0; runs=0; wr=0; rd=0
  IFS='|' read -r -a TARR <<< "$TIMES"
  for t in "${TARR[@]}"; do for bm in ${BMODES:-1 0 2}; do for sd in ${SEEDS:-1 2}; do
    n=$((n+1)); runs=$((runs+1))
    "$BIN/rsz" ${PLUS:-} +seed=$sd +bmode=$bm $t > "$OUT/rsz_run.log" 2>&1
    v="FAIL"
    if grep -q "LEAN-COSIM rsz: PASS" "$OUT/rsz_run.log" && grep -q "LEAN-MON rsz .* : PASS" "$OUT/rsz_run.log" \
       && ! grep -q "LEAN-MON rsz .* : FAIL" "$OUT/rsz_run.log"; then v="PASS"; fi
    wr=$((wr + $(grep -oE "写 [0-9]+ 笔" "$OUT/rsz_run.log" | grep -oE "[0-9]+" | head -1)))
    rd=$((rd + $(grep -oE "读 [0-9]+ 笔" "$OUT/rsz_run.log" | grep -oE "[0-9]+" | head -1)))
    if [ "$v" != "$EXPECT" ]; then
      bad=$((bad+1)); nbad=$((nbad+1)); rc=1
      if [ $bad -le ${MAXSHOW:-2} ]; then
        echo "  [$cfg bmode=$bm seed=$sd $t] 得到 $v,应当 $EXPECT:"
        grep -E "^lean_rsz|LEAN-MON rsz|MISMATCH" "$OUT/rsz_run.log" | head -4 | sed 's/^/    /'
      fi
    fi
    cp "$OUT/rsz_run.log" "$OUT/rsz_last_${S}_${M}_${P}.log"
  done; done; done
  echo "S$S -> M$M pipe=$P: $runs 组, $wr 笔写 / $rd 笔读, 不符合预期($EXPECT)的 $bad 组"
done
[ "$n" -gt 0 ] || rc=1   # 一组都没跑也算失败
[ $rc = 0 ] && echo "LEAN-COSIM rsz matrix: PASS ($n runs, 每组都是 $EXPECT)" || echo "LEAN-COSIM rsz matrix: FAIL ($nbad / $n runs 不符合预期 $EXPECT)"
exit $rc
