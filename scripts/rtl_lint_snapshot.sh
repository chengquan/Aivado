#!/bin/bash
#-----------------------------------------------------------------
# rtl_lint_snapshot.sh —— 把加速器顶层在若干宏配置下 Verilator `--lint-only -Wall` 的全部告警
# 拍成一份「快照」(每条 = 告警类别 + 文件 + 行号),给「只改名 / 只动注释」的 RTL 改动当回归用。
#
#   bash scripts/rtl_lint_snapshot.sh <输出目录>        (Windows 上在 WSL 里跑,同 tb/regress_all.sh)
#   改名 / 只动注释且不增删行:  逐个比 <改前>/*.sum 与 <改后>/*.sum,应当完全相同
#   删死代码(行号会挪):        bash scripts/rtl_lint_snapshot.sh --compare-msg <改前目录> <改后目录>
#                               只允许【少】行,多出任何一行都算失败
#
# 为什么有用:改名漏掉一处,Verilog 不一定报错 —— 漏在端口连接或 assign 左边时,它只是悄悄
# 多出一根隐式 wire(IMPLICIT),原来那根变成没人驱动 / 没人读(UNDRIVEN / UNUSED);
# 端口名对不上是 PINNOTFOUND / PINMISSING。这些都会让快照多一条或少一条。
# 改名不动行号,所以「类别 + 文件 + 行号」的多重集合必须逐条相同。
#
# 配置取自 fpga/ 下各构建脚本实际用到的宏组合(每个顶层文件挑有代表性的几组,
# 覆盖 CNN / fuse / depthwise / transformer / GELU / multi-outstanding / ILA 各分支)。
# 没有任何构建脚本会打开的宏(python scripts/list_rtl_macros.py 列的那 30 个)这里也没开 ——
# 那些分支只有 scripts/rtl_rename.py verify 的文本级证明守着。
#-----------------------------------------------------------------
set -u
if [ "${1:-}" = "--compare-msg" ]; then
    A=${2:?改前目录}; B=${3:?改后目录}; bad=0; gone=0
    for f in "$A"/*.msg; do
        n=$(basename "$f")
        [ -f "$B/$n" ] || { echo "缺 $B/$n"; bad=1; continue; }
        new=$(comm -13 "$f" "$B/$n" | wc -l); old=$(comm -23 "$f" "$B/$n" | wc -l)
        gone=$((gone + old))
        if [ "$new" -ne 0 ] || [ "$(cat "$A/${n%.msg}.exit")" != "$(cat "$B/${n%.msg}.exit")" ]; then
            bad=1; echo "★ ${n%.msg}: 多出 $new 条告警(消失 $old 条)"; comm -13 "$f" "$B/$n" | head -8
        fi
    done
    [ $bad -eq 0 ] && echo "compare-msg: 没有新增告警;各配置合计消失 $gone 条" || echo "compare-msg: 失败"
    exit $bad
fi
HERE=$(cd "$(dirname "$0")" && pwd); ROOT=$(cd "$HERE/.." && pwd)
. "$ROOT/src/operator/tb_common/verilator_env.sh" || exit 1
OUT=${1:?用法: rtl_lint_snapshot.sh <输出目录>}
mkdir -p "$OUT"; OUT=$(cd "$OUT" && pwd)
cd "$ROOT"
A=src/operator
ACC=$(find $A \( -name '*.v' -o -name '*.sv' \) | grep -vE '/aivado_acc_flat[^/]*[.]v$' | grep -v '/tb/' | grep -v '/build/' | sort)
INCS="-I$A -I$A/common -I$A/ops/gemm -I$A/ops/conv -I$A/group/elem -I$A/group/matrix -I$A/ops/mx -I$A/ops/pool"

CNN="DRAM_WIDE TS_WIDE CI8_NARROW_ACC TOUT_T32 POOL_T32 CI8_TIN_T32 TIN_T32 DISABLE_CONV DISABLE_ELEM DISABLE_MATRIX SPLIT_POW2_SHIFT"
PCFIX="I8_PC_GRP_FROM_DAT I8_PC_PARAM_INTERLOCK I8_DAT_ADDR"
TRF="ACC_MAXI_DW=256 DISABLE_CONV DISABLE_CONVINT8 DRAM_WIDE EL_TOUT_T16 MATRIX_TOUT_T16 POOL_T8 TOUT_T16 TS_WIDE s_WT_BUF_LOG2BITS=17"
MO="ARB_MULTI_OUTSTANDING SPLIT_MULTI_OUTSTANDING XBAR_INORDER_ID MCIF_CREDIT_2X"

run() {   # run <名字> <顶层文件> <宏...>
    local name=$1 flat=$2; shift 2
    local defs=""; for d in "$@"; do defs="$defs +define+$d"; done
    "$VERILATOR" --lint-only -Wall -Wno-fatal --timing --unroll-count 512 --top-module aivado_acc_flat \
        $INCS $defs $A/$flat $ACC > "$OUT/$name.log" 2>&1
    echo "exit=$?" > "$OUT/$name.exit"
    grep -aE '^%(Warning|Error)' "$OUT/$name.log" \
        | sed -E 's/^%(Warning|Error)(-[A-Z0-9_]+)?: ([^:]+):([0-9]+):[0-9]+:.*/\1\2 \3:\4/' \
        | sort > "$OUT/$name.sum"
    #   .msg = 不带行号的版本(类别 + 文件 + 告警正文),给会挪动行号的改动(删死代码)用:
    #   删掉一根没人读的信号,应当只让 .msg 【少】几行(它的 UNUSED/UNDRIVEN),不该多出任何一行。
    grep -aE '^%(Warning|Error)' "$OUT/$name.log" \
        | sed -E 's/^%(Warning|Error)(-[A-Z0-9_]+)?: ([^:]+):[0-9]+:[0-9]+: /\1\2 \3 /' \
        | sort > "$OUT/$name.msg"
}

