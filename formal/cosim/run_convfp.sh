#!/bin/bash
# run_convfp.sh —— 浮点卷积 ops/conv 的整算子对拍(AivadoFormal/ConvFp.lean 的 cfPix;formal/README.md §5.22):
#   Lean 生成寄存器、DRAM 里的特征图和权重、期望的输出 → Verilator 跑加速器顶层 aivado_acc_flat(窗口 0 的 conv_shell)+ 行为级 DRAM
#   → 读回输出区逐位比。台是 tb_mvm_lean.v(Lean 的旧寄存器号经 csr_legacy.py 翻成 B4 的 convfp 窗口 0 + 偏移 + CTRL);配置 Tout = 16、Tin = 16、DRAM 256 位。
#   带公共访存接口、顶层汇流、位宽转换器的监视器(都是 bind 的)。
#       bash formal/cosim/run_convfp.sh [集合:0 默认 8 个 op | 1 最小的一个 | 2 另外 5 个形状]
#   环境变量:STALLS(DRAM 读写通道的停顿强度 0..127 的列表,默认 "0")、SEEDS(默认 "1")、QRAM=1(换成会排队的 DRAM 模型,
#     这时 PLUS 里可以给 +rgap / +rlat / +blat / +arstall / +awstall)、PLUS(追加的 plusarg,排在最前)、
#     SRCROOT=<另一份 src>(反向对照)、EXPECT=FAIL、OPS=<现成的 convfp_ops.txt>、TAG
#   TOUT=<4|8|16|32>(默认 16)、TIN=<8|16|32|64>(默认 16)换档 —— 整个加速器按这一档编(全局的 TOUT_T* / TIN_T*),
#     向量也按这一档排;集合 5 = reuse 的一串 op,6 / 8 = reuse 的两条前提不满足(应当不结束,配 EXPECT=FAIL),7 = 启动字不带 buf_init,
#     10 / 11 = 第二个 op 的权重长度写 0 / Kx 写 0(10:配置错误寄存器该报 08,op 照样算对;11:2026-12-10 起起跑检查拒绝 Kx = 0,
#       配 PLUS="+refuse_mask=2":op 1 必须被拒绝、一个字不写,op 0 照常对;以前这个 op 只记错误码 10、永远不结束),
#     EXPECT_ERR="<op 号>:<码> …":要求配置错误寄存器(CFG_ERR,偏移 0x24;旧编号 reg 39)正好读到这些;不给时任何 op 读到非 0 都算不过,
#     9 = 连着沿用,100 + n = 寄存器里的 CHin 写成 n(不补齐到 Tin 的整数倍)的一个 op。DEFS_TIER 可以整个换掉档位宏(比如只切卷积自己的档:DEFS_TIER="-DCV_TOUT_T16")。
#   每组一行;最后一行 LEAN-COSIM convfp matrix: PASS / FAIL。
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
. "$HERE/cosim_verdict.sh" || exit 1   # cosim_b4ops(Lean 的旧寄存器号 -> B4 的窗口 + 偏移)
OUT=${OUT:-/tmp/lean_cosim}
SET=${1:-0}
EXPECT=${EXPECT:-PASS}
TOUT=${TOUT:-16}; TIN=${TIN:-16}
case $TOUT in 4) TD="-DTOUT_T4";; 8) TD="";; 16) TD="-DTOUT_T16";; 32) TD="-DTOUT_T32";; *) echo "bad TOUT"; exit 1;; esac
case $TIN in 8) TD="$TD -DTIN_T8";; 16) ;; 32) TD="$TD -DTIN_T32";; 64) TD="$TD -DTIN_T64";; *) echo "bad TIN"; exit 1;; esac
TD="${DEFS_TIER:-$TD}"
TIER=""; [ "$TOUT/$TIN" = "16/16" ] || TIER="_t${TOUT}i${TIN}"
mkdir -p "$OUT"
[ -f "$HOME/.elan/env" ] && . "$HOME/.elan/env"
if [ -z "${OPS:-}" ]; then
  VD="$OUT/convfp_vectors_$SET$TIER"; mkdir -p "$VD"
  (cd "$ROOT/formal" && lake build i8ref >/dev/null 2>&1) || { echo "lake build i8ref failed"; exit 1; }
  "$ROOT/formal/.lake/build/bin/i8ref" convfp-vectors "$VD" $SET $TOUT $TIN > "$VD.log" || { tail -3 "$VD.log"; exit 1; }
  tail -1 "$VD.log"
  OPS="$VD/convfp_ops.txt"
