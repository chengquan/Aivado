#!/bin/bash
#-----------------------------------------------------------------
# xip-resume.sh —— 真机 flow:OpenOCD 经 JTAG 烧 flash,再【直接 resume 到 XIP 入口】
#   让 CPU 从片外 QSPI flash 原地(0xEB 四线)取指执行。无门铃、无软复位 —— 就是
#   "烧完 flash 用 OpenOCD 把 PC 指过去"。等价真机的 `reset halt -> 烧 -> resume`。
#
#   flow:
#     1) 仿真起来:CPU 复位停在 DRAM 自旋(j .),保持干净 M 态(+XIPRESUME)。
#     2) OpenOCD: dbg_halt -> flash write_bank 烧 XIP 程序 -> 设 dpc=0xA0000000 -> dbg_resume。
#     3) CPU 从 XIP 区取指执行,UART 打印。
#
#   用法:  ./tools/openocd/xip-resume.sh [xip示例名,默认 xip_helloworld]
#-----------------------------------------------------------------
set -e
#   ★2026-09-25:工具链用 sdk/baremetal/riscv_env.sh 定位 —— 原先写死主流三元组,
#     而装 xPack 的机器上一律跑不起来(同 tools/isa28/isa28.py 那个坑)。
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/../../sdk/baremetal/riscv_env.sh" || exit 1

HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
SOC="$ROOT/tb/tb_soc"
SDK="$ROOT/sdk/baremetal"
SEL="${1:-xip_helloworld}"
CC="${RV}gcc"

# 1) 编译 XIP 程序(链接 0xA0000000)-> .bin
echo "== 编译 $SEL.c (XIP, 链接 0xA0000000) -> bin =="
mkdir -p "$SDK/build"
$CC -march=rv32ima_zicsr -mabi=ilp32 -mcmodel=medany -O2 -ffreestanding -nostdlib -Wall \
    -T "$SDK/link_xip.ld" "$SDK/crt0_xip.S" "$SDK/examples/$SEL.c" -o "$SDK/build/$SEL.elf" -lgcc
"${RV}objcopy" -O binary "$SDK/build/$SEL.elf" "/tmp/$SEL.bin"

# 2) 起仿真:+XIPRESUME(CPU 复位自旋 DRAM,干净 M 态;flash 空,等 OpenOCD 烧)+ JTAG
[ -x "$SOC/build_vl/tb_soc" ] || (cd "$SOC" && ./build.sh)
echo "== 起仿真(+XIPRESUME +JTAG)=="
( cd "$SOC" && JTAG=9999 stdbuf -o0 ./build_vl/tb_soc +XIPRESUME +JTAG=9999 \
    +IMAGE=__none__.hex +MAX_CYCLES=2000000000 ) > /tmp/xipr_soc.log 2>&1 &
SIM=$!
sleep 7

# 3) OpenOCD:halt -> 烧 flash -> 设 dpc=0xA0000000 -> resume
echo "== OpenOCD:halt -> 烧 $SEL.bin 进 flash -> 设 PC=0xA0000000 -> resume =="
cat > /tmp/xipr.tcl <<TCL
dbg_halt
flash probe qspi0
flash write_bank qspi0 /tmp/$SEL.bin 0x0
echo "--- 设 dpc=0xA0000000 -> resume(CPU 从 flash XIP 区原地取指)---"
dbg_csr_write 0x07b1 0xA0000000
dbg_resume
shutdown
TCL
openocd -f "$ROOT/tools/openocd/aivado.cfg" -f /tmp/xipr.tcl >> /tmp/xipr_soc.log 2>&1 || true

# 4) 等 CPU 从 XIP 跑 + UART 串行输出(较慢)
echo "== 等 CPU 从 0xA0000000 XIP 取指执行 + 串行输出(约 1 分钟)=="
for i in $(seq 1 80); do
    grep -aq "Hello\|====\|跑起来" /tmp/xipr_soc.log && break
    sleep 1
done
echo "================= flow 结果(UART)================="
# UART 串行输出会和 [tb_soc]/[probe] 日志交错,这里把串行字符单独捞出
grep -av "^\[tb_soc\]\|^\[probe\]\|^\[jtag\|^\[axi\|^Info\|^%Warning\|^----\|^=" /tmp/xipr_soc.log | grep -a "." | head
kill $SIM 2>/dev/null || true
echo "================================================="