run default        aivado_acc_flat.v      DRAM_WIDE &
run default_t16    aivado_acc_flat.v      DRAM_WIDE TOUT_T16 DRAM_DW=64 &
run nodbg          aivado_acc_flat.v      DRAM_WIDE ACC_NO_DBG_PROBES &
run trf_qwen       aivado_acc_flat.v      $TRF MCIF_CREDIT_2X &
run trf_deit       aivado_acc_flat.v      $TRF MCIF_CREDIT_2X ELEM_GELU &
run trf_llm_mo     aivado_acc_flat.v      $TRF $MO RSZ_OUT_RD_PIPE=1 &
run trf_ila        aivado_acc_flat.v      $TRF ILA_MACC &
run g2_tout16      aivado_acc_flat.v      DISABLE_CONVINT8 DRAM_WIDE EL_TOUT_T16 MATRIX_TOUT_T16 POOL_T8 &
run cnn_from_src   aivado_acc_flat_pc.v   $CNN $PCFIX DISABLE_DEPTHWISE &
run cnn_allfix     aivado_acc_flat_pc.v   $CNN $PCFIX &
run cnn_floor      aivado_acc_flat_pc.v   $CNN DISABLE_DEPTHWISE POOL_AVG_FLOOR &
run cnn_t64        aivado_acc_flat_pc.v   DRAM_WIDE TS_WIDE CI8_NARROW_ACC TOUT_T32 POOL_T32 CI8_TIN_T64 TIN_T64 CI8_ARR_TIN=64 CI8_ARR_TOUT=32 WT_BUF_LOG2_OVR=23 DISABLE_CONV DISABLE_ELEM DISABLE_MATRIX DISABLE_DEPTHWISE SPLIT_POW2_SHIFT &
run cnn_fuse       aivado_acc_flat_fuse.v $CNN $PCFIX POOL_AVG_FLOOR &
run cnn_dw_dsp     aivado_acc_flat_pc.v   DRAM_WIDE TS_WIDE CI8_NARROW_ACC TOUT_T32 POOL_T32 CI8_TIN_T32 TIN_T32 DW_USE_DSP &
wait

printf "%-14s %6s %8s %7s\n" 配置 exit 告警 错误
for f in "$OUT"/*.sum; do
    n=$(basename "$f" .sum)
    printf "%-14s %6s %8d %7d\n" "$n" "$(cut -d= -f2 "$OUT/$n.exit")" "$(grep -c '^Warning' "$f")" "$(grep -c '^Error' "$f")"
done
