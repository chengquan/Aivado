# =============================================================================
# build-os/Makefile —— 复现 biRISC-V 自建 Linux 环境的"前置依赖获取 + 构建"入口
#
# 工程仓库只含:RTL 核(src)、testbench(tb)、SDK、GUI、本目录的构建脚本/配置/补丁、
# 以及 SBI 引导器(bootloader/,源自 ultraembedded/riscv-linux-boot)。
# 体积巨大、可自行下载的东西(Linux 内核源码、BusyBox 源码、RISC-V 工具链)不入库,
# 由本 Makefile 拉取到外部工作区 RVROOT(默认 ~/rvlinux;export 给 _*.sh,两边一致)。
#
# 实测版本(2026-12-08):Linux 5.4.0 · BusyBox 1.37.0 · 自建 rv32ima/ilp32 glibc 工具链
#          riscv32-unknown-linux-gnu-gcc (g6afcc4f6d) 16.1.0 / binutils 2.47(+ld 补丁)/ glibc 2.44
#          · 裸机用系统 gcc-riscv64-unknown-elf(apt)或 xPack riscv-none-elf-gcc(免 root)
#
# 典型流程(全新机器;无 root 时 flex/bison/m4 的取法见 README):
#   make -C build-os clone_toolchain build_gcc_linux   # 自建 Linux 工具链(28 核约 12 分钟)
#   make -C build-os clone_kernel clone_busybox        # 拉内核 5.4 + busybox 源码
#   make -C build-os busybox kernel                    # 建 rootfs → 内核
#   bash sdk/linux/build_install.sh ts_linux.c         # 烤 ts_linux + 两个镜像 + tb/tb_soc/image.hex
#   (不烤 ts_linux 时用 make -C build-os image 打镜像)
# 之后用 tb/tb_soc 或 gui 运行;改程序见 sdk/README.md(虚拟磁盘 / 烤进镜像两条路)。
# =============================================================================

# 外部工作区(内核/busybox/工具链都放这)。
#   ★2026-09-25:加了 `export` 之后 _*.sh 才真的收得到 —— 在此之前它们把 ~/rvlinux 写死,
#     于是 `make RVROOT=X` 只有【克隆】那半边听话,【构建】那半边仍去 ~/rvlinux 找,
#     一半听一半不听,报错还看不出是这个原因。
RVROOT      ?= $(HOME)/rvlinux
export RVROOT
KERNEL_TAG  ?= v5.4
BUSYBOX_TAG ?= 1_37_0
HERE        := $(CURDIR)

.PHONY: help deps clone_kernel clone_busybox clone_toolchain build_gcc_linux \
        patch_ld baremetal_toolchain busybox kernel image clean_image

help:
	@echo "biRISC-V 自建 Linux —— 前置依赖获取 + 构建(外部工作区 RVROOT=$(RVROOT))"
	@echo ""
	@echo "  前置依赖(源码,不入库,本 Makefile 拉取):"
	@echo "    make clone_toolchain     - 克隆 riscv-gnu-toolchain 到 $(RVROOT)"
	@echo "    make build_gcc_linux     - 自建 rv32ima-linux GCC -> $(RVROOT)/toolchain/riscv32ima-linux(含 ld 补丁;28 核约 12 分钟)"
	@echo "    make patch_ld            - 只给已建好的工具链打 ld 补丁并重编 ld(_ld.sh)"
	@echo "    make baremetal_toolchain - 裸机工具链(系统包,提示 apt 命令)"
	@echo "    make clone_kernel        - 克隆 Linux 并 checkout $(KERNEL_TAG) -> $(RVROOT)/linux-5.4"
	@echo "    make clone_busybox       - 克隆 BusyBox 并 checkout $(BUSYBOX_TAG) -> $(RVROOT)/busybox"
	@echo "    make deps                - 以上源码一次拉齐"
	@echo ""
	@echo "  构建(用工程内 build-os/ 的配置/补丁/脚本):"
	@echo "    make busybox             - 建静态 BusyBox rootfs(_busybox.sh)"
	@echo "    make kernel              - 套用内核补丁+配置,编 vmlinux(_kernel54.sh)"
	@echo "    make image               - 打 hvc0 + ttyUL0 可引导镜像 -> ../image/(build_image.sh)"

deps: clone_toolchain clone_kernel clone_busybox
	@echo "源码已拉齐。下一步:make build_gcc_linux(若还没工具链)、再 make busybox kernel image。"

