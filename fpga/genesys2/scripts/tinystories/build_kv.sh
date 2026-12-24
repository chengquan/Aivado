#!/bin/bash
#-----------------------------------------------------------------
# build_kv.sh —— 编译 TinyStories 板级裸机程序(链接 0x80000000,loader --go 灌进去跑)。
#
# 用法:
#   ./build_kv.sh <name> "<-D 开关>"
#
# ★当前交付版(genesys2_wtbuf17.bit 配套):
#   ./build_kv.sh ts_pfrow "-DTOUT=16 -DTS_CHAT -DKV_CACHE -DKV_CACHE_DIRECT -DQ_ROW1 -DPREFILL_ROWWISE -DVOCAB_PRUNE -DRED_MAX=512 -DTILE_GAP_OFF"
#
# 输出 build/<name>.bin。拷到烧录机(Windows C:\qsoc_fpga\tinystories\ 或直连),
# 用 send_image.py --load <name>.bin@0x80000000 --go,或 chat_tinystories.py --prog 灌。
#
# 前置:riscv64-unknown-elf-gcc(rv32ima)。权重需先 export+pack(见 models/,产 ts_layout_prune.h)。
#-----------------------------------------------------------------
set -e
HERE=$(cd "$(dirname "$0")" && pwd)
# 仓库根 = 本脚本上溯 3 层(fpga/genesys2/scripts/tinystories → 根)
ROOT=$(cd "$HERE/../../../.." && pwd)
#   ★2026-09-25:工具链用 sdk/baremetal/riscv_env.sh 定位(两套三元组都认)。
#     原先写死 riscv64-unknown-elf-gcc,只装 xPack 的机器上一律「缺 riscv 工具链」退出。
. "$ROOT/sdk/baremetal/riscv_env.sh" || exit 1
BM="$ROOT/sdk/baremetal"
CC="${CC:-${RV}gcc}"
OUT="${OUT:-$HERE/build}"     # 默认输出到本目录 build/;可 OUT=... 覆盖
mkdir -p "$OUT"

GCCFLAGS="-march=rv32ima_zicsr -mabi=ilp32 -mcmodel=medany -O2 -ffreestanding -nostdlib -Wall -T $BM/link.ld"

build_one() {
  local name="$1"; shift
  local defs="$*"
  echo "== build $name : $defs =="
  $CC $GCCFLAGS $defs "$BM/crt0.S" "$BM/examples/acc_tinystories.c" -o "$OUT/$name.elf" -lgcc
  "${RV}size" "$OUT/$name.elf" 2>/dev/null || true
  "${RV}objcopy" -O binary "$OUT/$name.elf" "$OUT/$name.bin"
  echo "   -> $OUT/$name.bin ($(stat -c%s "$OUT/$name.bin") 字节)"
}

if [ -n "$1" ]; then
  build_one "$1" "${2:-}"
  exit 0
fi

cat <<'USAGE'
用法: ./build_kv.sh <name> "<-D 开关>"

★交付版(配 genesys2_wtbuf17.bit):
  ./build_kv.sh ts_pfrow "-DTOUT=16 -DTS_CHAT -DKV_CACHE -DKV_CACHE_DIRECT -DQ_ROW1 -DPREFILL_ROWWISE -DVOCAB_PRUNE -DRED_MAX=512 -DTILE_GAP_OFF"

开关说明:
  TOUT=16          Tout16 阵列档(须与 bit 的 MATRIX_TOUT_T16 匹配)
  TS_CHAT          交互聊天版(UART 收 prompt 流式回吐)
  KV_CACHE         KV cache decode(O(n))
  KV_CACHE_DIRECT  K/V 加速器直写 cache(消 kv_put 搬数)
  Q_ROW1           Q 真 1 行 QK(免 CPU 拷贝,不哑读)
  PREFILL_ROWWISE  逐行 prefill(根治长 prompt 方阵挂死,支持任意长 prompt)
  VOCAB_PRUNE      裁词表 lm_head(配 ts_layout_prune.h + ts_weights_prune.bin)
  RED_MAX=512      权重缓存深度(须与 bit 的 s_WT_BUF_LOG2BITS=17 → 512 行匹配)
  TILE_GAP_OFF     关 tile 间隔垫片(提速)
USAGE
