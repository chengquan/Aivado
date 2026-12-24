# build-os/ —— Rebuilding the OS from Source

> _Part of **Aivado** — an open-source framework for rapid AI SoC generation & deployment. Repo ↔ paper map (sections, terms, numbers): a document that is not in this release._

Rebuild the RV32IMA Linux 5.4 stack that Aivado runs, from source (rootfs → kernel → bootable image).
The bulky external sources (Linux kernel / BusyBox / toolchain) are **not committed**; they are fetched by the `Makefile` here.

## Files
| File | Purpose |
|---|---|
| `Makefile` | **Entry point**: fetch external sources + wire up the build (see "Targets" below) |
| `_busybox.sh` | Build a static BusyBox rootfs (using `configs/busybox_config32`) |
| `_kernel54.sh` | Apply kernel patches + config, assemble the rootfs (/init, device nodes, vdiskcat), build vmlinux |
| `build_image.sh` | Pack a bootable image: choose the `hvc0` / `ttyul0` variant, using the SBI from `bootloader/` |
| `_bootimg.sh` | Called by build_image.sh: vmlinux + dtb → riscv-linux-boot.elf |
| `_ld.sh` | (`make patch_ld`) apply the ld patch below to an already-built toolchain and rebuild/install only `ld` |
| `toolchain-patches/binutils-ld-relocatable-just-syms.patch` | binutils `ld` fix: `ld -r -R <executable>` (the Linux 5.4 vDSO build) aborts in `cmdline_check_object_only_section` (binutils 2.47, still in master 2026-12) |
| `makeinfo-stub/makeinfo` | stand-in for texinfo's `makeinfo` when it is not installed (writes placeholder `.info` files; no docs are built) |
| `configs/kernel_config_rv32ima` | Kernel .config |
| `configs/busybox_config32` | BusyBox .config |
| `kernel-patches/irq-xilinx-intc.c` | Modified Xilinx INTC driver (adds a root interrupt handler); `_kernel54.sh` overlays it into the kernel tree |
| `kernel-patches/aivado_operator.c` | **Aivado accelerator driver** (a new misc driver); `_kernel54.sh` automatically cp's it into `drivers/misc/` + appends to obj-y |
| `dts/config32_*.dts` | Device tree: `hvc0` (SBI console) / `ttyul0` (uartlite console) / `diag` (dual-node); kernel RAM `reg = 64MB` |
| `vdiskcat.c` | Virtual-disk read helper (mmap /dev/mem to read 0x82000000), baked into the initramfs |

## Makefile Targets
```bash
make -C build-os                    # help
# prerequisites (not in the repo; fetched into RVROOT=~/rvlinux)
make -C build-os clone_toolchain    # riscv-gnu-toolchain (shallow) + binutils/gcc/glibc submodules (shallow) + GCC's gmp/mpfr/mpc/isl in-tree
make -C build-os build_gcc_linux    # rv32ima / ilp32 (soft-float) glibc toolchain, with the ld patch -> ~/rvlinux/toolchain/riscv32ima-linux
make -C build-os patch_ld           # only for a toolchain built before the ld patch existed
make -C build-os clone_kernel       # Linux v5.4 -> ~/rvlinux/linux-5.4
make -C build-os clone_busybox      # BusyBox 1_37_0 (git.busybox.net) -> ~/rvlinux/busybox
# build (with this directory's configs/patches)
make -C build-os busybox            # static BusyBox rootfs
make -C build-os kernel             # patches + config + rootfs (busybox, vdiskcat, /init) + vmlinux
bash sdk/linux/build_install.sh ts_linux.c   # bake ts_linux into the rootfs, incremental vmlinux, both images, tb/tb_soc/image.hex
make -C build-os image              # (only if you skip the step above) pack hvc0 + ttyUL0 images -> ../image/
```
**Order matters:** `make kernel` recreates `~/rvlinux/rootfs` from scratch, so programs baked in with
`sdk/linux/build_install.sh` must be added *after* it. The committed images contain exactly
busybox + `vdiskcat` (from `make kernel`) + `ts_linux` (from `build_install.sh ts_linux.c`).
All scripts exit non-zero on failure.

### Toolchain (measured 2026-12-08, WSL2 Ubuntu 22.04, 28 cores, no root)
| Step | Version | Time |
|---|---|---|
| `clone_toolchain` | riscv-gnu-toolchain `b1c9a1b`; gcc `6afcc4f6d` (16.1.0), binutils 2.47, glibc 2.44; gmp 6.3.0 / mpfr 4.2.2 / mpc 1.3.1 / isl 0.24 in-tree | ~2 min (submodules 90 s, prerequisites 26 s) |
| `build_gcc_linux` | `riscv32-unknown-linux-gnu-gcc (g6afcc4f6d) 16.1.0` — the same compiler string as the kernel in the previous images | ~12 min |
| `busybox` / `kernel` / `build_install.sh ts_linux.c` | BusyBox 1.37.0, Linux 5.4.0 | 14 s / 20 s / 9 s |

