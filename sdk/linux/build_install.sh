#!/bin/bash
#-----------------------------------------------------------------
# 编译 Linux 用户态程序,装进 rootfs,并重建镜像。
# 因为根文件系统是 initramfs(嵌在内核里、内存只读),程序必须在构建时烤进去,
# 没法运行时拷文件(无网络/磁盘)。所以"编译 + 装入 + 重建内核/镜像"是一步。
#
#   ./build_install.sh                编译 examples/ 下所有 .c,装进 rootfs/usr/bin,重建镜像
#   ./build_install.sh hello.c        只编一个
#   ./build_install.sh --no-rebuild   只编译+拷进 rootfs,不重建镜像(攒多个程序后一次重建)
#-----------------------------------------------------------------
set -e
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
#   下面几个路径写成 `${VAR:-默认值}`:默认值是开发机布局(`~/rvlinux/...`);
#     别的机器用 `RVLINUX=/path ./build_install.sh` 或单独给 CC/ROOTFS/KDIR 覆盖。
#     与仓库既有做法一致(program_*.tcl 的 `-tclargs > $env(BIT) > 默认值`)。
RVLINUX="${RVLINUX:-$HOME/rvlinux}"
CC="${CC:-$RVLINUX/toolchain/riscv32ima-linux/bin/riscv32-unknown-linux-gnu-gcc}"
ROOTFS="${ROOTFS:-$RVLINUX/rootfs}"
DEST="$ROOTFS/usr/bin"

command -v "$CC" >/dev/null || { echo "缺 Linux 工具链: $CC"; exit 1; }
mkdir -p "$DEST" "$HERE/build"

# 选要编的源文件
if [ -n "$1" ] && [ "$1" != "--no-rebuild" ]; then SRCS="$HERE/examples/$1"; else SRCS="$HERE/examples/"*.c; fi

#   ★2026-12-08 镜像要公开发布:源码/工具链绝对路径映射成中性名字(-ffile-prefix-map 含 -fmacro-prefix-map),
#     并去掉调试信息(静态链进来的 libgcc/glibc 自带构建机路径的 DWARF,前缀映射管不到它们)。
TCROOT=$(cd "$(dirname "$(command -v "$CC")")/.." && pwd)
NEUTRAL_FLAGS="-ffile-prefix-map=$ROOT=. -ffile-prefix-map=$TCROOT=/toolchain -Wl,--strip-debug"

echo "== 编译 Linux 程序(静态)并装进 $DEST =="
for src in $SRCS; do
    [ -f "$src" ] || continue
    name=$(basename "$src" .c)
    "$CC" -march=rv32ima -mabi=ilp32 -O2 -static -Wall $NEUTRAL_FLAGS "$src" -o "$HERE/build/$name"
    cp "$HERE/build/$name" "$DEST/$name"
    echo "  $name -> /usr/bin/$name  ($(stat -c%s "$DEST/$name") B)"
done

if [ "$1" = "--no-rebuild" ] || [ "$2" = "--no-rebuild" ]; then
    echo "(--no-rebuild:已装进 rootfs,稍后手动重建镜像)"; exit 0
fi

echo "== 重建内核(增量,重新嵌入 rootfs)+ 两个镜像 =="
TC="${TC:-$RVLINUX/toolchain/riscv32ima-linux/bin/riscv32-unknown-linux-gnu-}"
KLOG="$RVLINUX/build_install_kernel.log"
# 增量重编会重新生成内核横幅(user@host):与 build-os/_kernel54.sh 同一默认,不写构建机身份。
export KBUILD_BUILD_USER="${KBUILD_BUILD_USER:-aivado}" KBUILD_BUILD_HOST="${KBUILD_BUILD_HOST:-aivado}"
( cd "${KDIR:-$RVLINUX/linux-5.4}" && make ARCH=riscv CROSS_COMPILE="$TC" HOSTCFLAGS="-fcommon" \
       KCFLAGS="-Wno-error -fcommon" -j${KJOBS:-4} vmlinux >"$KLOG" 2>&1 ) \
  || { echo "内核增量重建失败,见 $KLOG"; tail -20 "$KLOG"; exit 1; }
bash "$ROOT/build-os/build_image.sh" hvc0   >/dev/null
bash "$ROOT/build-os/build_image.sh" ttyul0 >/dev/null
#   ★2026-12-08:原先这里 `cp -hvc0.elf biriscv-linux-5.4.elf`。但 biriscv-linux-5.4.elf 是 git 符号链接
#     (指向 -hvc0.elf):Linux 检出时 cp 报 "same file" 并在 set -e 下中止(image.hex 也就没生成);
#     Windows 检出时它是 26 字节的占位文本,cp 会把它覆盖成 11MB 实体文件、把符号链接改坏。
#     符号链接本来就指向 -hvc0.elf,不用拷;直接从 -hvc0.elf 生成 image.hex。
#   用仓库相对路径调用:make_hex.py 会把输入路径写进 image.hex 首行注释,绝对路径会带出构建机目录。
( cd "$ROOT" && python3 scripts/make_hex.py image/biriscv-linux-5.4-hvc0.elf tb/tb_soc/image.hex 0x80000000 >/dev/null )
echo "✅ 完成。在 Linux shell 里直接敲程序名运行(如  hello  /  gpio_mmap)。"
echo "   /dev/mem 类程序需 root(本系统默认 root)。"