#!/bin/bash
#
# ┌──────────────────────────────────────────────────────────────────────────┐
# │ ⚠ 这是【阶段一】脚本:窗口只到 _etext(约 4KB),仅保护 bootloader。      │
# │   内核在 0x80400000,窗口够不到 → 走透传路径 → 必然报                    │
# │   "Invalid opcode @ 0x80400000"。这是既定状态,不是回归。                │
# │                                                                          │
# │ 要跑 ISA-28 + Linux 全系统,用:                                          │
# │   fpga/genesys2/scripts/isa28/{stage_ts_isa28.sh,                        │
# │                               build_ts_linux_isa28.sh,                   │
# │                               build_ts_isa28.tcl}                        │
# │   窗口 0x80000000..0x84000000,已真硅跑通(commit d6bc589)。            │
# │ 详见 docs/ISA28-脚本选型-别跑错.md                                       │
# └──────────────────────────────────────────────────────────────────────────┘
#-----------------------------------------------------------------
# run_linux_isa28.sh —— Linux + ISA28(固件窗口加固)全流程
#
#   阶段目标:SBI bootloader 转码保护(窗口 0x80000000.._etext),
#   内核/用户态透传共存 → 完整 Linux 在 ISA28 硬件上启动。
#   (全系统转码——内核 vmlinux+rootfs——是下一阶段,见 docs/ISA28*.md)
#
#   步骤:
#    ① 重建 bootloader(rodata 已移出 .text,custom.ld 已改)
#    ② 转码 bootloader .text(嵌 SECDED)
#    ③ 基线自检:未转码新 bootloader 在基线 SoC 上启动(验证 lds 改动无害)
#    ④ 构建窗口版 ISA28 SoC(窗=bootloader .text)
#    ⑤ ISA28 SoC + 转码 bootloader 启动 Linux,对比 ③ 输出
#    ⑥ (选)往 bootloader 区注 1 bit 错:基线死 vs ISA28 照常启动
#-----------------------------------------------------------------
set -e
HERE=$(cd "$(dirname "$0")" && pwd)
#   工具链三元组走 sdk/baremetal/riscv_env.sh($RV 前缀,两套三元组都认):
#     `TOOLCHAIN_PREFIX="${RV}"` 和 `"${RV}nm"/readelf/objdump` 都用它,只装 xPack 的机器上也走得通。
. "$ROOT/sdk/baremetal/riscv_env.sh" || exit 1
ROOT=$(cd "$HERE/../.." && pwd)
BOOT="$ROOT/bootloader"
# Linux 到 shell 约需 7 亿周期(参考 docs/加速器-Linux运行与调试.md 的
#   INPUT_DELAY=720M);300M 只够内核早期启动、控制台尚未注册,日志只有横幅——别误判死机。
CYC="${MAX_CYCLES:-900000000}"

echo "== ① 重建 bootloader(勿 make clean——会删 vendored vmlinux.bin!) =="
cd "$BOOT"
rm -rf obj
make TOOLCHAIN_PREFIX="${RV}" VMLINUX=vmlinux.bin \
     DTS_FILE=config.dtb LINUX_DIR=. ELF_NAME=riscv-linux-boot-isa28pre.elf
"${RV}objdump" -h riscv-linux-boot-isa28pre.elf | sed -n 5,10p

echo "== ② 转码 bootloader .text =="
python3 "$ROOT/tools/isa28/isa28.py" transcode \
    riscv-linux-boot-isa28pre.elf riscv-linux-boot-isa28.elf
ETEXT=$("${RV}nm" riscv-linux-boot-isa28pre.elf | awk '/ _etext/{print $1}')
echo "   保护窗口 = 0x80000000 .. 0x$ETEXT"

echo "== 生成两份 DRAM 镜像 =="
cd "$HERE"
python3 "$ROOT/scripts/make_hex.py" "$BOOT/riscv-linux-boot-isa28pre.elf" image_linux_base.hex  0x80000000
python3 "$ROOT/scripts/make_hex.py" "$BOOT/riscv-linux-boot-isa28.elf"    image_linux_isa28.hex 0x80000000

echo "== ③ 基线自检(新 bootloader,未转码,基线 SoC)=="
[ -x build_vl/tb_soc ] || EXTRA_DEF="+define+UART_BIT_DIV=24" ./build.sh
timeout 3600 ./build_vl/tb_soc +IMAGE=image_linux_base.hex +MAX_CYCLES=$CYC \
    2>&1 | tee linux_base.log | tail -20

echo "== ④ 构建窗口版 ISA28 SoC(覆盖 build_vl_isa28)=="
EXTRA_DEF="+define+UART_BIT_DIV=24 +define+ISA28 +define+ISA28_WIN_BASE=32'h80000000 +define+ISA28_WIN_END=32'h$ETEXT" ./build.sh

echo "== ⑤ ISA28 SoC + 转码 bootloader 启动 Linux =="
timeout 3600 ./build_vl_isa28/tb_soc +IMAGE=image_linux_isa28.hex +MAX_CYCLES=$CYC \
    2>&1 | tee linux_isa28.log | tail -20

echo "== 输出对比(应一致)=="
diff <(grep -a '^\[' linux_base.log; grep -a 'Linux version\|login\|Welcome' linux_base.log) \
     <(grep -a '^\[' linux_isa28.log; grep -a 'Linux version\|login\|Welcome' linux_isa28.log) \
     && echo "★ 基线与 ISA28 启动输出一致" || echo "(输出有差异,人工比对 linux_base.log / linux_isa28.log)"

echo "== ⑥(选)bootloader 区注 1 bit 错,ISA28 应照常启动 =="
python3 - <<'EOF'
import re
lines = open('image_linux_isa28.hex').read().splitlines()
n = -1
for i, ln in enumerate(lines):
    if re.fullmatch(r'[0-9a-fA-F]{8}', ln.strip()):
        n += 1
        if n == 16:                      # 0x80000040:引导早期必经代码
            lines[i] = '%08x' % (int(ln, 16) ^ (1 << 4))
            print('注错 @0x80000040: bit4 翻转')
            break
open('image_linux_isa28_flip.hex', 'w').write('\n'.join(lines) + '\n')
EOF
timeout 3600 ./build_vl_isa28/tb_soc +IMAGE=image_linux_isa28_flip.hex +MAX_CYCLES=$CYC \
    2>&1 | tail -6
echo "★ 上面若正常出现内核启动信息 = 固件区单 bit 翻转被硬件实时纠正"
