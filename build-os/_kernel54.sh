#!/bin/bash
# Build a Linux 5.4 rv32ima kernel for biRISC-V. 5.4 has the time64 syscalls our
# modern glibc userspace needs (our busybox requires kernel >= 5.4.0); the proven
# 5.0 flow couldn't run our glibc binaries. Everything else (toolchain, busybox
# rootfs, bootloader, sim) is reused unchanged.
#   ★2026-09-25:工作区改为真正认 RVROOT(默认还是 ~/rvlinux,行为不变)。
#     此前本脚本把 `~/rvlinux` 写死,而 Makefile 却把 RVROOT 当成可覆盖的 ——
#     `make RVROOT=X` 会克隆到 X、脚本仍去 ~/rvlinux 找,一半听一半不听。
RVROOT="${RVROOT:-$HOME/rvlinux}"
HERE=$(cd "$(dirname "$0")" && pwd)   # build-os/ —— configs 与内核驱动补丁都在工程内
# TC 可用环境变量覆盖:需 Linux 目标的 GCC/binutils(vDSO 要 ld -shared;裸机 riscv-none-elf 的 ld
#   不支持 -shared,会在 arch/riscv/kernel/vdso 失败),如 Ubuntu 的 riscv64-linux-gnu-(-mabi=ilp32 由内核 Makefile 给)。
TC="${TC:-$RVROOT/toolchain/riscv32ima-linux/bin/riscv32-unknown-linux-gnu-}"
KDIR=$RVROOT/linux-5.4
ROOTFS=$RVROOT/rootfs
LOG=$RVROOT/kernel54_build.log
# ★2026-12-08 镜像要公开发布:不把构建机的身份/路径烤进去。
#   内核横幅 "Linux version ... (user@host)" 默认写 aivado@aivado(可用环境变量覆盖);
#   用户态程序用 -ffile-prefix-map(含 -fmacro-prefix-map)把源码/工具链绝对路径映射成中性名字,
#   并去掉调试信息(静态链进来的 libgcc/glibc 自带构建机路径的 DWARF,前缀映射管不到它们)。
export KBUILD_BUILD_USER="${KBUILD_BUILD_USER:-aivado}"
export KBUILD_BUILD_HOST="${KBUILD_BUILD_HOST:-aivado}"
TCROOT=$RVROOT/toolchain/riscv32ima-linux
USER_NEUTRAL_FLAGS="-ffile-prefix-map=$HERE=build-os -ffile-prefix-map=$TCROOT=/toolchain -Wl,--strip-debug"

echo "== prepare initramfs rootfs ==" | tee "$LOG"
[ -x "$RVROOT/busybox/_install/bin/busybox" ] || {
  echo "KERNEL54 FAILED: no $RVROOT/busybox/_install/bin/busybox (run 'make -C build-os busybox' first)" | tee -a "$LOG"; exit 1; }
rm -rf "$ROOTFS"; mkdir -p "$ROOTFS"
cp -a $RVROOT/busybox/_install/. "$ROOTFS/" || { echo "KERNEL54 FAILED: copying busybox/_install" | tee -a "$LOG"; exit 1; }
mkdir -p "$ROOTFS"/{proc,sys,dev,etc,root,tmp,mnt}
# 虚拟磁盘读取助手(稳定基础设施,经 /dev/mem mmap 读 0x82000000):编一次烤进 initramfs。
mkdir -p "$ROOTFS/usr/bin"
#   vdiskcat 是 glibc 用户态程序,必须用 Linux(glibc, ilp32)工具链编;没有它时,
#   若 busybox/_install 里已带一份预编译的 usr/bin/vdiskcat(如从旧镜像 initramfs 取出),就沿用它。
_VC=$RVROOT/toolchain/riscv32ima-linux/bin/riscv32-unknown-linux-gnu-gcc
if [ -x "$_VC" ]; then
  "$_VC" -march=rv32ima -mabi=ilp32 -O2 -static -Wall $USER_NEUTRAL_FLAGS \
      "$HERE/vdiskcat.c" -o "$ROOTFS/usr/bin/vdiskcat" \
      || { echo "KERNEL54 FAILED: vdiskcat compile" | tee -a "$LOG"; exit 1; }
  echo "  baked /usr/bin/vdiskcat" | tee -a "$LOG"
elif [ -x "$ROOTFS/usr/bin/vdiskcat" ]; then
  echo "  no Linux toolchain ($_VC); keeping prebuilt /usr/bin/vdiskcat from busybox/_install" | tee -a "$LOG"
else
  echo "  ★WARNING: no Linux toolchain and no prebuilt vdiskcat -> rootfs has no /usr/bin/vdiskcat" | tee -a "$LOG"
