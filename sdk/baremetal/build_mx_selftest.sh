#!/bin/bash
# build_mx_selftest.sh -- MX 算子自测固件。数据头文件由 models/mx/mx_fw_gen.py 现生成(不进仓库)。
#   bash sdk/baremetal/build_mx_selftest.sh BOARD   → build/acc_mx_selftest_board.bin(板上,经装载器跑)
#   bash sdk/baremetal/build_mx_selftest.sh SIM     → build/acc_mx_selftest_sim.hex(tb/tb_soc_mvm 的 +IMAGE)
#   bash sdk/baremetal/build_mx_selftest.sh BOARD_NV → build/acc_mx_selftest_nv_board.bin(另有 NVFP4 的用例,
#     要编进 NVFP4 的 bit zcu102_llm_mx_nv_pso.bit;清单 models/deploy/mx_selftest_nv.json);SIM_NV 同理
#   bash sdk/baremetal/build_mx_selftest.sh BOARD_F6 → build/acc_mx_selftest_f6_board.bin(另有 MXFP6 E2M3 的用例,
#     要编进 MXFP6 的 bit zcu102_llm_mx_f6_pso.bit;清单 models/deploy/mx_selftest_f6.json);SIM_F6 同理
#   模式只用第 1 个参数表示(scripts/check_firmware_md5.py 只取第 1 个参数,第 2 个换成它自己的产物目录)。
set -e
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
MODE=${1:-BOARD}
EXTRA=""; TAG=""   # EXTRA:数据生成器多生成的那一组用例(nv / f6)
case "$MODE" in
    *_NV) MODE=${MODE%_NV}; EXTRA=nv; TAG=nv_ ;;   # *_NV = 带 NVFP4 的用例
    *_F6) MODE=${MODE%_F6}; EXTRA=f6; TAG=f6_ ;;   # *_F6 = 带 MXFP6 E2M3 的用例
esac
# 权重流布局跟着 bit 的读口走:板上的 MX bit(BOARD / BOARD_NV / BOARD_F6,交付的和研究的,2026-12-09 起)读口都是 512 位;
#   仿真(SIM,src/operator/ops/mx/tb/run_mx_soc.sh 的整片 SoC 台,MX 读口缺省 256)还是 256 位。
#   环境变量 MX_DW 可以覆盖(models/mx/mx_fw_gen.py 读它)。
if [ -z "${MX_DW:-}" ]; then
    if [ "$MODE" = BOARD ]; then export MX_DW=512; else export MX_DW=256; fi
fi
XROOT="$HOME/opt/xpack-riscv-none-elf-gcc-14.2.0-3"
CC="$XROOT/bin/riscv-none-elf-gcc"; OC="$XROOT/bin/riscv-none-elf-objcopy"
[ -x "$CC" ] || { echo "缺 RISC-V 工具链(见 build_qwen.sh 的安装说明)"; exit 1; }
# 可选第二个参数 = 产物目录的上一级(默认 build/;自检用它编到临时目录,见 build_qwen.sh 的同名说明)。
OUT="${2:-$HERE/build}/mx"; mkdir -p "$OUT"
# python3 在 Windows 的 Git Bash 里常常是应用商店的占位符(一运行就报 "Python was not found");先试 python3,不行用 python。
PY=python3; "$PY" -c "import sys" >/dev/null 2>&1 || PY=python
"$PY" "$ROOT/models/mx/mx_fw_gen.py" "$OUT/mx_selftest_data.h" $EXTRA
m=$(echo "$MODE" | tr 'A-Z' 'a-z')
ELF="$OUT/acc_mx_selftest_$TAG$m.elf"; BIN="$OUT/acc_mx_selftest_$TAG$m.bin"
$CC -march=rv32ima_zicsr -mabi=ilp32 -mcmodel=medany -O2 -ffreestanding -nostdlib \
    -fno-strict-aliasing -Wall -Wno-int-to-pointer-cast -DINVAL_FENCE -D$MODE -I"$OUT" \
    -T "$HERE/link.ld" "$HERE/crt0.S" "$HERE/examples/acc_mx_selftest.c" -o "$ELF" -lgcc
$OC -O binary "$ELF" "$BIN"
[ "$MODE" = SIM ] && "$PY" "$ROOT/scripts/make_hex.py" "$ELF" "$OUT/acc_mx_selftest_${TAG}sim.hex" 0x80000000 >/dev/null
echo "== OK -> $BIN ($(wc -c < "$BIN") bytes) =="
