#!/bin/bash
#-----------------------------------------------------------------
# 一键:编译 conv 裸机驱动 + 在 tb_soc_conv 上跑协同验证(FP16 feature × INT4 权重 + 残差)。
#
#   tb 负责:往 DRAM 填 feature / 6-D 打包的 INT4 权重 / res,算 golden,读回硬件输出比对。
#   驱动负责:等 tb 填好(HS_INPUT_READY 邮箱),配 conv 的 CSR,跑硬件,写 HS_DONE 通知 tb。
#
#   用法:
#     ./build_run_conv.sh                    编译(若需要)并运行
#     ./build_run_conv.sh --build-only       只编译
#     TOUT_DW=16 DRAM_DW=256 ./build_run_conv.sh   指定阵列档/DRAM 位宽(各档独立 build 目录)
#     MAX_CYCLES=... ./build_run_conv.sh      限制最大周期
#
#   本脚本照 tb_soc_convres 的 runner 写,差别只有触发 plusarg 是 +CONV(不是 +CONVRES)。
#   本 tb 与 tb_soc_convres 守住两处 RTL 约定(任一处坏了都会跑到 MAX_CYCLES):
#     ①ops/conv 的 AXI_BURST_LEN 必须与它自己的写客户端 mcif_wr_1w(128)一致,否则写请求包的
#       cmd 字段被移位 → 算子只流 W、一个 AW 都不发;
#     ②共享 axi_xbar_Nto1 的 M_AWVALID/S_AWREADY 必须含 wr_any,否则主口 0 的 AW 被转发下去又被回
#       AWREADY 吃掉,却不进 wr_busy → S_WREADY 恒 0 → W 永远发不出去。
#     判据 result small error。定位过程与 A/B 证据:踩坑总账 §9.26。
#     带 PROBE=1 跑可以看到逐级 vld/rdy 成交计数(排查回压的正确姿势)。
#     FP16 conv 不在任何交付 bit 里(15 个 build_*.tcl 全部 +define+DISABLE_CONV)。
#-----------------------------------------------------------------
set -e
# 工具链定位器:仓库里 riscv64-unknown-elf- / riscv-none-elf-(xPack)两套三元组并存。
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/../../sdk/baremetal" && pwd)/riscv_env.sh" || exit 1
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
# DRAM 位宽档:DRAM_DW=64/128/256 → build_vl_dw<N>,默认 32 → build_vl。
DW_SUF=""; [ -n "$DRAM_DW" ] && DW_SUF="_dw$DRAM_DW"
# 阵列档:TOUT_DW=16/32 → build_vl_v<N>(由 build.sh 编),驱动加 -DTOUT 对齐排布。
#   tb_soc_conv.v 的 CR_TOUT 注释写明配套关系是「driver -DTOUT=16 + 生成器 .CONV_TOUT(16)」,
#     所以档位要么两边都给、要么两边都不给,别只给一边。
TOUT_SUF=""; TOUT_DRVDEF=""
[ -n "$TOUT_DW" ] && { TOUT_SUF="_v$TOUT_DW"; TOUT_DRVDEF="-DTOUT=$TOUT_DW"; }
BIN="$HERE/build_vl$DW_SUF$TOUT_SUF/tb_soc_conv"
BM="$ROOT/sdk/baremetal"
CC="${RV}gcc"
DRIVER="examples/acc_convres_driver_hs.c"   # 与 convres 同一份驱动(tb 算 golden)
# 必须 -DCONV_RES_MODE=0:tb_soc_conv 的 golden 是【纯 conv,不加残差】(tb_soc_convres 的
#   golden 才多一行 "+ residual")。驱动默认 CONV_RES_MODE=1 会让硬件做 ResAdd → 逐元素对不上
#   (报 "result mismatch",不是挂死)。
MODE_DEF="-DCONV_RES_MODE=0"
NAME=acc_convres_driver_hs

command -v $CC >/dev/null || { echo "缺裸机工具链(riscv_env.sh 没找到)"; exit 1; }

# 1) 编译裸机驱动 -> ELF -> hex
OUT="$BM/build"; mkdir -p "$OUT"
ELF="$OUT/$NAME.elf"; HEX="$OUT/$NAME.hex"
echo "== 编译裸机驱动 $DRIVER $TOUT_DRVDEF =="
$CC -march=rv32ima_zicsr -mabi=ilp32 -mcmodel=medany -O2 -ffreestanding -nostdlib \
    $TOUT_DRVDEF $MODE_DEF -Wall -T "$BM/link.ld" \
    "$BM/crt0.S" "$BM/$DRIVER" -o "$ELF" -lgcc
"${RV}size" "$ELF" 2>/dev/null || true
python3 "$ROOT/scripts/make_hex.py" "$ELF" "$HEX" 0x80000000 >/dev/null

# 2) 编译 tb(若没编过)
[ -x "$BIN" ] || ( cd "$HERE" && ./build.sh )

[ "$1" = "--build-only" ] && { echo "(仅编译:tb=$BIN, hex=$HEX)"; exit 0; }

# 3) 跑:+CONV 触发 tb 的协同验证;裸机驱动当 IMAGE 启动
: > "$OUT/.in.txt"
ARGS="+IMAGE=$HEX +INPUT=$OUT/.in.txt +CONV +MAX_CYCLES=${MAX_CYCLES:-2000000000}"
[ -n "$PROBE" ] && ARGS="$ARGS +PROBE"      # PROBE=1 打 AXI/FSM 诊断探针
echo "=================================================================="
echo " conv 协同验证:tb 生成 feature/INT4 权重/res + golden,驱动跑硬件"
echo " tb=$BIN"
echo "=================================================================="
cd "$HERE"; exec stdbuf -o0 "$BIN" $ARGS
