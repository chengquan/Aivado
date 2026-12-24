#!/bin/bash
#-----------------------------------------------------------------
# run_stage2.sh —— 阶段②(DDR3+UART装载器)一键构建 → genesys2_linux.bit
# 前置:gen_ips.tcl 已生成过 ip_repo(MIG/axi_cdc);OPS 默认 pool。
# 用法: ./run_stage2.sh [--stage-only]
# 上板后: python3 send_image.py --port COMx --baud 2000000 \
#            --test 0x80000000:0x100000 \
#            --load linux_0_0x80000000.bin@0x80000000 \
#            --load linux_1_0x80400000.bin@0x80400000 \
#            --load linux_2_0x83000000.bin@0x83000000 --go 0x80000000
#-----------------------------------------------------------------
set -e
HERE=$(cd "$(dirname "$0")" && pwd)
FPGA=$(cd "$HERE/.." && pwd)
ROOT=$(cd "$FPGA/../.." && pwd)
S1="${S1:-/mnt/c/qsoc_fpga/stage1}"
S2="${S2:-/mnt/c/qsoc_fpga/stage2}"
#   ★2026-09-25:工具链用 sdk/baremetal/riscv_env.sh 定位(两套三元组都认)。
#     原先写死 riscv64-unknown-elf-gcc,只装 xPack 的机器上一律「缺 riscv 工具链」退出。
. "$ROOT/sdk/baremetal/riscv_env.sh" || exit 1
CC="${RV}gcc"

[ -d "$S2/ip_repo/mig_ddr3" ] || { echo "缺 IP:先在 $S2 跑 gen_ips.tcl"; exit 1; }
[ -d "$S1/rtl" ] || { echo "缺导出 RTL:先跑 ./run_stage1_bringup.sh --stage-only"; exit 1; }

echo "== [1/3] 编装载器 → 256bit ROM hex =="
$CC -march=rv32ima_zicsr_zifencei -mabi=ilp32 -mcmodel=medany -O2 -ffreestanding -nostdlib \
    -Wall -T "$FPGA/sw/link_rom.ld" "$ROOT/sdk/baremetal/crt0.S" "$FPGA/sw/loader.c" \
    -o "$S2/loader.elf" -lgcc
python3 "$ROOT/scripts/make_hex.py" "$S2/loader.elf" "$S2/loader32.hex" 0x8F000000 >/dev/null
python3 "$HERE/hex32to256.py" "$S2/loader32.hex" "$S2/loader_init.hex"

echo "== [2/3] 摆 staging =="
rm -rf "$S2/rtl"; cp -r "$S1/rtl" "$S2/rtl"; cp "$S1/rtl.f" "$S2/"
mkdir -p "$S2/fpga_rtl"
cp "$FPGA/rtl/axi4_bram.v" "$FPGA/rtl/axi_router2.v" "$FPGA/rtl/genesys2_top_ddr.v" "$S2/fpga_rtl/"
cp "$FPGA/constrs/genesys2_stage2.xdc" "$FPGA/scripts/build_stage2.tcl" "$S2/"
python3 "$HERE/elf2regions.py" "$ROOT/image/biriscv-linux-5.4-hvc0.elf" "$S2/linux" | tail -1

[ "$1" = "--stage-only" ] && { echo "staging 就绪: $S2"; exit 0; }

echo "== [3/3] Vivado(含 MIG,约 30-60 分钟)=="
cd "$S2"
#   ★2026-09-25:Vivado 的 Windows 侧路径改成可覆盖(VIVADO_WIN=),原先写死开发机的。
#     同目录的 run_stage1_bringup.sh 早就用 ${VIVADO:-...} 了,这条没跟上。
VIVADO_WIN="${VIVADO_WIN:-C:\AMDDesignTools\2025.2\Vivado\bin\vivado.bat}"
/mnt/c/Windows/System32/cmd.exe /c "$VIVADO_WIN -mode batch -source build_stage2.tcl -log vivado.log -journal vivado.jou"
grep -E 'WNS =|bitstream =' vivado.log | tail -2
