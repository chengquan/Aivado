#!/bin/bash
# run_fmt_mac.sh -- 共享格式库 common/fmt/ 的乘加阵列 fmt_mac_array 的单元台:每种权重格式 × 每种 WT_FMT_SET 裁剪,
#   随机用例 + 边界用例,与 models/mx/mx_mac_ref.py 逐位比对。
#   用法(WSL):bash src/operator/common/fmt/tb/run_fmt_mac.sh [quick|full]
#     quick:全部格式编进去,每种格式 TOUT=2 一个随机、一个边界、一个稀疏用例(每行 2~3 个非零权重,专门造舍入平局、
#            round-to-odd 起作用、只有 Inf 没有 NaN 的行);再按各个裁剪掩码各编一次,跑掩码里的格式;
#            裁剪里包括每种格式单独一个的掩码(这时格式判断全是常数,测的是常数折叠后的电路)
#            另有行累加 fmt_row_acc 的部件台(tb_fmt_row_acc.v + models/mx/fmt_tb_acc.py):块结果直接给稀疏位型,
#            专门测舍入平局、round-to-odd、宽 T 差 —— 这些在阵列台的真实乘积里很少出现
#     full :quick + TOUT=16、更多种子、更长的行
#   环境:OUT=输出目录(默认 /tmp/fmtmac),ONLY=只跑这些格式(逗号分隔),
#         FMT_SRC=换一份库源码目录(变异对照用,见 formal/cosim/fmt_mutate.py),TRIMS=0 不跑裁剪掩码
#   通过时最后一行是「FMT_MAC: pass N fail 0」。
set -u
_HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$_HERE/../../../../.." && pwd)"
cd "$REPO/src" || exit 1
. "$_HERE/../../../tb_common/verilator_env.sh" || exit 1
OUT=${OUT:-/tmp/fmtmac}
mkdir -p "$OUT"
MODE=${1:-quick}
GEN="python3 $REPO/models/mx/mx_tb_mac.py"
ALL="MXINT8 MXFP8_E4M3 MXFP8_E5M2 MXFP6_E3M2 MXFP6_E2M3 MXFP4 NVFP4 FP8_E4M3 FP8_E5M2"
Q=${FMT_SRC:-operator/common/fmt}
SRCS="$Q/tb/tb_fmt_mac.v $Q/fmt_mac_array.v $Q/fmt_block_mac.v $Q/fmt_elem_dec.v $Q/fmt_row_acc.v
      $Q/fmt_out_scale.v $Q/fmt_acc_to_fp16.v"
ACC_SRCS="$Q/tb/tb_fmt_row_acc.v $Q/fmt_row_acc.v $Q/fmt_out_scale.v $Q/fmt_acc_to_fp16.v"
GEN_ACC="python3 $REPO/models/mx/fmt_tb_acc.py"

pass=0
fail=0

# mask <格式,格式,...>:WT_FMT_SET 的十六进制值(位号见 acc_fmt.vh / mx_formats.ACC_FMT)
mask() { $GEN mask "$1"; }

# build <tag> <TOUT> <WT_FMT_SET 十六进制>:编一份阵列台 $OUT/<tag>/a
build() {
    local tag=$1 tout=$2 set=$3
    $VERILATOR $VL_COMMON --top-module tb_fmt_mac -GTOUT="$tout" -GWT_FMT_SET="16'h$set" -o a --Mdir "$OUT/$tag" \
        +incdir+$Q +incdir+$Q/.. $SRCS >"$OUT/$tag.log" 2>"$OUT/$tag.err" \
        || { echo "=== compile errors ($tag) ==="; grep -E '^%Error' "$OUT/$tag.err" | head -20; exit 1; }
}

# build_acc <tag> <WT_FMT_SET 十六进制>:编一份行累加部件台 $OUT/<tag>/a
build_acc() {
    local tag=$1 set=$2
    $VERILATOR $VL_COMMON --top-module tb_fmt_row_acc -GWT_FMT_SET="16'h$set" -o a --Mdir "$OUT/$tag" \
        +incdir+$Q +incdir+$Q/.. $ACC_SRCS >"$OUT/$tag.log" 2>"$OUT/$tag.err" \
        || { echo "=== compile errors ($tag) ==="; grep -E '^%Error' "$OUT/$tag.err" | head -20; exit 1; }
}

# run <tag> <case> <seed> <fmt> <tout> <rows> <maxblk> <rand|edge|sparse> <gap>:阵列台一个用例
run() {
    local tag=$1 d="$OUT/$1_$2"
    shift 2
    $GEN gen "$d" "$@" >/dev/null || { echo "gen failed $d"; fail=$((fail+1)); return; }
    sim_check "$tag" "$d"
}