fi
B4OPS=$(cosim_b4ops conv "$OPS") || exit 1   # Lean 的旧寄存器号(reg2 … reg33)-> B4 的 convfp 窗口 + 偏移 + CTRL
SRC="${SRCROOT:-$ROOT/src}"
. "$ROOT/src/operator/tb_common/verilator_env.sh" || exit 1
ACCDIR="$SRC/operator"
# 文件清单照 tb/tb_soc_conv/build.sh:全部算子一起编(不带各算子目录下的 tb/、不带另外两份平铺顶层)
ACC=$(find "$ACCDIR" \( -name '*.v' -o -name '*.sv' \) | grep -vE '/aivado_acc_flat[^/]+[.]v$' | grep -v '/tb/' | grep -v 'tb_common' | sort)
TB="$HERE/tb_mvm_lean.v $HERE/lean_mcif_monitor.v $HERE/lean_dma_monitor.v $HERE/lean_cfetch_monitor.v $HERE/lean_wfetch_monitor.v $HERE/lean_xbar_monitor.v $HERE/lean_rsz_monitor.v $HERE/lean_convfp_monitor.v $HERE/lean_axi_qram.v $HERE/lean_axi_check.v $HERE/lean_cpu_traffic.v ${EXTRA_SRCS:-} $ROOT/tb/tb_acc_csrdrop/stub_mmio_ctrl.v $ROOT/tb/common/axi4_ram_wide.v"
INCS="+incdir+$HERE +incdir+$ROOT/tb/common +incdir+$ACCDIR +incdir+$ACCDIR/common +incdir+$ACCDIR/ops/gemm +incdir+$ACCDIR/ops/conv +incdir+$ACCDIR/group/elem +incdir+$ACCDIR/group/matrix +incdir+$ACCDIR/ops/mx +incdir+$ACCDIR/ops/pool +incdir+$ACCDIR/common/04_Perip"
DEFS="-DDRAM_WIDE -DDRAM_DW=256 $TD -DDISABLE_CONVINT8 ${EXTRA_DEFS:-}"
[ -n "${QRAM:-}" ] && DEFS="$DEFS -DLEAN_QRAM"
BIN="$OUT/vl_convfp${QRAM:+_q}$TIER${TAG:-}"
$VERILATOR $VL_COMMON -Wno-lint -Wno-style -Wno-WIDTH -Wno-CASEINCOMPLETE --unroll-count 512 \
  --top-module tb_mvm_lean -o convfp --Mdir "$BIN" $DEFS $INCS $TB $ACC \
  >"$OUT/convfp_compile.log" 2>&1 || { echo "=== compile errors ==="; grep -v -i warning "$OUT/convfp_compile.log" | head -40; exit 1; }
n=0; nbad=0
for st in ${STALLS:-0}; do for sd in ${SEEDS:-1}; do
  n=$((n+1))
  "$BIN/convfp" ${PLUS:-} +ops="$B4OPS" +cfgerr=36 +name=convfp +stall=$st +seed=$sd +guard=1 > "$OUT/convfp_run.log" 2>&1
  v="FAIL"
  if grep -q "LEAN-COSIM convfp: PASS" "$OUT/convfp_run.log" && ! grep -q "LEAN-MON .*: FAIL" "$OUT/convfp_run.log"; then v="PASS"; fi
  # 配置错误寄存器(CFG_ERR,偏移 0x24 = 36):每个 op 之后读一次。正常的集合里任何一个 op 读到非 0 都算不过(误报);
  # EXPECT_ERR="<op 号>:<两位十六进制> …" 时反过来,列出的 op 必须正好读到那个码、别的 op 必须是 0。
  errs=$(grep -oE "op [0-9]+ cfg_err=[0-9a-f]+" "$OUT/convfp_run.log" | awk '{sub("cfg_err=", "", $3); printf "%s%s:%s", (NR > 1 ? " " : ""), $2, $3}')
  if [ -n "${EXPECT_ERR+x}" ]; then
    [ "$errs" = "$EXPECT_ERR" ] && errok=1 || errok=0
  else
    [ -z "$errs" ] && errok=1 || { errok=0; v="FAIL"; }
  fi
  [ "$v" = PASS ] || nbad=$((nbad+1))
  echo "集合 $SET${TIER:+ Tout $TOUT Tin $TIN} stall=$st seed=$sd ${QRAM:+QRAM }${PLUS:-}: $(grep -E 'lean_mvm: [0-9a-f]+ ops' "$OUT/convfp_run.log" | sed 's/lean_mvm: //') | 监视器 $(grep -c 'LEAN-MON .*: PASS' "$OUT/convfp_run.log") PASS / $(grep -c 'LEAN-MON .*: FAIL' "$OUT/convfp_run.log") FAIL${errs:+ | 配置错误码 $errs}${EXPECT_ERR+ (应当是 ${EXPECT_ERR:-无}:$([ $errok = 1 ] && echo 对 || echo 不对))} -> $v"
  [ -n "${EXPECT_ERR+x}" ] && [ $errok = 0 ] && nerrbad=$((${nerrbad:-0}+1))
  [ "$v" = PASS ] || grep -E "MISMATCH|TIMEOUT|LEAN-MON .*FAIL|outside" "$OUT/convfp_run.log" | head -${MAXSHOW:-6} | cut -c1-300 | sed 's/^/    /'
  [ -n "${VERBOSE:-}" ] && grep -E "^lean_mvm: op|LEAN-MON" "$OUT/convfp_run.log" | cut -c1-330
  [ -n "${SHOWMON:-}" ] && grep -E "LEAN-MON convfp" "$OUT/convfp_run.log" | sed 's/^LEAN-MON convfp [a-zA-Z_0-9.]*: /    mon: /' | cut -c1-200
done; done
if [ "${nerrbad:-0}" != 0 ]; then echo "LEAN-COSIM convfp matrix: FAIL (配置错误码和 EXPECT_ERR 不符:$nerrbad / $n 组)"; exit 1; fi
if [ "$EXPECT" = FAIL ]; then
  [ $nbad -gt 0 ] && { echo "LEAN-COSIM convfp matrix: PASS (反向对照:$nbad / $n 组 FAIL,应当如此)"; exit 0; }
  echo "LEAN-COSIM convfp matrix: FAIL (反向对照:$n 组没有一组 FAIL)"; exit 1
fi
[ $nbad = 0 ] && echo "LEAN-COSIM convfp matrix: PASS ($n runs)" || echo "LEAN-COSIM convfp matrix: FAIL ($nbad / $n runs)"
[ $n -gt 0 ] && [ $nbad = 0 ]   # 一组都没跑也算失败
