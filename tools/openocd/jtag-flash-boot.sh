#!/bin/bash
#-----------------------------------------------------------------
# jtag-flash-boot.sh —— 端到端验证真机 flow:
#   OpenOCD 经 JTAG 把裸机程序烧进 QSPI flash -> "重启" -> 从 flash 引导跑起来。
#
# 仿真里没法真断电重启,用【门铃】:OpenOCD 烧完 flash 后经 SBA 往保留地址写
# magic,tb(+JTAGFLASHBOOT)监测到就软复位 -> 引导器从【刚烧的】flash 重新拷到
# DRAM -> CPU 跑真程序 -> UART 打印。
#
# 用法:  ./tools/openocd/jtag-flash-boot.sh [示例名,默认 helloworld]
#-----------------------------------------------------------------
set -e
#   ★2026-09-25:工具链用 sdk/baremetal/riscv_env.sh 定位 —— 原先写死主流三元组,
#     而装 xPack 的机器上一律跑不起来(同 tools/isa28/isa28.py 那个坑)。
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/../../sdk/baremetal/riscv_env.sh" || exit 1

HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
SOC="$ROOT/tb/tb_soc"
SEL="${1:-helloworld}"
SDK="$ROOT/sdk/baremetal"
CC="${RV}gcc"

# 1) 编译裸机程序(链接 0x80000000)-> .bin(给 OpenOCD flash write_bank 烧)
echo "== 编译 $SEL.c -> bin =="
mkdir -p "$SDK/build"
$CC -march=rv32ima_zicsr -mabi=ilp32 -mcmodel=medany -O2 -ffreestanding -nostdlib -Wall \
    -T "$SDK/link.ld" "$SDK/crt0.S" "$SDK/examples/$SEL.c" -o "$SDK/build/$SEL.elf" -lgcc
"${RV}objcopy" -O binary "$SDK/build/$SEL.elf" "/tmp/$SEL.bin"

# 2) 起仿真:+JTAGFLASHBOOT(boot_mode=0,flash 空、DRAM 空,等 OpenOCD 烧)+ JTAG
[ -x "$SOC/build_vl/tb_soc" ] || (cd "$SOC" && ./build.sh)
echo "== 起仿真(+JTAGFLASHBOOT +JTAG)=="
( cd "$SOC" && JTAG=9999 stdbuf -o0 ./build_vl/tb_soc +JTAGFLASHBOOT +JTAG=9999 \
    +IMAGE=__none__.hex +MAX_CYCLES=2000000000 ) > /tmp/jfb_soc.log 2>&1 &
SIM=$!
sleep 7

# 3) OpenOCD:probe -> 烧 flash -> ndmreset(标准系统软复位,取代门铃)
echo "== OpenOCD:经 JTAG 烧 $SEL.bin 进 flash,再发 ndmreset 触发系统软复位 =="
cat > /tmp/jfb.tcl <<TCL
flash probe qspi0
flash write_bank qspi0 /tmp/$SEL.bin 0x0
echo "--- flash 已烧,发 ndmreset(标准 dmcontrol.ndmreset,不用门铃)---"
ndm_reset
shutdown
TCL
openocd -f "$ROOT/tools/openocd/aivado.cfg" -f /tmp/jfb.tcl >> /tmp/jfb_soc.log 2>&1 || true

# 4) 等软复位后引导器拷 4KB + CPU 跑 + UART 串行输出(较慢)
echo "== 等从 flash 引导 + CPU 跑起来(拷 4KB + 串行输出,约 1 分钟)=="
for i in $(seq 1 80); do
    grep -q "Hello\|====" /tmp/jfb_soc.log && break
    sleep 1
done
echo "================= flow 结果 ================="
grep -iE "门铃|引导|拷贝|Hello|====" /tmp/jfb_soc.log || echo "(未见输出,看 /tmp/jfb_soc.log)"
kill $SIM 2>/dev/null || true
echo "============================================="
