#!/bin/bash
# run_fuseq.sh —— 融合壳 convdw_shell(ops/convdw,MobileNetV2 那颗 bit 里的)在「会排队的 DRAM」下的对拍。
#   台是仓库自带的 src/operator/ops/convdw/tb/tb_convdw_fuse.v(它自己算 conv 和 depthwise 的金标准、逐字节比),不改它;
#   这里换两样东西:DRAM 用 lean_dram128_q.v(AR 可以排队、读延迟 / 读写停顿可调),并用 bind 挂上两个监视器
#   (lean_dw_monitor.v 核对行缓冲和 skid,lean_fuse_monitor.v 看流和「吞掉的写」)。编译命令照抄 ops/convdw/tb/run_convdw_fuse.sh。
#       bash formal/cosim/run_fuseq.sh                         # 融合,8×8
#       MODE=solo SHAPE="16 16" RLAT="1 4" bash formal/cosim/run_fuseq.sh
#   环境变量:
#     MODE   fuse(默认,reg19 = 1)| solo(dw 独立跑,reg19 = 2)| mixed(融合与普通 conv 交替 4 次)| reuse(融合 4 次,后 3 次复用激活)
#     SHAPE  "宽 高 [通道数]"(conv 是 1×1,dw 是 3×3 步长 1 横向 padding 1;默认 "8 8 32";通道数 64 = 两个通道组)
#            融合 / 复用时通道数 > 32 且 宽×高 > 32 预期 FAIL:conv 按「像素条在外、组在内」出数,dw 按组主序收(formal/README.md §2.34)
#     PY     dw 的纵向 padding(1 默认 | 0)
#     REFUSE=1  这个形状硬件不支持(例如 SHAPE="8 8 64":融合、两组、一组多于一条像素):判据换成「dw 起跑时被拒、输出区不变」
#               (tb 的 -DTB_EXPECT_REFUSE,)
#     RGAP / RLAT / WSTALL / RSTALL / SEEDS  各一个列表(默认 "1" / "1" / "0" / "0" / "1"),含义见 lean_dram128_q.v
#     FAB=1  DRAM 前面夹上 SoC 的读拆分器 axi_rd_4kb_split 和宽位仲裁器 axi_arb_wide(lean_dram128_q.v 的 LEAN_DRAM_FABRIC,CNN 的 bit 的档);
#            每组多一段仲裁器监视器的判据,VERBOSE=1 时多一行 LEAN-FAB(被测设计口上量到的写响应 / 读延迟)
#     PLUS   额外运行参数(+arstall= +awstall= +blat= +wsl= +wsp= +dwtrace=),SRCROOT / TAG(换一份 RTL 拷贝)、REBUILD=1、VERBOSE=1
#   每组一行:tb 自己的判据(PASS 几次 / FAIL / TIMEOUT)、两个监视器、DRAM 口的协议检查;最后一行 LEAN-COSIM fuseq matrix: PASS / FAIL
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
. "$HERE/cosim_verdict.sh" || exit 1   # 只用它的 cosim_mvm_stamp(源码指纹);没 source 时每次都报 command not found、每次重编
OUT=${OUT:-/tmp/lean_cosim/fuseq}
MODE=${MODE:-fuse}
set -- ${SHAPE:-8 8 32}
W=$1; H=$2; C=${3:-32}
PY=${PY:-1}
SRC="${SRCROOT:-$ROOT/src}"
FAB=${FAB:-0}; FABX=""; FABSRC=""
BIN="$OUT/vl_${MODE}_${W}x${H}c${C}_py${PY}${TAG:-}"
[ "$FAB" != "0" ] && { BIN="${BIN}_fab"; FABX="-DLEAN_DRAM_FABRIC"; FABSRC="$SRC/soc/axi_rd_4kb_split.v $SRC/soc/axi_arb_wide.v $HERE/lean_arb_monitor.v"; }
mkdir -p "$OUT"
case $MODE in
  fuse)  MDEF="-DTB_MULTI_RUN=1"; WANT=1;;
  solo)  MDEF="-DTB_MULTI_RUN=1 -DTB_SOLO_DW"; WANT=1;;
  mixed) MDEF="-DTB_MIXED -DTB_MULTI_RUN=4"; WANT=4;;
  reuse) MDEF="-DTB_MULTI_RUN=4 -DTB_DAT_REUSE"; WANT=4;;
  *) echo "unknown MODE $MODE"; exit 1;;
