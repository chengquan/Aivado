#!/bin/bash
# 纯净基线:ISA28 同款 config(关MODULES等+initmem保护)但不转码,①③重跑。
set -e
#   ROOT 从本文件位置推出来，工作目录用 ${SCRATCH:-/tmp/isa28-linux}（可覆盖），不写死任何机器上的路径。
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
#   工具链三元组走 sdk/baremetal/riscv_env.sh($RV 前缀,两套三元组都认):
#     `TOOLCHAIN_PREFIX="${RV}"` 和 `"${RV}nm"/readelf/objdump` 都用它,只装 xPack 的机器上也走得通。
. "$ROOT/sdk/baremetal/riscv_env.sh" || exit 1
SC="${SCRATCH:-/tmp/isa28-linux}"; mkdir -p "$SC"
KDIR=$HOME/rvlinux/linux-5.4
TB=$ROOT/tb/tb_soc
ISA28_KERNEL=1 INITRAMFS_NONE=1 KJOBS=20 bash $ROOT/build-os/_kernel54.sh >> $SC/p2b_kpure.log 2>&1
grep -q "KERNEL54 OK" $SC/p2b_kpure.log
cp $KDIR/vmlinux $SC/vmlinux_p2b_pure
cp $HOME/rvlinux/rootfs/bin/busybox $SC/busybox_pure
cd $ROOT/bootloader && rm -rf obj vmlinux.bin
make TOOLCHAIN_PREFIX="${RV}" VMLINUX=$SC/vmlinux_p2b_pure \
     DTS_FILE=config.dtb LINUX_DIR=. ELF_NAME=boot_p2b_pure.elf
cd $TB
python3 $ROOT/scripts/make_hex.py $ROOT/bootloader/boot_p2b_pure.elf image_p2b_pure.hex 0x80000000
BB_ENTRY=$("${RV}readelf" -h $SC/busybox_pure | awk '/Entry point/{print $NF}')
python3 $SC/flip_in_image.py $SC/vmlinux_p2b_pure $SC/busybox_pure $(( BB_ENTRY - 0x10000 )) 1 image_p2b_pure.hex image_p2b_pure_flip.hex
./build_vl/tb_soc +IMAGE=image_p2b_pure.hex      +MAX_CYCLES=900000000 > p2b_pure.log      2>&1 &
A=$!
./build_vl/tb_soc +IMAGE=image_p2b_pure_flip.hex +MAX_CYCLES=900000000 > p2b_pure_flip.log 2>&1 &
B=$!
wait $A $B
norm() { grep -a -v "axi4_ram_wide\|\[live\]\|Linux version\|5.4.0 #" "$1" | sed -E 's/\[ *[0-9]+\.[0-9]+\] ?//'; }
diff <(norm p2b_pure.log) <(norm p2b_isa28.log) > $SC/p2b_pure.diff && \
  echo "★①(纯净) 同config基线 vs 全系统转码:消息序列一致 PASS" || \
  echo "①(纯净) 差异 $(wc -l < $SC/p2b_pure.diff) 行(见 p2b_pure.diff)"
diff <(norm p2b_pure.log) <(norm p2b_pure_flip.log) >/dev/null && \
  echo "③(纯净) 反常:注错无影响" || echo "★③(纯净) 基线注错行为改变 PASS"
echo PURE-DONE
