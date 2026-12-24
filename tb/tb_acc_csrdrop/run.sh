#!/bin/bash
# Minimal accelerator-level CSR-drop repro (Verilator >=5.0; 迁离 iverilog,
#   见下方注释:本 tb 在 iverilog 下根本编不过)。
set -e
# 按脚本自身位置定位仓库,不写死绝对路径(仓库可能 clone 到任何地方)
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
SRC=$ROOT/src
HERE=$ROOT/tb/tb_acc_csrdrop
. "$(cd "$HERE/../../src/operator/tb_common" && pwd)/verilator_env.sh" || exit 1
ACCDIR=$SRC/operator

# filelist: all acc .v EXCEPT tb/test subdirs + the _pc variant top. .sv files (ecc/sysmemctrl)
# are NOT in the Matrix datapath and iverilog can't parse them -> exclude.
# 白名单:凡 aivado_acc_flat_<后缀>.v 一律排掉,只留精确的 aivado_acc_flat.v
#   (起不止 _pc,还有 _fuse;靠列举会漏 → module 重名编不过)
# aivado_acc_flat_pc.v 也声明 module aivado_acc_flat(重名),不排会被静默取走
ACC=$(find "$ACCDIR" -name '*.v' \
        ! -path '*/tb/*' ! -path '*test*' ! -path '*per_channel_pc/build/*' \
        ! -name 'tb_*.v' ! -name 'aivado_acc_flat_?*.v')

TB="$HERE/tb_acc_csrdrop.v $HERE/stub_mmio_ctrl.v $ROOT/tb/common/axi4_ram_wide.v"

INCS="+incdir+$HERE +incdir+$ROOT/tb/common +incdir+$ACCDIR +incdir+$ACCDIR/common +incdir+$ACCDIR/ops/gemm +incdir+$ACCDIR/ops/conv +incdir+$ACCDIR/group/elem +incdir+$ACCDIR/group/matrix +incdir+$ACCDIR/ops/mx +incdir+$ACCDIR/ops/pool +incdir+$ACCDIR/common/04_Perip"

DEFS="-DDRAM_WIDE"

echo "=== file count: $(echo $ACC | wc -w) acc files ==="
cd "$HERE"
$VERILATOR $VL_COMMON --top-module tb_acc_csrdrop -o tb --Mdir build_vl $DEFS $INCS $TB $ACC 2>vl_err.log \
  || { echo "=== COMPILE ERRORS ==="; grep -E '^%Error' vl_err.log | head -20; exit 1; }
echo "=== COMPILE OK ==="
# 编译通过后接着跑仿真并判据(本 tb 只能用 Verilator 编,iverilog 编不过)。
SIMOUT=$(./build_vl/tb 2>&1)
printf '%s\n' "$SIMOUT" | grep -iE "PASS|FAIL|ERR|TIMEOUT|csrdrop|=====" | head -20
# 退出码 = 判据行在不在(编译失败、仿真失败也都非 0;规矩见 formal/cosim/cosim_verdict.sh)
# 判据:跑到 "DONE"、没有 tb 的总超时 "[TB TIMEOUT]"、且 15 个 op 全做完("CSRDROP: PASS",B4 加的)
printf '%s\n' "$SIMOUT" | grep -qF "======== DONE ========" && ! printf '%s\n' "$SIMOUT" | grep -qF "[TB TIMEOUT]" \
  && printf '%s\n' "$SIMOUT" | grep -qF "CSRDROP: PASS"
# 迁到 Verilator。原注记着「本 tb 在 iverilog 下编不过 ——
#   common/fp/common_fp_fp16_to_fp20_comb.v 拼接操作数宽度不定,iverilog 报 error、
#   Verilator 不报」—— 换成 Verilator 正好绕开这个欠账。
