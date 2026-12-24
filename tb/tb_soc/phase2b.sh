#!/bin/bash
# ISA28 阶段二 2b:用户态全转码 + 窗口全开。四路对照(base/isa28 × 净/busybox入口注错)。
set -e
#   ROOT 从本文件位置推出来，工作目录用 ${SCRATCH:-/tmp/isa28-linux}（可覆盖），不写死任何机器上的路径。
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
#   工具链三元组走 sdk/baremetal/riscv_env.sh($RV 前缀,两套三元组都认):
#     `TOOLCHAIN_PREFIX="${RV}"` 和 `"${RV}nm"/readelf/objdump` 都用它,只装 xPack 的机器上也走得通。
. "$ROOT/sdk/baremetal/riscv_env.sh" || exit 1
BOOT=$ROOT/bootloader
SC="${SCRATCH:-/tmp/isa28-linux}"; mkdir -p "$SC"
KDIR=$HOME/rvlinux/linux-5.4
ROOTFS=$HOME/rvlinux/rootfs
TB=$ROOT/tb/tb_soc
CYC=900000000

echo "== 1) 基线内核(未转码 rootfs,initramfs 免压缩)=="
INITRAMFS_NONE=1 KJOBS=20 bash $ROOT/build-os/_kernel54.sh >> $SC/p2b_kbase.log 2>&1
grep -q "KERNEL54 OK" $SC/p2b_kbase.log
cp $KDIR/vmlinux $SC/vmlinux_p2b_base
cp $ROOTFS/bin/busybox $SC/busybox_base

echo "== 2) ISA28 内核(转码 rootfs + 免压缩)=="
ISA28_KERNEL=1 ISA28_ROOTFS=1 INITRAMFS_NONE=1 KJOBS=20 bash $ROOT/build-os/_kernel54.sh >> $SC/p2b_kisa.log 2>&1
grep -q "KERNEL54 OK" $SC/p2b_kisa.log
cp $ROOTFS/bin/busybox $SC/busybox_isa28

echo "== 3) vdso 单独转码拼回(嵌在内核数据段,AX 转码碰不到)=="
VDSO=$KDIR/arch/riscv/kernel/vdso/vdso.so
python3 $ROOT/tools/isa28/isa28.py transcode $VDSO $SC/vdso_isa28.so
python3 - "$KDIR/vmlinux" "$VDSO" "$SC/vdso_isa28.so" "$SC/vmlinux_p2b_spliced" <<'EOF'
import sys
vml, orig, isa, out = sys.argv[1:5]
vm = bytearray(open(vml, "rb").read())
o, n = open(orig, "rb").read(), open(isa, "rb").read()
assert len(o) == len(n)
i = vm.find(o)
assert i >= 0 and vm.find(o, i + 1) < 0, "vdso 血块定位失败/不唯一"
vm[i:i+len(n)] = n
open(out, "wb").write(bytes(vm))
print(f"vdso 拼接 OK @vmlinux+0x{i:x} ({len(o)} 字节)")
EOF

echo "== 4) 内核 AX 段转码 =="
python3 $ROOT/tools/isa28/isa28.py transcode $SC/vmlinux_p2b_spliced $SC/vmlinux_p2b_isa28 --skip=.init.text:0x8:0x40

echo "== 5) 双 bootloader =="
cd $BOOT && rm -rf obj vmlinux.bin
make TOOLCHAIN_PREFIX="${RV}" VMLINUX=$SC/vmlinux_p2b_base \
     DTS_FILE=config.dtb LINUX_DIR=. ELF_NAME=boot_p2b_base.elf
rm -rf obj vmlinux.bin
make TOOLCHAIN_PREFIX="${RV}" VMLINUX=$SC/vmlinux_p2b_isa28 \
     DTS_FILE=config.dtb LINUX_DIR=. ELF_NAME=boot_p2b_isa28pre.elf \
     ISA28_CFLAGS="-DISA28_SBI -DISA28_SBI_FULL"
python3 $ROOT/tools/isa28/isa28.py transcode boot_p2b_isa28pre.elf boot_p2b_isa28.elf

echo "== 6) 镜像 + busybox 入口注错(bit1:基线必非法,ISA28 应纠正)=="
cd $TB
python3 $ROOT/scripts/make_hex.py $BOOT/boot_p2b_base.elf  image_p2b_base.hex  0x80000000
python3 $ROOT/scripts/make_hex.py $BOOT/boot_p2b_isa28.elf image_p2b_isa28.hex 0x80000000
# busybox 入口指令的文件偏移 = e_entry - (.text VMA 0x10150 - .text foff 0x150)
BB_ENTRY=$("${RV}readelf" -h $SC/busybox_base | awk '/Entry point/{print $NF}')
BB_FOFF=$(( BB_ENTRY - 0x10000 ))
echo "   busybox 入口 $BB_ENTRY → 文件偏移 $(printf 0x%x $BB_FOFF)"
python3 $SC/flip_in_image.py $SC/vmlinux_p2b_base  $SC/busybox_base  $BB_FOFF 1 image_p2b_base.hex  image_p2b_base_flip.hex
python3 $SC/flip_in_image.py $SC/vmlinux_p2b_isa28 $SC/busybox_isa28 $BB_FOFF 1 image_p2b_isa28.hex image_p2b_isa28_flip.hex

echo "== 7) 全窗 ISA28 SoC(无 WIN define=默认全地址)=="
EXTRA_DEF="+define+UART_BIT_DIV=24 +define+ISA28" ./build.sh

echo "== 8) 四路仿真并行 =="
./build_vl/tb_soc       +IMAGE=image_p2b_base.hex       +MAX_CYCLES=$CYC > p2b_base.log       2>&1 &
A=$!
./build_vl_isa28/tb_soc +IMAGE=image_p2b_isa28.hex      +MAX_CYCLES=$CYC > p2b_isa28.log      2>&1 &
B=$!
./build_vl_isa28/tb_soc +IMAGE=image_p2b_isa28_flip.hex +MAX_CYCLES=$CYC > p2b_isa28_flip.log 2>&1 &
C=$!
./build_vl/tb_soc       +IMAGE=image_p2b_base_flip.hex  +MAX_CYCLES=$CYC > p2b_base_flip.log  2>&1 &
D=$!
wait $A $B $C $D

echo "== 9) 判定 =="
norm() { grep -a -v "axi4_ram_wide\|\[live\]\|Linux version" "$1" | sed -E 's/\[ *[0-9]+\.[0-9]+\] //'; }
diff <(norm p2b_base.log) <(norm p2b_isa28.log) >/dev/null \
  && echo "★① 基线 vs ISA28 全系统转码:消息序列一致 PASS" \
  || echo "① FAIL(diff p2b_base.log p2b_isa28.log)"
diff <(grep -a -v axi4_ram_wide p2b_isa28.log) <(grep -a -v axi4_ram_wide p2b_isa28_flip.log) >/dev/null \
  && echo "★② ISA28+busybox 入口注 1bit:逐字节一致(用户态实时纠正) PASS" \
  || echo "② FAIL"
diff <(norm p2b_base.log) <(norm p2b_base_flip.log) >/dev/null \
  && echo "③ 反常:基线注错无影响" \
  || echo "★③ 基线+同位注错:行为改变(对照成立) PASS"
grep -a -m1 "busybox shell ready" p2b_isa28.log && echo "★ 转码 busybox 跑到 shell"
echo "P2B-DONE"