# run_acc <tag> <case> <seed> <fmt> <rows>:行累加部件台一个用例
run_acc() {
    local tag=$1 d="$OUT/$1_$2"
    shift 2
    $GEN_ACC gen "$d" "$@" >/dev/null || { echo "gen failed $d"; fail=$((fail+1)); return; }
    sim_check "$tag" "$d"
}

# sim_check <tag> <用例目录>:跑 $OUT/<tag>/a,与期望逐位比
sim_check() {
    local tag=$1 d=$2
    local log
    log=$("$OUT/$tag/a" +dir="$d" 2>&1)
    if echo "$log" | grep -q 'MACTB ERROR'; then
        echo "FAIL $(basename "$d"): $(echo "$log" | grep 'MACTB ERROR' | head -1)"
        fail=$((fail+1))
        return
    fi
    local r
    r=$($GEN check "$d")
    if echo "$r" | grep -q PASS; then
        pass=$((pass+1))
        echo "ok   $(basename "$d"): $r"
    else
        fail=$((fail+1))
        echo "FAIL $(basename "$d"): $r"
    fi
}

want() { [ -z "${ONLY:-}" ] || echo ",$ONLY," | grep -q ",$1,"; }

# ---- 全部格式编进去 ----
ALL_SET=$(mask "${ALL// /,}")
build all 2 "$ALL_SET"
for f in $ALL; do
    want "$f" || continue
    run all "${f}_r" 1 "$f" 2 6 12 rand 0.2
    run all "${f}_e" 2 "$f" 2 6 12 edge 0.3
    run all "${f}_s" 5 "$f" 2 16 8 sparse 0.1
done

# ---- 行累加部件台:每种格式一个用例(全部格式编进去)----
build_acc acc "$ALL_SET"
for f in $ALL; do
    want "$f" || continue
    run_acc acc "$f" 21 "$f" 200
done

# ---- 裁剪掩码:编进来的格式各跑一个随机用例(没编进来的格式由算子的配置检查拒绝,不在这一层测)----
declare -A KEEP=(
    [no_mxfp4]="MXINT8 MXFP8_E4M3 MXFP8_E5M2 MXFP6_E3M2 MXFP6_E2M3 NVFP4 FP8_E4M3 FP8_E5M2"
    [no_mxfp6]="MXINT8 MXFP8_E4M3 MXFP8_E5M2 MXFP4 NVFP4 FP8_E4M3 FP8_E5M2"
    [no_mxfp8]="MXINT8 MXFP6_E3M2 MXFP6_E2M3 MXFP4 NVFP4 FP8_E4M3 FP8_E5M2"
    [no_nvfp4]="MXINT8 MXFP8_E4M3 MXFP8_E5M2 MXFP6_E3M2 MXFP6_E2M3 MXFP4 FP8_E4M3 FP8_E5M2"
    [no_fp8]="MXINT8 MXFP8_E4M3 MXFP8_E5M2 MXFP6_E3M2 MXFP6_E2M3 MXFP4 NVFP4"
    [ocp_mx]="MXINT8 MXFP8_E4M3 MXFP8_E5M2 MXFP6_E3M2 MXFP6_E2M3 MXFP4"
    [fp4_pair]="MXFP4 NVFP4"
    [legacy]="MXINT8 MXFP4"
)
TRIM_TAGS="no_mxfp4 no_mxfp6 no_mxfp8 no_nvfp4 no_fp8 ocp_mx fp4_pair legacy"
for f in $ALL; do
    KEEP[only_$f]="$f"
    TRIM_TAGS="$TRIM_TAGS only_$f"
done
[ "${TRIMS:-1}" = 0 ] && TRIM_TAGS=""
for tag in $TRIM_TAGS; do
    keep="${KEEP[$tag]}"
    build "$tag" 2 "$(mask "${keep// /,}")"
    for f in $keep; do
        want "$f" || continue
        run "$tag" "${f}_r" 3 "$f" 2 4 9 rand 0.1
    done
done

# ---- full:TOUT=16、更多种子、更长的行 ----
if [ "$MODE" = full ]; then
    build t16 16 "$ALL_SET"
    for f in $ALL; do
        want "$f" || continue
        for s in 11 12 13; do
            run all "${f}_f$s" "$s" "$f" 2 12 40 rand 0.1
        done
        run all "${f}_fe" 14 "$f" 2 12 40 edge 0.0
        run all "${f}_fs" 16 "$f" 2 32 20 sparse 0.0
        run t16 "${f}_t16" 15 "$f" 16 4 28 rand 0.0
    done
fi
echo "FMT_MAC: pass $pass  fail $fail"