esac
# 仿真程序按「源码指纹」复用(cosim_verdict.sh 的 cosim_mvm_stamp:加速器 RTL、cosim 台、宏):只看程序在不在的话,
#   共用输出目录时会拿到别的提交编的旧程序(判据行 PASS 却缺新监视器的行)
if [ ! -x "$BIN/fuse" ] || [ "$(cat "$BIN/.src_stamp" 2>/dev/null)" != "$(cosim_mvm_stamp "$ROOT")" ] || [ -n "${REBUILD:-}" ] || [ -n "${SRCROOT:-}" ]; then
  cd "$SRC" || exit 1
  . "$ROOT/src/operator/tb_common/verilator_env.sh" || exit 1
  CI8=operator/ops/conv
  SRCS="operator/ops/convdw/convdw_shell.v"   # B4:寄存器是 ops/dw 的 dw_csr + ops/conv 的 convi8_csr(下面整目录收)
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
  INCS="+incdir+$HERE +incdir+$CI8 +incdir+operator/common +incdir+operator/group/elem +incdir+operator/group/matrix +incdir+operator/ops/mx +incdir+operator/ops/pool"
  # 阵列档位 = ops/convdw/tb/run_all.sh 的 BASE(CNN bit 的那一组)
  TIER="-DTOUT_T32 -DCI8_TIN_T32 -DTIN_T32 -DCI8_NARROW_ACC -DDRAM_WIDE -DTS_WIDE -DI8_PC_GRP_FROM_DAT -DI8_PC_PARAM_INTERLOCK -DI8_DAT_ADDR"
  SHP="-DTB_KX=1 -DTB_KY=1 -DTB_WIN=$W -DTB_HIN=$H -DTB_CHIN=32 -DTB_CHOUT=$C -DTB_DW_PY=$PY -DTB_POLL_MAX=${POLLMAX:-3000000}"
  $VERILATOR $VL_COMMON --top-module tb_convdw_fuse -o fuse --Mdir "$BIN" $INCS $TIER $MDEF $SHP $FABX ${REFUSE:+-DTB_EXPECT_REFUSE} ${EXTRA_DEFS:-} \
    -DLEAN_DWE_FUSE \
    "$ROOT/src/operator/ops/convdw/tb/tb_convdw_fuse.v" "$HERE/lean_dram128_q.v" "$HERE/lean_axi_check.v" \
    "$HERE/lean_dw_monitor.v" "$HERE/lean_fuse_monitor.v" "$HERE/lean_mcif_monitor.v" "$HERE/lean_dma_monitor.v" "$HERE/lean_cfetch_monitor.v" "$HERE/lean_wfetch_monitor.v" "$HERE/lean_dwfetch_monitor.v" -DLEAN_MCIF_NO_2R "$HERE/lean_xbar_monitor.v" $FABSRC \
    $SRCS $YDIRS +libext+.v 2>"$OUT/compile_${MODE}.err" >/dev/null || { echo "=== compile errors ==="; grep -E '^%Error' "$OUT/compile_${MODE}.err" | head -25; exit 1; }
  cosim_mvm_stamp "$ROOT" >"$BIN/.src_stamp"   # 编成功才写指纹
