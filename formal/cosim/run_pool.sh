#!/bin/bash
# run_pool.sh —— 池化算子(ops/pool)的整算子对拍:Lean 生成寄存器值、DRAM 里的输入特征图、期望输出 →
#   Verilator 跑壳 pool_shell + 行为级 DRAM(tb_pool_lean.v)→ 逐个字节比写回 DRAM 的输出。
#       bash formal/cosim/run_pool.sh [集合号]
#           0 = 默认 11 次 op(2×2 max 的几种宽度、全局平均、min、avg 的几种窗口和极值)
#           1 = 带 padding 的 8 次 op(3×3 步长 2 / 步长 1、15×15、5×3 窗口)
#           2 = 大一些的 3 次 op(64×64、56×56、4 个通道组的全局平均)
#           3 = 握手用:行宽 14 / 12 / 8 / 28 的 2×2 和 14 列的 3×3(配 RGAP=0 看「读数据紧跟着上一个 burst」)
#           7 = 窗口宽 1(1×2 的窗口):1D 级每拍都出结果,配写通道停顿看 2D 入口 FIFO
#           8 = 握手用:很窄的行(4 / 4 / 6 / 7 / 2 列;4×4 是 tb/tb_soc_pool 的形状,7×7 是全局平均)
#           5 / 6 = 寄存器照固件的公式写、而公式在这个形状上不对的两种(会超时或不一致,见 formal/README.md §4 第十四轮)
#   环境变量:
#     T=8|16|32      每拍并行通道数(默认 32 = CNN bit 的档;对应编译宏 POOL_T8 / POOL_T16 / POOL_T32)
#     FLOOR=1        avg 用 floor(编译宏 POOL_AVG_FLOOR;build_cnn_fuse.tcl 那颗 bit 的档),默认四舍五入
#     RGAP=<n>       行为级 DRAM 两个读 burst 之间至少空几拍(默认 1;0 = 可以一拍不空地接上)
#     RLAT=<n>       AR 握手到第一拍读数据至少几拍(默认 1)
#     ARB=1|2        在被测设计和 DRAM 之间夹上 SoC 的宽位仲裁器 src/soc/axi_arb_wide.v:1 = 一次一笔读(CNN 的 bit 的档),
#                    2 = 允许两笔读同时在途(编译宏 ARB_MULTI_OUTSTANDING,LLM 的 bit 的档)
#     STALLR / STALLW / SEEDS   读数据 / 写数据通道的停顿强度(0..127)和随机种子的列表(默认各只有 0 / 0 / 1)
#     SRCROOT=<另一份 src>、REBUILD=1、PLUS=<额外运行参数>、VERBOSE=1、TAG=<可执行文件目录的后缀>
#     RTL 的握手是「ready 只看被选中的缓冲、计算级 FIFO 留一个空位」,监视器固定用这一版握手模型(编译宏 LEAN_POOL_FIX,下面的编译命令里带着)
#   判据行:LEAN-COSIM pool: PASS(数值)和 LEAN-MON pool: PASS(监视器 lean_pool_monitor.v:Lean 的握手模型与 RTL 逐拍一致);
#   LEAN-MON pool events: none 表示没有看到丢数 / FIFO 溢出。多组时最后一行 LEAN-COSIM pool matrix: PASS / FAIL。
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "$HERE/cosim_verdict.sh" || exit 1   # 退出码判定(失败 / 缺 PASS / 计数为 0 都非零退出)
ROOT="$(cd "$HERE/../.." && pwd)"
OUT=${OUT:-/tmp/lean_cosim}
W=${1:-0}
T=${T:-32}
FL=${FLOOR:-0}
VD="$OUT/pool_vectors_${W}_t${T}_f${FL}"
mkdir -p "$VD"
[ -f "$HOME/.elan/env" ] && . "$HOME/.elan/env"
(cd "$ROOT/formal" && lake build i8ref) || exit 1
cosim_gen "$OUT/pool_vectors.log" "$ROOT/formal/.lake/build/bin/i8ref" pool-vectors "$VD" "$W" "$T" "$FL" || exit 1

