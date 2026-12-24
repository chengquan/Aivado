#!/bin/bash
# ts_linux(ISA28/双算子导出 bit 版)重编配方——三个配对纪律一次说清:
#  ① 权重 blob 与 layout 必须同批:-DVOCAB_PRUNE ↔ ts_weights_prune*.bin
#     (7-15 旧二进制配 7-18 blob = segfault 血案,勿直接用 build/ts_linux)
#  ② CSR 窗口三方同配:主线 acc_operator.h 是五算子布局(ELEM=2/MATRIX=3),
#     matrix+elem 双算子导出 bit 是 MATRIX=0/ELEM=1 → 须补丁副本
#  ③ 产物须 isa28.py transcode --lenient(glibc 内嵌 RVV mem* 死代码留原)
set -e
HERE=$(cd "$(dirname "$0")" && pwd); ROOT=$(cd "$HERE/../../../.." && pwd)
#   ★2026-09-25:Linux 侧工具链改成可覆盖(与 sdk/linux/ 的两个脚本同一写法),
#     原先写死开发机布局 ~/rvlinux/...,别人照文档跑只会得到「缺工具链」。
RVLINUX="${RVLINUX:-$HOME/rvlinux}"
CC="${CC:-$RVLINUX/toolchain/riscv32ima-linux/bin/riscv32-unknown-linux-gnu-gcc}"
W=$(mktemp -d)
cp -r "$ROOT/sdk/linux" "$W/sdkl"
sed -i 's/#define ACC_WIN_ELEM    ACC_WIN(2)/#define ACC_WIN_ELEM    ACC_WIN(1)/;
        s/#define ACC_WIN_MATRIX  ACC_WIN(3)/#define ACC_WIN_MATRIX  ACC_WIN(0)/' "$W/sdkl/acc_operator.h"
"$CC" -march=rv32ima -mabi=ilp32 -O2 -static -Wall -DVOCAB_PRUNE \
      "$W/sdkl/examples/ts_linux.c" -o "$W/ts_linux"
python3 "$ROOT/tools/isa28/isa28.py" transcode "$W/ts_linux" "${1:-ts_linux_isa28}" --lenient
rm -rf "$W"
echo "OK: ${1:-ts_linux_isa28}(打盘用 tools/isa28 同款 newc cpio,@0x82000000)"