fi
rc=0; n=0
for g in ${RGAP:-1}; do for l in ${RLAT:-1}; do for ws in ${WSTALL:-0}; do for rs in ${RSTALL:-0}; do for sd in ${SEEDS:-1}; do
  n=$((n+1))
  "$BIN/fuse" ${PLUS:-} +rgap=$g +rlat=$l +wstall=$ws +rstall=$rs +lean_seed=$sd > "$OUT/run.log" 2>&1
  np=$(grep -acE "===== .*PASS" "$OUT/run.log"); nf=$(grep -acE "##### .*FAIL" "$OUT/run.log"); nt=$(grep -ac "TIMEOUT" "$OUT/run.log")
  V="tb: $np PASS"; [ "$nf" != 0 ] && V="$V, $nf FAIL ($(grep -aoE 'errors=[0-9]+/[0-9]+' "$OUT/run.log" | head -3 | tr '\n' ' '))"; [ "$nt" != 0 ] && V="$V, $nt TIMEOUT"
  [ "$np" = "$WANT" ] && [ "$nf" = 0 ] && [ "$nt" = 0 ] || rc=1
  DM=$(grep -aE "LEAN-MON dw: (PASS|FAIL)" "$OUT/run.log" | sed 's/LEAN-MON dw: //; s/ (B4.*//'); [ -z "$DM" ] && DM="(none)"
  DV=$(grep -aE "LEAN-MON dw violations" "$OUT/run.log" | sed 's/.*B2=[0-9]* //')
  grep -aq "LEAN-MON dw: FAIL" "$OUT/run.log" && rc=1
  FM=$(grep -aE "LEAN-MON fuse: (PASS|FAIL)" "$OUT/run.log" | sed 's/LEAN-MON fuse: //'); grep -aq "LEAN-MON fuse: FAIL" "$OUT/run.log" && rc=1
  AX=$(grep -aE "LEAN-AXI dram" "$OUT/run.log" | sed 's/.*| //')
  MC="mcif PASS"; grep -aq "LEAN-MON mcif[rw] .*FAIL" "$OUT/run.log" && { MC="mcif FAIL"; rc=1; }
  MC="$MC | cfetch $(grep -ac "LEAN-MON cfetch .*: PASS" "$OUT/run.log") PASS"; grep -aq "LEAN-MON cfetch .*FAIL" "$OUT/run.log" && { MC="$MC, cfetch FAIL"; rc=1; }
  MC="$MC | dwfetch $(grep -ac "LEAN-MON dwfetch .*: PASS" "$OUT/run.log") PASS"; grep -aq "LEAN-MON dwfetch .*FAIL" "$OUT/run.log" && { MC="$MC, dwfetch FAIL"; rc=1; }
  MC="$MC | dma $(grep -ac "LEAN-MON dma .*: PASS" "$OUT/run.log") PASS"; grep -aq "LEAN-MON dma .*FAIL" "$OUT/run.log" && { MC="$MC, FAIL"; rc=1; }
  XB="xbar PASS"; grep -aq "LEAN-MON xbar .*FAIL" "$OUT/run.log" && { XB="xbar FAIL"; rc=1; }
  if [ "$FAB" != "0" ]; then XB="$XB | arb PASS"; grep -aq "LEAN-MON arb .*FAIL" "$OUT/run.log" && { XB="${XB% PASS} FAIL"; rc=1; }; fi
  echo "$MODE ${W}x${H} c$C py$PY rgap=$g rlat=$l wstall=$ws rstall=$rs seed=$sd: $V | dw-mon $DM $DV | fuse-mon ${FM:--} | $MC | $XB | $(grep -aoE 'done @cnt=[0-9]+' "$OUT/run.log" | head -1)$(nb=$(grep -ac 'STATUS.berr = 1' "$OUT/run.log"); [ "$nb" != 0 ] && echo " | [tb] STATUS.berr = 1 ($nb runs)")"
  if [ -n "${VERBOSE:-}" ]; then grep -aE "LEAN-MON|LEAN-AXI|LEAN-QRAM|LEAN-FAB|FUSE ERR|TIMEOUT|DWTRACE" "$OUT/run.log" | head -${MAXSHOW:-30}; fi
  [ -n "${AXI:-}" ] && echo "    $AX"
  [ -n "${XBAR:-}" ] && grep -a "LEAN-MON xbar" "$OUT/run.log" | grep -v ": PASS$" | sed 's/tb_[a-z0-9_]*\.//' | cut -c1-460
  [ -n "${MCIF:-}" ] && grep -a "LEAN-MON mcif" "$OUT/run.log" | grep -v ": PASS$" | sed 's/tb_[a-z0-9_]*\.//' | cut -c1-360
done; done; done; done; done
[ "$n" -gt 0 ] || rc=1   # 一组都没跑也算失败
[ $rc = 0 ] && echo "LEAN-COSIM fuseq matrix: PASS ($n runs)" || echo "LEAN-COSIM fuseq matrix: FAIL ($n runs)"
exit $rc
