#!/bin/bash
# Stage 5: package vmlinux + dtb into a biRISC-V-bootable ELF via riscv-linux-boot.
# Produces riscv-linux-boot.elf (load @0x80000000) with the SBI bootloader that
# emulates atomics for the biRISC-V (RV32IM) core and provides hvc0 console.
set -e
#   ★2026-09-25:工作区改为真正认 RVROOT(默认还是 ~/rvlinux,行为不变)。
#     此前本脚本把 `~/rvlinux` 写死,而 Makefile 却把 RVROOT 当成可覆盖的 ——
#     `make RVROOT=X` 会克隆到 X、脚本仍去 ~/rvlinux 找,一半听一半不听。
RVROOT="${RVROOT:-$HOME/rvlinux}"
HERE=$(cd "$(dirname "$0")" && pwd)
# SBI 引导器:默认用工程内的 bootloader/,可用 BOOT 环境变量覆盖。
BOOT="${BOOT:-$(cd "$HERE/../bootloader" && pwd)}"
TCBIN=$RVROOT/toolchain/riscv32ima-linux/bin
# TCPREFIX 可用环境变量覆盖(SBI 引导器是裸机代码 -nostdlib -lgcc,裸机 GCC 亦可,如 xPack riscv-none-elf-)。
TCPREFIX="${TCPREFIX:-$TCBIN/riscv32-unknown-linux-gnu-}"
LINUX="${LINUX:-$RVROOT/linux-5.4}"
# DTS:由 build_image.sh 经 DTS 环境变量传入(选定的控制台变体);默认 hvc0。
DTS="${DTS:-$HERE/dts/config32_hvc0.dts}"
LOG="${BOOTIMG_LOG:-$RVROOT/bootimg_build.log}"

cd "$BOOT"
# NB: `make clean` aborts without VMLINUX set (makefile ${error}), so remove the
# generated artifacts by hand - otherwise a stale vmlinux.bin (e.g. left by the
# prebuilt diagnostic) is newer than our vmlinux and make skips the objcopy.
rm -f vmlinux.bin config.dtb riscv-linux-boot.elf
rm -rf obj
echo "== build riscv-linux-boot.elf $(date) ==" | tee "$LOG"
# `|| rc=$?`:在 set -e 下仍能走到下面的失败诊断(否则 make 一失败脚本就直接退出,看不到日志尾)。
rc=0
# 镜像要公开发布:引导器带 -g,调试信息里会有 bootloader/ 与工具链 sysroot 的绝对路径 -> 映射成中性名字。
#   工具链根 = TCPREFIX 所在 bin/ 的上一级(规范路径和 gcc 自己用的 bin/.. 两种写法都映射)。
_TCBIN=$(cd "$(dirname "$TCPREFIX")" && pwd)
_TCROOT=$(cd "$_TCBIN/.." && pwd)
BOOT_CFLAGS="-ffile-prefix-map=$BOOT=bootloader -ffile-prefix-map=$_TCROOT=/toolchain -ffile-prefix-map=$_TCBIN/..=/toolchain"
make \
  BOOT_CFLAGS="$BOOT_CFLAGS" \
  TOOLCHAIN_PREFIX="$TCPREFIX" \
  VMLINUX="$LINUX/vmlinux" \
  DTS_FILE="$DTS" \
  LINUX_DIR="$LINUX" \
  >> "$LOG" 2>&1 || rc=$?
echo "== boot make rc=$rc ==" | tee -a "$LOG"
if [ $rc -eq 0 ] && [ -f riscv-linux-boot.elf ]; then
  ls -la riscv-linux-boot.elf vmlinux.bin config.dtb
  file riscv-linux-boot.elf
  # sanity: the bootloader image itself must contain NO hardware atomics (core has no A)
  n=$("$TCPREFIX"objdump -d obj/*.o 2>/dev/null | grep -cE '\b(amo|lr\.|sc\.)' || true)
  echo "atomic-insn count in bootloader objects: $n"
  echo "BOOTIMG OK"
else
  echo "BOOTIMG FAILED rc=$rc"; tail -25 "$LOG"
  exit 1
fi
