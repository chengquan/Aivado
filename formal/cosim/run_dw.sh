#!/bin/bash
# run_dw.sh —— 深度可分卷积(ops/dw)的整算子对拍:Lean 生成寄存器值、DRAM 里的输入 / 权重 / 重量化参数、期望输出 →
#   Verilator 跑壳 dw_shell + 行为级 DRAM(台是 tb_pool_lean.v,编译宏 LEAN_DUT_DW)→ 逐个字节比写回 DRAM 的输出。
#       bash formal/cosim/run_dw.sh [集合号]
#           0 = 默认 9 次 op(8×8 到 112 列;步长 1 / 2;padding 0 / 1 / 2;1~3 个通道组;基址在页尾附近)
#           1 = 大一些的 3 次 op(56×56 两组、112×112 步长 2、14×14 四组)
#           2 = 握手用:很多小组、很小的图
#           3 = MobileNetV2 里步长 1 的几种尺寸各一组(112×112、56×56、28×28、14×14),看行缓冲那件事用
#           4 = MobileNetV2 的 17 层 depthwise 实际的形状(10 种:1~30 个通道组、步长 1 / 2;约 178 万个输出字节)
#           6 = 长突发(2026-12-10 冻结回归 D1):一行输出 130 拍、合并读 200 拍 —— Tout 16 / 8 时一笔超过包里 7 位长度字段的 128 拍,要靠封顶切开
#           5 = 【预期 FAIL】集合 0 的前两次,但输入每行后面空 32 字节(IN_LINE_STRIDE = Win*L + 32):多行合并读不认这个步长(DwFetch.lean;formal/README.md §2.33)
#   环境变量:T=8|16|32(每拍通道数,默认 32 = CNN bit 的档)、RGAP / RLAT / STALLR / STALLW / SEEDS(同 run_pool.sh)、
#     PLUS(额外运行参数:+arstall= +awstall= +blat= +wsl= +wsp=)、SRCROOT、REBUILD=1、VERBOSE=1、TAG、EXTRA_DEFS
#     ARB=1:在被测设计和 DRAM 之间夹上 SoC 的宽位仲裁器 src/soc/axi_arb_wide.v(一次一笔读、每笔写等 B 回来;CNN 的 bit 的档)
#   判据行:LEAN-COSIM dw: PASS(数值)、LEAN-MON dw: PASS(监视器 lean_dw_monitor.v)、LEAN-MON dwfetch …: PASS(读写地址,lean_dwfetch_monitor.v);LEAN-AXI dram 那一行是 DRAM 口上的协议检查
#   (这个引擎读写两侧都自己按 4 KB 页切块,X4R / X4W 应当是 0)。多组时最后一行 LEAN-COSIM dw matrix: PASS / FAIL。
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "$HERE/cosim_verdict.sh" || exit 1   # 退出码判定(失败 / 缺 PASS / 计数为 0 都非零退出)
ROOT="$(cd "$HERE/../.." && pwd)"
OUT=${OUT:-/tmp/lean_cosim}
W=${1:-0}
T=${T:-32}
VD="$OUT/dw_vectors_${W}_t${T}"
mkdir -p "$VD"
[ -f "$HOME/.elan/env" ] && . "$HOME/.elan/env"
(cd "$ROOT/formal" && lake build i8ref) || exit 1
cosim_gen "$OUT/dw_vectors.log" "$ROOT/formal/.lake/build/bin/i8ref" dw-vectors "$VD" "$W" "$T" || exit 1