SRC="${SRCROOT:-$ROOT/src}"
ARB=${ARB:-0}
BIN="$OUT/vl_pool_t${T}_f${FL}_a${ARB}${TAG:-}"
# 仿真程序按「源码指纹」复用(cosim_verdict.sh 的 cosim_mvm_stamp:加速器 RTL、cosim 台、宏):只看程序在不在的话,
#   共用输出目录时会拿到别的提交编的旧程序(判据行 PASS 却缺新监视器的行)
if [ ! -x "$BIN/pool" ] || [ "$(cat "$BIN/.src_stamp" 2>/dev/null)" != "$(cosim_mvm_stamp "$ROOT")" ] || [ -n "${REBUILD:-}" ] || [ -n "${SRCROOT:-}" ]; then
  . "$ROOT/src/operator/tb_common/verilator_env.sh" || exit 1
  PD="$SRC/operator/ops/pool"
  CD="$SRC/operator/common"
  # 壳里用公共件:CSR 前端、单口读 / 写 MCIF(不带 POOL_LEGACY)、两种 FIFO、ping-pong 缓冲,写回用公共的 common_dma_wr_frame
  SRCS="$(ls "$PD"/*.v | sort) $CD/mcif/mcif_rd_1r.v $CD/mcif/mcif_wr_1w.v \
    $CD/misc/common_misc_hs_fifo.v $CD/misc/common_misc_fifo_dff.v $CD/misc/common_buf_pingpong.v $CD/misc/common_buf_pingpong_bank.v \
    $CD/dma/common_dma_wr_frame.v $CD/dma/common_dma_codec.v"
  DEFS="-DPOOL_T$T -DLEAN_POOL_MON -DLEAN_MCIF_NO_2R -DLEAN_MCIF_NO_4R"
  [ "$FL" = "1" ] && DEFS="$DEFS -DPOOL_AVG_FLOOR"
  [ "$ARB" != "0" ] && { DEFS="$DEFS -DPOOL_ARB"; SRCS="$SRCS $SRC/soc/axi_arb_wide.v $ROOT/formal/cosim/lean_arb_monitor.v"; }
  [ "$ARB" = "2" ] && DEFS="$DEFS -DARB_MULTI_OUTSTANDING"
  $VERILATOR $VL_COMMON -Wno-lint -Wno-style -Wno-WIDTH -Wno-CASEINCOMPLETE \
    --top-module tb_pool_lean -o pool --Mdir "$BIN" $DEFS -DLEAN_POOL_FIX ${EXTRA_DEFS:-} +incdir+"$PD" +incdir+"$CD" +incdir+"$HERE" \
    "$ROOT/formal/cosim/tb_pool_lean.v" "$ROOT/formal/cosim/lean_pool_monitor.v" "$ROOT/formal/cosim/lean_poolrd_monitor.v" "$ROOT/formal/cosim/lean_axi_check.v" "$ROOT/formal/cosim/lean_mcif_monitor.v" $SRCS \
    >"$OUT/pool_compile.log" 2>&1 || { echo "=== compile errors ==="; grep -v -i warning "$OUT/pool_compile.log" | head -40; exit 1; }
  cosim_mvm_stamp "$ROOT" >"$BIN/.src_stamp"   # 编成功才写指纹
fi
ALLOK=1; NRUN=0
MULTI=0
[ "${STALLR:-0}" != "0" ] || [ "${STALLW:-0}" != "0" ] || [ "${SEEDS:-1}" != "1" ] && MULTI=1
for sr in ${STALLR:-0}; do
 for sw in ${STALLW:-0}; do
  for sd in ${SEEDS:-1}; do
    NRUN=$((NRUN+1))
    B4OPS=$(cosim_b4ops pool "$VD/pool_ops.txt") || exit 1   # Lean 的旧寄存器号 -> B4 的窗口 + 偏移(csr_legacy.py)
    R=$("$BIN/pool" ${PLUS:-} +ops="$B4OPS" +rgap=${RGAP:-1} +rlat=${RLAT:-1} +stallr=$sr +stallw=$sw +seed=$sd | grep -E "LEAN-COSIM|MISMATCH|lean_pool|LEAN-MON|LEAN-AXI|usage|cannot")
    if [ -n "${VERBOSE:-}" ]; then echo "$R"
    elif [ "$MULTI" = 0 ]; then
      echo "$R" | grep -E "MISMATCH" | head -${MAXSHOW:-6}
      echo "$R" | grep -E "lean_pool: op" | grep -v " 0 mismatches, [0-9]* polls$" | head -12
      echo "$R" | grep -E "lean_pool: [0-9]+ ops|LEAN-MON|LEAN-AXI|LEAN-COSIM" | grep -v "LEAN-MON mcif"
    else
      echo "stallr=$sr stallw=$sw seed=$sd: $(echo "$R" | grep -E "lean_pool: [0-9]+ ops" | sed 's/lean_pool: //; s/ | TOUT.*//') | $(echo "$R" | grep -E "LEAN-MON pool: (PASS|FAIL)" | sed 's/LEAN-MON pool: /monitor /') | $(echo "$R" | grep -E "LEAN-MON pool events" | sed 's/LEAN-MON pool //') | $(echo "$R" | grep LEAN-COSIM | sed 's/LEAN-COSIM pool: /numeric /')"
    fi
    echo "$R" | grep -q "LEAN-COSIM pool: PASS" || ALLOK=0
    cosim_ops_ok "$R" || ALLOK=0
    echo "$R" | grep -q "LEAN-MON pool: PASS" || ALLOK=0
    if echo "$R" | grep -q "LEAN-MON arb .*FAIL"; then ALLOK=0; echo "$R" | grep -B1 "LEAN-MON arb .*FAIL" | cut -c1-400 | head -4; fi
    if echo "$R" | grep -q "LEAN-MON poolrd .*FAIL"; then ALLOK=0; echo "$R" | grep "LEAN-MON poolrd" | sed 's/tb_[a-z_]*\.//' | cut -c1-300 | head -6; fi
    echo "$R" | grep -q "LEAN-MON poolrd .*PASS" || { ALLOK=0; echo "    (没有 LEAN-MON poolrd 的 PASS 行)"; }
    if echo "$R" | grep -q "LEAN-MON mcif[rw] .*FAIL"; then ALLOK=0; echo "$R" | grep -B1 "LEAN-MON mcif[rw] .*FAIL" | cut -c1-400 | head -6; fi
    [ -n "${MCIF:-}" ] && echo "$R" | grep "LEAN-MON mcif" | grep -v ": PASS$" | sed 's/tb_[a-z_]*\.//' | cut -c1-360
  done
 done
done
if [ "$NRUN" -gt 1 ]; then
  [ "$ALLOK" = 1 ] && echo "LEAN-COSIM pool matrix: PASS ($NRUN runs)" || echo "LEAN-COSIM pool matrix: FAIL ($NRUN runs)"
fi
cosim_finish pool