fi
# 用户/组数据库(否则 whoami/id/ls -l 查不到 uid 0 的名字,报 "unknown uid 0")
cat > "$ROOTFS/etc/passwd" <<'EOF'
root:x:0:0:root:/root:/bin/sh
EOF
cat > "$ROOTFS/etc/group" <<'EOF'
root:x:0:
EOF
cat > "$ROOTFS/init" <<'EOF'
#!/bin/sh
mount -t proc     none /proc
mount -t sysfs    none /sys
mount -t devtmpfs none /dev      # 动态设备节点(miscdevice /dev/aivado_operator 等自动出现)
echo
echo "==================================================="
echo " Aivado Linux  (biRISC-V RV32IMA 5.4, built from scratch)"
echo "==================================================="
uname -a
# 虚拟磁盘:程序 cpio 放在 0x82000000(内核 RAM=32MB,在 RAM 之外)。vdiskcat 经 mmap
# 读出来 | cpio 解到 /opt —— 改程序只重建这块磁盘、重载仿真,不用重建内核。
if [ -c /dev/mem ] && [ -x /usr/bin/vdiskcat ]; then
    mkdir -p /opt
    vdiskcat 2>/dev/null | (cd /opt && cpio -idmu 2>/dev/null)
    if [ "$(ls -A /opt 2>/dev/null)" ]; then
        export PATH="$PATH:/opt"
        echo "虚拟磁盘已挂载到 /opt:$(ls /opt | tr '\n' ' ')"
    fi
fi
echo "busybox shell ready."
exec /bin/sh
EOF
chmod +x "$ROOTFS/init"

# static device nodes (kernel opens /dev/console for init fd0/1/2)
NODES=$RVROOT/initramfs_nodes.txt
cat > "$NODES" <<'EOF'
dir /dev 755 0 0
nod /dev/console 600 0 0 c 5 1
nod /dev/null 666 0 0 c 1 3
nod /dev/tty 666 0 0 c 5 0
nod /dev/ttyS0 660 0 0 c 4 64
nod /dev/ttyUL0 660 0 0 c 204 187
nod /dev/mem 600 0 0 c 1 1
EOF

# ISA28 2b:用户态 ELF 全转码(busybox/vdiskcat;init 是脚本=数据不转)
if [ -n "$ISA28_ROOTFS" ]; then
    for f in "$ROOTFS/bin/busybox" "$ROOTFS/usr/bin/vdiskcat"; do
        [ -f "$f" ] || continue
        python3 "$HERE/../tools/isa28/isa28.py" transcode "$f" "$f.t" --lenient | tee -a "$LOG"
        [ -f "$f.t" ] || { echo "★rootfs 转码失败: $f" | tee -a "$LOG"; exit 1; }
        mv "$f.t" "$f"; chmod +x "$f"
    done
fi

cd "$KDIR" || exit 1
# --- patches for v5.4 vs bleeding-edge GCC16 / binutils-trunk ---
# (1) spell out zicsr+zifencei in the riscv -march (content-matched, line-agnostic)
M=arch/riscv/Makefile
if ! grep -q 'zicsr_zifencei' "$M"; then
  sed -i 's|^\(KBUILD_CFLAGS += -march=.*\)$|\1_zicsr_zifencei|' "$M"
  sed -i 's|^\(KBUILD_AFLAGS += -march=.*\)$|\1_zicsr_zifencei|' "$M"