SRC="${SRCROOT:-$ROOT/src}"
BIN="$OUT/vl_dw_t${T}${TAG:-}"
ARB=${ARB:-0}; ARBX=""
[ "$ARB" != "0" ] && { BIN="${BIN}_arb"; ARBX="-DPOOL_ARB $SRC/soc/axi_arb_wide.v $ROOT/formal/cosim/lean_arb_monitor.v"; }
# 仿真程序按「源码指纹」复用(cosim_verdict.sh 的 cosim_mvm_stamp:加速器 RTL、cosim 台、宏):只看程序在不在的话,
#   共用输出目录时会拿到别的提交编的旧程序(判据行 PASS 却缺新监视器的行)
if [ ! -x "$BIN/dw" ] || [ "$(cat "$BIN/.src_stamp" 2>/dev/null)" != "$(cosim_mvm_stamp "$ROOT")" ] || [ -n "${REBUILD:-}" ] || [ -n "${SRCROOT:-}" ]; then
  . "$ROOT/src/operator/tb_common/verilator_env.sh" || exit 1
  A="$SRC/operator"
  # 阵列档位的宏照 ops/dw/tb/run_dw_acc.sh(T = 32 时就是 CNN bit 的那一组)
  case $T in
    32) TIER="-DTOUT_T32 -DCI8_TIN_T32 -DTIN_T32 -DCI8_NARROW_ACC -DDRAM_WIDE -DTS_WIDE -DPOOL_T32";;
    16) TIER="-DTOUT_T16 -DCI8_NARROW_ACC -DDRAM_WIDE -DTS_WIDE -DPOOL_T16";;
    *)  TIER="-DCI8_NARROW_ACC -DDRAM_WIDE -DPOOL_T8";;
  esac
  $VERILATOR $VL_COMMON -Wno-lint -Wno-style -Wno-WIDTH -Wno-CASEINCOMPLETE \
    --top-module tb_pool_lean -o dw --Mdir "$BIN" $TIER -DLEAN_DUT_DW -DLEAN_DW_MON -DLEAN_MCIF_NO_2R -DLEAN_MCIF_NO_4R ${EXTRA_DEFS:-} $ARBX \
    +incdir+"$HERE" +incdir+"$A/common" +incdir+"$A/ops/conv" +incdir+"$A/ops/pool" \
    "$ROOT/formal/cosim/tb_pool_lean.v" "$ROOT/formal/cosim/lean_dw_monitor.v" "$ROOT/formal/cosim/lean_dwfetch_monitor.v" "$ROOT/formal/cosim/lean_axi_check.v" "$ROOT/formal/cosim/lean_mcif_monitor.v" \
    "$A/ops/dw/dw_shell.v" "$A/ops/dw/dw_csr.v" "$A/ops/dw/dw_engine.v" "$A/ops/dw/dw_mac_array.v" \
    "$A/common/core/common_core_requant.v" "$A/common/mcif/mcif_rd_1r.v" "$A/common/mcif/mcif_wr_1w.v" \
    "$A/common/misc/common_misc_hs_fifo.v" "$A/common/misc/common_misc_fifo_dff.v" \
    >"$OUT/dw_compile.log" 2>&1 || { echo "=== compile errors ==="; grep -v -i warning "$OUT/dw_compile.log" | head -40; exit 1; }
  cosim_mvm_stamp "$ROOT" >"$BIN/.src_stamp"   # 编成功才写指纹
fi
ALLOK=1; NRUN=0
MULTI=0
[ "${STALLR:-0}" != "0" ] || [ "${STALLW:-0}" != "0" ] || [ "${SEEDS:-1}" != "1" ] && MULTI=1
for sr in ${STALLR:-0}; do
 for sw in ${STALLW:-0}; do
  for sd in ${SEEDS:-1}; do
    NRUN=$((NRUN+1))
    B4OPS=$(cosim_b4ops dw "$VD/dw_ops.txt") || exit 1   # Lean 的旧寄存器号 -> B4 的窗口 + 偏移(csr_legacy.py)
    R=$("$BIN/dw" ${PLUS:-} +ops="$B4OPS" +name=dw +rgap=${RGAP:-1} +rlat=${RLAT:-1} +stallr=$sr +stallw=$sw +seed=$sd | grep -E "LEAN-COSIM|MISMATCH|lean_pool|LEAN-MON|LEAN-AXI|usage|cannot")
    if [ -n "${VERBOSE:-}" ]; then echo "$R"
    elif [ "$MULTI" = 0 ]; then
      echo "$R" | grep -E "MISMATCH" | head -${MAXSHOW:-6}
      echo "$R" | grep -E "lean_pool: op" | grep -v " 0 mismatches, [0-9]* polls$" | head -12
      echo "$R" | grep -E "lean_pool: [0-9]+ ops|LEAN-MON|LEAN-AXI|LEAN-COSIM"
    else
      echo "stallr=$sr stallw=$sw seed=$sd: $(echo "$R" | grep -E "lean_pool: [0-9]+ ops" | sed 's/lean_pool: //; s/ | TOUT.*//') | $(echo "$R" | grep -E "LEAN-MON dw: (PASS|FAIL)" | sed 's/LEAN-MON dw: /monitor /') | $(echo "$R" | grep -E "LEAN-MON dw: calls" | sed 's/.*| skid/skid/; s/ | read cmds.*//') | $(echo "$R" | grep LEAN-COSIM | sed 's/LEAN-COSIM dw: /numeric /')"
    fi
    echo "$R" | grep -q "LEAN-COSIM dw: PASS" || ALLOK=0
    cosim_ops_ok "$R" || ALLOK=0
    if echo "$R" | grep -q "LEAN-MON mcif[rw] .*FAIL"; then ALLOK=0; echo "$R" | grep -B1 "LEAN-MON mcif[rw] .*FAIL" | cut -c1-400 | head -6; fi
    [ -n "${MCIF:-}" ] && echo "$R" | grep "LEAN-MON mcif" | grep -v ": PASS$" | sed 's/tb_[a-z_]*\.//' | cut -c1-360
    echo "$R" | grep -q "LEAN-MON dw: PASS" || ALLOK=0
    if echo "$R" | grep -q "LEAN-MON dwfetch .*FAIL"; then ALLOK=0; echo "$R" | grep "LEAN-MON dwfetch" | sed 's/tb_[a-z_]*\.//' | head -6; fi
    echo "$R" | grep -q "LEAN-MON dwfetch .*: PASS" || ALLOK=0
  done
 done
done
if [ "$NRUN" -gt 1 ]; then
  [ "$ALLOK" = 1 ] && echo "LEAN-COSIM dw matrix: PASS ($NRUN runs)" || echo "LEAN-COSIM dw matrix: FAIL ($NRUN runs)"
fi
cosim_finish dw
