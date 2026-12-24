#!/bin/bash
# Stage 4: build busybox rootfs (rv32ima-linux). Logs to $RVROOT/busybox_build.log
#   ★2026-09-25:工作区改为真正认 RVROOT(默认还是 ~/rvlinux,行为不变)。
#     此前本脚本把 `~/rvlinux` 写死,而 Makefile 却把 RVROOT 当成可覆盖的 ——
#     `make RVROOT=X` 会克隆到 X、脚本仍去 ~/rvlinux 找,一半听一半不听。
RVROOT="${RVROOT:-$HOME/rvlinux}"
HERE=$(cd "$(dirname "$0")" && pwd)   # build-os/ —— busybox 配置在工程内
TC=$RVROOT/toolchain/riscv32ima-linux/bin/riscv32-unknown-linux-gnu-
[ -x "${TC}gcc" ] || { echo "BUSYBOX FAILED: no Linux toolchain ${TC}gcc (make -C build-os build_gcc_linux)"; exit 1; }
cd $RVROOT/busybox || exit 1
cp "$HERE/configs/busybox_config32" .config
echo "== busybox build start $(date) ==" > $RVROOT/busybox_build.log
# force static build (so rootfs has no shared-lib deps), reconcile config to this busybox version
sed -i 's/# CONFIG_STATIC is not set/CONFIG_STATIC=y/' .config
# 镜像要公开发布:源码/工具链的绝对路径映射成中性名字(只改工作副本 .config,不动入库的 busybox_config32)。
#   busybox 默认就 strip 掉调试信息,这里管的是 __FILE__ 之类留在代码里的路径。
TCROOT=$RVROOT/toolchain/riscv32ima-linux
sed -i "s|^CONFIG_EXTRA_CFLAGS=.*|CONFIG_EXTRA_CFLAGS=\"-ffile-prefix-map=$RVROOT/busybox=busybox -ffile-prefix-map=$TCROOT=/toolchain\"|" .config
# reconcile config (adds CONFIG_SHA*_HWACCEL=y as default)
yes "" | make ARCH=riscv CROSS_COMPILE="$TC" oldconfig >> $RVROOT/busybox_build.log 2>&1
# now disable x86-only SHA-NI accel (undefined on RISC-V) and re-reconcile
sed -i 's/^CONFIG_SHA1_HWACCEL=y/# CONFIG_SHA1_HWACCEL is not set/'   .config
sed -i 's/^CONFIG_SHA256_HWACCEL=y/# CONFIG_SHA256_HWACCEL is not set/' .config
# disable applets/features that break against modern kernel headers / glibc / GCC
sed -i 's/^CONFIG_TC=y/# CONFIG_TC is not set/' .config
sed -i 's/^CONFIG_FEATURE_MOUNT_NFS=y/# CONFIG_FEATURE_MOUNT_NFS is not set/' .config
sed -i 's/^CONFIG_FEATURE_INETD_RPC=y/# CONFIG_FEATURE_INETD_RPC is not set/' .config
sed -i 's/^CONFIG_FEATURE_HAVE_RPC=y/# CONFIG_FEATURE_HAVE_RPC is not set/' .config
yes "" | make ARCH=riscv CROSS_COMPILE="$TC" oldconfig >> $RVROOT/busybox_build.log 2>&1
# 先清掉旧的 _install:否则编译失败时 install 会把上一次的 busybox 留在那里,被误判成 OK。
rm -rf _install
make ARCH=riscv CROSS_COMPILE="$TC" -j${KJOBS:-4} >> $RVROOT/busybox_build.log 2>&1
rc=$?
[ $rc -eq 0 ] && { make ARCH=riscv CROSS_COMPILE="$TC" install >> $RVROOT/busybox_build.log 2>&1; rc=$?; }
echo "== busybox make rc=$rc $(date) ==" >> $RVROOT/busybox_build.log
if [ $rc -eq 0 ] && [ -x _install/bin/busybox ]; then
  file _install/bin/busybox
  echo "BUSYBOX OK"
else
  echo "BUSYBOX FAILED rc=$rc"; tail -15 $RVROOT/busybox_build.log
  exit 1
fi