fi
# (2) pre-1.10 CSR names modern binutils dropped (guarded -> no-op if absent)
for r in 'sptbr satp' 'sbadaddr stval' 'mbadaddr mtval'; do
  old=${r% *}; new=${r#* }
  grep -rl "$old" arch/riscv/ 2>/dev/null | xargs -r sed -i "s/\b$old\b/$new/g"
done
# (vdso '-r -R' is handled by our patched ld - no Makefile change needed;
#  patch = toolchain-patches/binutils-ld-relocatable-just-syms.patch, applied by build_gcc_linux / _ld.sh)
# (3) 我们对 Xilinx INTC 驱动的改动(=本平台的 irq_ctrl):加根中断处理器
#     xil_intc_handle_irq + set_handle_irq(5.4 RISC-V 无 riscv,cpu-intc 域,需自己接根)。
#     直接用工程内改好的整份驱动覆盖,确保可复现。
cp "$HERE/kernel-patches/irq-xilinx-intc.c" drivers/irqchip/irq-xilinx-intc.c
# (4) 让 XILINX_INTC 在 RISC-V 上可选(原 5.4 仅 MicroBlaze/Zynq;内容匹配,幂等)
KC=drivers/irqchip/Kconfig
if grep -q '^config XILINX_INTC' "$KC" && ! grep -q 'Xilinx Interrupt Controller IP' "$KC"; then
  python3 - "$KC" <<'PY'
import re,sys
p=sys.argv[1]; s=open(p).read()
s=re.sub(r'config XILINX_INTC\n(?:\t.*\n)+',
         'config XILINX_INTC\n\tbool "Xilinx Interrupt Controller IP"\n\tdepends on OF\n\tselect IRQ_DOMAIN\n',
         s,count=1)
open(p,'w').write(s)
PY
fi
# (5) Aivado 加速器驱动:新增的 misc 驱动,给用户态 mmap CSR/MMIO/DMA 池 + ioctl 取 DMA 物理地址,
#     注册 /dev/aivado_operator。整份源在工程内 kernel-patches/,这里 cp 进内核树并把它无条件编入
#     (obj-y,幂等:已有则不重复追加)。没有这步,复现者的内核不会有加速器驱动。
cp "$HERE/kernel-patches/aivado_operator.c" drivers/misc/aivado_operator.c
MM=drivers/misc/Makefile
grep -q 'aivado_operator\.o' "$MM" || echo 'obj-y += aivado_operator.o' >> "$MM"

# (6) 发布号:内核的 setlocalversion 在 git 树里会因上面的就地补丁追加 "-dirty"(uname -r = 5.4.0-dirty)。
#     空的 .scmversion 让它不查 git,版本号与旧镜像一致 = 5.4.0。
: > .scmversion

cp "$HERE/configs/kernel_config_rv32ima" .config
echo "== kernel olddefconfig ==" | tee -a "$LOG"
make ARCH=riscv CROSS_COMPILE="$TC" olddefconfig >> "$LOG" 2>&1 \
  || { echo "KERNEL54 FAILED: olddefconfig (see $LOG)" | tee -a "$LOG"; exit 1; }
# embed rootfs + device nodes, auto /dev
./scripts/config --enable  CONFIG_BLK_DEV_INITRD
#   用相对内核树的路径(gen_initramfs 在内核顶层目录执行):CONFIG_IKCONFIG 会把这一行嵌进镜像,
#   绝对路径会泄露构建机的用户目录。
./scripts/config --set-str CONFIG_INITRAMFS_SOURCE \
  "$(realpath --relative-to="$KDIR" "$ROOTFS") $(realpath --relative-to="$KDIR" "$NODES")"
./scripts/config --enable  CONFIG_DEVTMPFS
./scripts/config --enable  CONFIG_DEVTMPFS_MOUNT
./scripts/config --enable  CONFIG_HVC_RISCV_SBI
# 真 RTL 串口路径:Xilinx INTC(=我们的 irq_ctrl) + uartlite 驱动 + 其控制台
./scripts/config --enable  CONFIG_XILINX_INTC
./scripts/config --enable  CONFIG_SERIAL_UARTLITE
./scripts/config --enable  CONFIG_SERIAL_UARTLITE_CONSOLE
./scripts/config --set-val CONFIG_SERIAL_UARTLITE_NR_UARTS 1
if [ -n "$INITRAMFS_NONE" ]; then
    ./scripts/config --enable  CONFIG_INITRAMFS_COMPRESSION_NONE
    ./scripts/config --disable CONFIG_INITRAMFS_COMPRESSION_GZIP
fi
# ISA28(阶段二):关运行时改码特性——取指字 SECDED 要求可执行代码不被运行时改写。
# ISA28_KERNEL=1 时生效;普通构建不受影响。
if [ -n "$ISA28_KERNEL" ]; then
    ./scripts/config --disable CONFIG_MODULES
    ./scripts/config --disable CONFIG_JUMP_LABEL
    ./scripts/config --disable CONFIG_KPROBES
    ./scripts/config --disable CONFIG_BPF_JIT
    ./scripts/config --disable CONFIG_FTRACE
    echo "== ISA28_KERNEL: MODULES/JUMP_LABEL/KPROBES/BPF_JIT/FTRACE 已关 ==" | tee -a "$LOG"
fi
make ARCH=riscv CROSS_COMPILE="$TC" HOSTCFLAGS="-fcommon" olddefconfig >> "$LOG" 2>&1 \
  || { echo "KERNEL54 FAILED: olddefconfig (see $LOG)" | tee -a "$LOG"; exit 1; }
echo "== verify key rv32 options ==" | tee -a "$LOG"
grep -E 'CONFIG_(ARCH_RV32I|32BIT|HVC_RISCV_SBI|CMODEL_MEDLOW)=y' .config | tee -a "$LOG"
echo "== build vmlinux (-j${KJOBS:-4}) $(date) ==" | tee -a "$LOG"
make ARCH=riscv CROSS_COMPILE="$TC" HOSTCFLAGS="-fcommon" \
     KCFLAGS="-Wno-error -fcommon${ISA28_KERNEL:+ -DISA28_KEEP_INITMEM}" -j${KJOBS:-4} vmlinux >> "$LOG" 2>&1
rc=$?
echo "== kernel make rc=$rc $(date) ==" | tee -a "$LOG"
# 以 make 的返回码为准:失败时树里可能还躺着上一次的旧 vmlinux,不能只看文件在不在。
if [ $rc -eq 0 ] && [ -f vmlinux ]; then
  ls -la vmlinux; file vmlinux
  strings vmlinux | grep -m1 'Linux version'
  echo "KERNEL54 OK"
else
  echo "KERNEL54 FAILED rc=$rc"; grep -iE 'error:|Error [0-9]|\*\*\*' "$LOG" | tail -20
  exit 1
fi