Host packages needed: `gcc g++ make gawk python3 flex bison m4 bc cpio git curl` (+ zlib/expat headers, normally present).
No `libgmp-dev/libmpfr-dev/libmpc-dev` (GCC builds them in-tree) and no `texinfo` (`makeinfo-stub/` is used when it is missing).
Without root, flex/bison/m4 can be unpacked from the distro packages into a user directory:
```bash
mkdir -p ~/rvlinux/hosttools && cd ~/rvlinux/hosttools
apt-get download flex bison m4 libfl2 && for d in *.deb; do dpkg -x $d root; done
export PATH=$PWD/root/usr/bin:$PATH BISON_PKGDATADIR=$PWD/root/usr/share/bison M4=$PWD/root/usr/bin/m4
```
The SBI bootloader is built with the same Linux toolchain (`-nostdlib -lgcc`). For bare-metal SDK programs use
`gcc-riscv64-unknown-elf` (apt) or, without root, the xPack `riscv-none-elf-gcc` tarball (see `sdk/baremetal/build_qwen.sh`).

### No-root fallback when the Linux toolchain cannot be built
`TC` (kernel) and `TCPREFIX` (bootloader) can be overridden, and `make kernel` keeps a prebuilt
`usr/bin/vdiskcat` from `busybox/_install` when the glibc compiler is absent. That allows a kernel-only rebuild that reuses the
userland of an existing image: extract the gzip cpio from the image's `.payload`, copy its `bin sbin linuxrc usr`
into `~/rvlinux/busybox/_install`, then
`TC=<riscv64-linux-gnu- from the Ubuntu cross packages, unpacked with apt-get download + dpkg -x> make kernel` and
`TCPREFIX=<xPack riscv-none-elf-> make image`. The kernel needs a Linux-targeted `ld` (a bare-metal `riscv-none-elf-ld` cannot
link the vDSO: "-shared not supported"). Userland programs such as `ts_linux` cannot be rebuilt this way.

## Kernel changes that `_kernel54.sh` applies automatically (no manual kernel-source edits needed)
1. **Aivado accelerator driver**: `cp kernel-patches/aivado_operator.c` into `drivers/misc/` +
   idempotently append `obj-y += aivado_operator.o` → builds `/dev/aivado_operator` (mmap CSR/MMIO/DMA pool +
   ioctl to obtain the DMA physical address). **This is the only kernel source file this project adds**; the source is archived in `kernel-patches/`.
2. **Xilinx INTC driver**: `cp kernel-patches/irq-xilinx-intc.c` overlay
   —— adds the root interrupt handler `xil_intc_handle_irq` + `set_handle_irq` (5.4 RISC-V lacks the
   `riscv,cpu-intc` domain, so the root must be wired up manually).
3. **Kconfig**: make `XILINX_INTC` selectable on RISC-V (in the original 5.4 it was MicroBlaze/Zynq only).
4. **arch/riscv/Makefile** add `_zicsr_zifencei` (GCC16/binutils); **old CSR names**
   `sbadaddr→stval / sptbr→satp / mbadaddr→mtval`.
5. **.config**: enable XILINX_INTC / SERIAL_UARTLITE / DEVMEM / **DEVTMPFS + DEVTMPFS_MOUNT**
   (so nodes like `/dev/aivado_operator` appear automatically) / virtual-disk related, etc.
6. **rootfs**: write `/init` (mount proc/sys/**devtmpfs**, unpack the virtual disk to /opt, start a shell), a static device-node table
   (console/ttyUL0/mem…), `/etc/passwd`, and bake in `vdiskcat`.
7. **Release string**: an empty `.scmversion` in the kernel tree, so a git clone (patched in place) reports
   `5.4.0` instead of `5.4.0-dirty`.
8. **No build-machine identity in the images** (they are published): the banner says `aivado@aivado`
   (`KBUILD_BUILD_USER` / `KBUILD_BUILD_HOST`, overridable; the build timestamp is kept); `CONFIG_INITRAMFS_SOURCE`
   (embedded via IKCONFIG) is relative to the kernel tree; the bootloader (`BOOT_CFLAGS` in `bootloader/makefile`),
   busybox (working-copy `CONFIG_EXTRA_CFLAGS`), `vdiskcat` and `ts_linux` are compiled with `-ffile-prefix-map`
   (implies `-fmacro-prefix-map`) mapping the source dirs to neutral names and the toolchain to `/toolchain`;
   `vdiskcat` / `ts_linux` are linked with `-Wl,--strip-debug`, because the statically linked libgcc/glibc objects carry
   DWARF with the toolchain's own build paths. Check: `strings -a image/*.elf tb/tb_soc/image.hex | grep -iE '/home/|/mnt/'` → nothing.

> **Sources are not committed, only the change points are patched in**: Linux 5.4 / BusyBox are clean upstream; the only newly added kernel source file (the accelerator driver)
> is archived in `kernel-patches/aivado_operator.c`, and everything else is in-place patch / config / here-doc within the scripts.
> For how the accelerator runs/is debugged/cache details on Linux, see [../docs/accelerator-on-linux.md](../docs/accelerator-on-linux.md).

> Why the kernel must be ≥ 5.4: modern rv32 glibc uses a 64-bit time_t, which needs the time64
> syscalls from 5.1+; 5.0 boots but userspace hangs.
