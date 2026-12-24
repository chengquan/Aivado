#!/bin/bash
# extract_diff_elab.sh —— scripts/check_extract_diff.py 的第二来源:用 Verilator 把加速器平铺顶层 aivado_acc_flat **展开**
#   (按构建宏求值所有 `ifdef / `define、算出每个例化的参数),再由 extract_diff_params.py 把每个算子例化的参数抽成一小段 JSON。
#   读的是硬件真正拿到的东西:生成工程的 rtl.f + build_stage2.tcl 的宏,或者交付 bit 的构建入口(src/ 递归收集 + 入口的宏集),
#   不经过 models/premise_check.py 的任何代码。在 WSL 里跑(Verilator ≥ 5.0,和 sim/verilator_env.sh 同一种找法)。
#
#   用法:bash extract_diff_elab.sh gen  <导出目录>          <宏文件> <输出 json>
#         bash extract_diff_elab.sh repo <仓库根> <FLAT> <NO_CONV> <宏文件> <输出 json>
#   宏文件:每行一个 NAME 或 NAME=VALUE(就是 -verilog_define 后面那一段,原样)。
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
if [ -z "${VERILATOR:-}" ]; then VERILATOR="$(command -v verilator 2>/dev/null || true)"; fi
if [ -z "${VERILATOR:-}" ]; then VERILATOR="$(ls -d /nix/store/*-verilator-5.*/bin/verilator 2>/dev/null | sort -V | tail -1)"; fi
if [ -z "${VERILATOR:-}" ] || [ ! -x "$VERILATOR" ]; then echo "no verilator" >&2; exit 42; fi
MODE=$1; shift
if [ "$MODE" = gen ]; then
    P=$1; DEFS=$2; OUT=$3
    cd "$P" || exit 3
    #   生成工程:rtl.f 里的全部文件(CPU 核那部分和加速器顶层无关,不读);include 目录同 build_stage2.tcl 的 vh_dirs
    INC=$(find rtl \( -name '*.vh' -o -name '*_defs.v' -o -name '*_defines.v' \) -exec dirname {} \; | sort -u | sed 's/^/-I/')
    FILES=$(grep -v '^//' rtl.f | tr -d '\r' | grep -v '^rtl/cpu_soc/')
elif [ "$MODE" = repo ]; then
    R=$1; FLAT=$2; NOCONV=$3; DEFS=$4; OUT=$5
    cd "$R" || exit 3
    #   交付 bit:fpga/zcu102_psddr/build_ps_common.tcl 的 collect_rtl(src/ 递归、跳过 tb / sim / build、平铺顶层只留 FLAT、
    #     NO_CONV 时裁 ops/conv);这里只收加速器顶层用得到的 src/operator 和 src/soc。
    INC=$(find src \( -name '*.vh' -o -name '*_defs.v' -o -name '*_defines.v' \) -exec dirname {} \; | sort -u | sed 's/^/-I/')
    FILES=$(find src/operator src/soc -type f \( -name '*.v' -o -name '*.sv' \) | sort \
        | grep -v '/tb_[^/]*$' | grep -v '_tb\.v$' | grep -v '/sim/' | grep -v '/tb/' | grep -v '/build/' \
        | grep -v flash_model | grep -v 04_Perip \
        | awk -v F="$FLAT" -v NC="$NOCONV" '{n=split($0,a,"/"); b=a[n]; if (NC=="1" && $0 ~ /\/ops\/conv\//) next;
                                            if (b ~ /aivado_acc_flat.*\.v$/ && b != F) next; print}')
else
    echo "mode gen|repo" >&2; exit 2
fi
D=()
while IFS= read -r d || [ -n "$d" ]; do d="${d%$'\r'}"; [ -n "$d" ] && D+=("-D$d"); done < "$DEFS"
TMP=$(mktemp /tmp/xdiff_XXXXXX.json)
MD=$(mktemp -d /tmp/xdiff_md_XXXXXX)        # --json-only 还会写 <Mdir>/V*.tree.meta.json:别落在调用者的目录里
"$VERILATOR" --json-only --json-only-output "$TMP" --Mdir "$MD" -Wno-fatal -Wno-lint -Wno-style --top-module aivado_acc_flat \
    $INC "${D[@]}" $FILES >"$TMP.log" 2>&1
rc=$?
rm -rf "$MD"
if [ $rc -ne 0 ] || [ ! -s "$TMP" ]; then grep -m5 '%Error' "$TMP.log" >&2; rm -f "$TMP" "$TMP.log"; exit 4; fi
python3 "$HERE/extract_diff_params.py" "$TMP" > "$OUT"
rc=$?
rm -f "$TMP" "$TMP.log"
exit $rc