# ---- 前置依赖:源码获取 ----------------------------------------------------
# ★2026-12-08:不再 --recursive(那会把 qemu/llvm/gdb/newlib… 全量拉下来,数 GB)。
#   浅克隆主仓,只浅取 linux 工具链要的三个子模块;再把 GCC 的 gmp/mpfr/mpc/isl 放进 gcc 源码树
#   (contrib/download_prerequisites),这样不需要系统的 libgmp-dev/libmpfr-dev/libmpc-dev(免 root)。
#   实测 2026-12-08:riscv-gnu-toolchain b1c9a1b → gcc 6afcc4f6d (16.1.0) / binutils 2.47 分支 / glibc c3a3a98。
clone_toolchain:
	@mkdir -p $(RVROOT)
	cd $(RVROOT) && [ -d riscv-gnu-toolchain ] || \
	  git clone --depth 1 https://github.com/riscv-collab/riscv-gnu-toolchain.git
	cd $(RVROOT)/riscv-gnu-toolchain && git submodule update --init --depth 1 binutils gcc glibc
	cd $(RVROOT)/riscv-gnu-toolchain/gcc && { [ -e gmp ] || ./contrib/download_prerequisites; }

# Linux 5.4(本平台需要 5.4 的 time64 syscall;旧 5.0 跑不了现代 glibc busybox)。
# 用 torvalds/linux + checkout v5.4 标签;也可改下 kernel.org 的 linux-5.4.tar.xz。
clone_kernel:
	@mkdir -p $(RVROOT)
	cd $(RVROOT) && [ -d linux-5.4 ] || ( \
	  git clone --depth 1 --branch $(KERNEL_TAG) \
	    https://github.com/torvalds/linux.git linux-5.4 )

# ★2026-12-08:github.com/mirror/busybox 停更于 2024-07-14(没有 1_37_0 标签,checkout 必失败);
#   改用官方 git.busybox.net。(旧镜像里的 busybox 自报 "v1.37.0.git",即那个镜像仓 master 的开发快照。)
clone_busybox:
	@mkdir -p $(RVROOT)
	cd $(RVROOT) && [ -d busybox ] || \
	  git clone --depth 1 --branch $(BUSYBOX_TAG) https://git.busybox.net/busybox busybox
	cd $(RVROOT)/busybox && git checkout $(BUSYBOX_TAG)

# ---- 前置依赖:工具链构建 --------------------------------------------------
# Linux 用户态工具链(glibc, rv32ima),装到 _*.sh 约定的 $(RVROOT)/toolchain/riscv32ima-linux
#   ilp32 = 软浮点(biRISC-V 无 FPU)。不编 gdb、只要 C/C++:省时间。实测 28 核 WSL 约 12 分钟。
#   宿主需要 flex/bison/m4/gawk(binutils 从 git 构建要 flex/bison)。没装 texinfo 时用 makeinfo-stub/
#   顶替(只生成占位 .info;不出文档,不影响编译器)。
JOBS ?= $(shell nproc)
build_gcc_linux:
	rm -rf  $(RVROOT)/build/build-riscv32ima-linux
	mkdir -p $(RVROOT)/build/build-riscv32ima-linux
	cd $(RVROOT)/riscv-gnu-toolchain/binutils && \
	  { git apply --reverse --check $(HERE)/toolchain-patches/binutils-ld-relocatable-just-syms.patch 2>/dev/null || \
	    git apply $(HERE)/toolchain-patches/binutils-ld-relocatable-just-syms.patch; }
	cd $(RVROOT)/build/build-riscv32ima-linux && \
	  { command -v makeinfo >/dev/null || { chmod +x $(HERE)/makeinfo-stub/makeinfo; PATH="$(HERE)/makeinfo-stub:$$PATH"; }; } && \
	  $(RVROOT)/riscv-gnu-toolchain/configure \
	    --with-arch=rv32ima --with-abi=ilp32 --prefix=$(RVROOT)/toolchain/riscv32ima-linux \
	    --disable-gdb --with-languages=c,c++ && \
	  $(MAKE) -j$(JOBS) linux

# 已建好、但还没打 ld 补丁的工具链:只给 ld 打补丁并重编/安装 ld(内核 vDSO 的 `ld -r -R` 需要)。
patch_ld:
	bash $(HERE)/_ld.sh

# 裸机(newlib)工具链:直接用发行版包即可,SDK 配 -march=rv32ima_zicsr 使用它。
baremetal_toolchain:
	@echo "裸机工具链用系统包(无需自建):"
	@echo "   sudo apt install -y gcc-riscv64-unknown-elf"
	@echo "SDK 裸机侧用 riscv64-unknown-elf-gcc -march=rv32ima_zicsr(见 sdk/baremetal/)。"

# ---- 构建(调用工程内脚本)-------------------------------------------------
busybox:
	bash $(HERE)/_busybox.sh

kernel:
	bash $(HERE)/_kernel54.sh

image:
	bash $(HERE)/build_image.sh hvc0
	bash $(HERE)/build_image.sh ttyul0
	@echo "镜像在 ../image/biriscv-linux-5.4-{hvc0,ttyul0}.elf"

clean_image:
	rm -f ../image/biriscv-linux-5.4-*.elf
