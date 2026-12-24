#!/bin/bash
#-----------------------------------------------------------------
# 一键:编译 Softmax 裸机驱动 + 在 tb_soc_convint8 上跑协同验证。
#
#   tb 负责:生成 $random 输入写进 DRAM、算 $exp golden、读回硬件输出比对。
#   裸机驱动负责:等 tb 填好输入、配 17 个 Softmax 寄存器(250/4)、跑硬件、
#                 写 SMAX_DONE 通知 tb。
#
# 用法:
#   ./build_run_softmax.sh                 编译(若需要)并运行
#   ./build_run_softmax.sh --build-only    只编译,不跑
#   MAX_CYCLES=... ./build_run_softmax.sh  限制最大周期(默认很大,等 250/4 跑完)
#-----------------------------------------------------------------
set -e
# 工具链改用定位器找 —— 仓库里 riscv64-unknown-elf-/riscv-none-elf-(xPack)
#   两套三元组并存,一台机器通常只装一套,写死一个会「缺裸机工具链」直接退出。
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/../../sdk/baremetal" && pwd)/riscv_env.sh" || exit 1
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
# DRAM 位宽档:DRAM_DW=64/128/256 时用对应 Mdir(build_vl_dw128/…),默认 32=build_vl。
DW_SUF=""; [ -n "$DRAM_DW" ] && DW_SUF="_dw$DRAM_DW"
# 阵列档:TOUT_DW=16/32 → tb 用 build_vl_v16/v32(由 build.sh 编),driver 加 -DTOUT 对齐排布。
#   档位约束：**AXI 的 ARLEN/AWLEN 只有 8 位
#     （一笔突发最多 256 拍），超了被 axi_width_resizer 悄悄截掉高位**：
#       INT8 一笔突发 = AXI_BURST_LEN(128) × Tout 字节；Tout=16 时 2048B，
#       降到本台默认的 32-bit DRAM 需 512 拍 → 被截成 256 拍 →
#       下游提前回 RLAST、核要 128 拍只回 64 拍且无 RLAST → 算子饿死、烧到上限。
#     ⇒ 合法边界：**DRAM_DW >= 4*Tout**。Tout=8 配默认 32 恰好顶满（所以只有换档才暴露）；
#       TOUT_DW=16 配 DRAM_DW=64 / 128 / 256 均 `PASS (bit-exact)`。
#     2026-12-09 起 axi_width_resizer 把超过 256 拍的突发拆段(tracker 27),这个组合不再挂死,build.sh 只提示不拦。
#     tb 的 AXI 计数器只在 +PROBE 下累加，不带时打出来的 0 是初值，不代表「没发生」；
#       `PROBE=1 ./build_run_convint8.sh` 带上它。细节见 踩坑总账 §9.43。
TOUT_SUF=""; TOUT_DRVDEF=""
[ -n "$TOUT_DW" ] && { TOUT_SUF="_v$TOUT_DW"; TOUT_DRVDEF="-DTOUT=$TOUT_DW"; }
# 抗辐射模式:driver 需写 CSR38 打开开关
RAD_DRVDEF=""; [ -n "$WT_RAD_ON" ] && RAD_DRVDEF="-DWT_RAD_ON"
WTECC_SUF=""; [ -n "$WT_ECC" ] && WTECC_SUF="_wtecc"; [ -n "$WT_RAD_ON" ] && WTECC_SUF="${WTECC_SUF}on"
# 输入并行度档 TIN_DW:build.sh 建到 build_vl…_ti<N>/,driver 要 -DTIN=<N> 同配。
#   BIN 路径必须含 TIN_SUF,否则传 TIN_DW 会去找/跑错的 Mdir(组合档位没法寻址);
#     driver 同步传 -DTIN。
TIN_SUF=""; TIN_DRVDEF=""
#   TOUT_DW ≥ 32 而没给 TIN_DW 时自动取 TIN_DW = TOUT_DW(阵列要求 Tout ≤ Tin ≤ 2·Tout;build.sh 同一条)
[ -z "$TIN_DW" ] && [ -n "$TOUT_DW" ] && [ "$TOUT_DW" -gt 16 ] && { TIN_DW=$TOUT_DW; export TIN_DW; }
[ -n "$TIN_DW" ] && { TIN_SUF="_ti$TIN_DW"; TIN_DRVDEF="-DTIN=$TIN_DW"; }
BIN="$HERE/build_vl$DW_SUF$TOUT_SUF$TIN_SUF$WTECC_SUF/tb_soc_convint8"
BM="$ROOT/sdk/baremetal"
CC="${RV}gcc"
DRIVER="examples/acc_convint8_driver_hs.c"   # handshake version (tb computes golden)

# 第一个参数 = 功能:convint8(plain,默认) / convint8_res(带 INT8 残差加)
OP="${1:-convint8}"
case "$OP" in
  convint8)     RESDEF=""; NAME=acc_convint8_driver_hs;     TRIG="+CONVINT8" ;;
  convint8_res) RESDEF="-DCI8_RES_MODE=1"; NAME=acc_convint8_res_driver_hs; TRIG="+CONVINT8 +CONVINT8_RES" ;;
  --build-only) RESDEF=""; NAME=acc_convint8_driver_hs;     TRIG="+CONVINT8"; BUILD_ONLY=1 ;;
  *) echo "未知功能: $OP(支持 convint8 / convint8_res)"; exit 1 ;;
esac

command -v $CC >/dev/null || { echo "缺裸机工具链: sudo apt install -y gcc-riscv64-unknown-elf"; exit 1; }

# 1) 编译裸机驱动 -> ELF -> hex(plain 与 res 用不同 ELF/HEX 名)
OUT="$BM/build"; mkdir -p "$OUT"
ELF="$OUT/$NAME.elf"; HEX="$OUT/$NAME.hex"
echo "== 编译裸机驱动 $DRIVER $RESDEF =="
$CC -march=rv32ima_zicsr -mabi=ilp32 -mcmodel=medany -O2 -ffreestanding -nostdlib \
    $RESDEF $TOUT_DRVDEF $TIN_DRVDEF $RAD_DRVDEF -Wall -T "$BM/link.ld" \
    "$BM/crt0.S" "$BM/$DRIVER" -o "$ELF" -lgcc
"${RV}size" "$ELF" 2>/dev/null || true
python3 "$ROOT/scripts/make_hex.py" "$ELF" "$HEX" 0x80000000 >/dev/null

# 2) 编译 tb(若没编过)
[ -x "$BIN" ] || ( cd "$HERE" && ./build.sh )

[ "$BUILD_ONLY" = "1" ] && { echo "(仅编译:tb=$BIN, hex=$HEX)"; exit 0; }

# 3) 跑:+CONVINT8[_RES] 触发 tb 协同验证;裸机驱动当 IMAGE 启动
: > "$OUT/.in.txt"
# PROBE=1 ./build_run_convint8.sh → 传 +PROBE。那一整组 AXI/读写侧计数器只在 +PROBE 下累加,
#   不传时打出来的 0 是初值,不代表「没发生」(踩坑总账 §9.43)。
PROBE_ARG=""; [ -n "$PROBE" ] && PROBE_ARG="+PROBE"
ARGS="+IMAGE=$HEX +INPUT=$OUT/.in.txt $TRIG $PROBE_ARG +MAX_CYCLES=${MAX_CYCLES:-2000000000}"
echo "=================================================================="
echo " ConvInt8 协同验证($OP):tb 生成输入+golden+比对,裸机驱动加速器"
echo "=================================================================="
cd "$HERE"; exec stdbuf -o0 "$BIN" $ARGS
