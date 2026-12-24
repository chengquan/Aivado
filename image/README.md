# image/ —— Prebuilt OS Images

> _Part of **Aivado** — an open-source framework for rapid AI SoC generation & deployment. Repo ↔ paper map (sections, terms, numbers): a document that is not in this release._

Bootable images you can run right after clone **without compiling a kernel** (SBI bootloader + kernel + initramfs packed into a single ELF, loaded at `0x80000000`). Boot banner: `Aivado Linux (biRISC-V RV32IMA 5.4, built from scratch)`.

| File | Console | Purpose |
|---|---|---|
| `biriscv-linux-5.4-hvc0.elf` | SBI (hvc0) | **Default, fast**; the UART is still real RTL, but the kernel drives it through SBI |
| `biriscv-linux-5.4-ttyul0.elf` | kernel uartlite driver (ttyUL0) | **True interrupt-driven path** (irq_ctrl+uartlite), slower but most authentic |
| `biriscv-linux-5.4-diag.elf` | diagnostic | dual hvc0+ttyUL0 nodes — **not shipped in this repo** (never tracked; rebuild it with `build-os/` if needed) |
| `biriscv-linux-5.4.elf` | **git symlink** -> `-hvc0.elf` | the default target for `run.sh` / GUI |

> ⚠ **Windows clones**: `biriscv-linux-5.4.elf` is the repo's only git symlink (mode `120000`).
> Without symlink support it checks out as a **26-byte text file containing the target's name**,
> and the five tracked scripts that default to it (`gui/run_soc_backend.sh`, `scripts/make_hex.py`,
> `sdk/linux/build_install.sh`, `scripts/README.md`) will fail with a confusing parse error.
> ★ **2026-09-24 — handled automatically; you no longer need to do anything.**
> `scripts/make_hex.py` follows one level of this: if the input is a small non-ELF file whose
> contents name a sibling that *is* an ELF, it uses that and says so on stderr. All three scripts
> that default to this path go through make_hex, so all three are fixed at once
> (`tb/tb_soc/run.sh`, `gui/run_soc_backend.sh`, `sdk/linux/build_install.sh`).
> Verified: passing the symlink and passing `-hvc0.elf` directly produce identical output
> (3 segments, 1,749,743 non-zero words).
>
> The old workarounds still work if you prefer them: `git config core.symlinks true` + re-clone
> (needs Developer Mode / admin), or pass the real name
> (`ELF=image/biriscv-linux-5.4-hvc0.elf ...`).
> On Linux / WSL (the platform REPRODUCE.md targets) it resolves normally and none of this applies.

## How to run
```bash
./tb/tb_soc/run.sh                                   # default = biriscv-linux-5.4.elf(hvc0)
ELF=image/biriscv-linux-5.4-ttyul0.elf ./tb/tb_soc/run.sh   # switch to ttyUL0
# or pick a variant in the GUI via "Mode = Linux"
```

## How to regenerate
These are products of the `build-os/` build chain (details, toolchain and timings: [../build-os/README.md](../build-os/README.md)):
```bash
make -C build-os busybox kernel               # rootfs (busybox + vdiskcat + /init) -> vmlinux
bash sdk/linux/build_install.sh ts_linux.c    # + /usr/bin/ts_linux, both images, tb/tb_soc/image.hex
```
`make -C build-os image` packs the two images without `ts_linux` (use it only if you do not bake programs in).
For a single variant: `bash build-os/build_image.sh hvc0` (or `ttyul0`).

**Current images (2026-12-08)**: accelerator driver `/dev/aivado_operator` (was `/dev/yokatta_acc`).
Kernel and all userland built with `riscv32-unknown-linux-gnu-gcc (g6afcc4f6d) 16.1.0` (rv32ima, ilp32 soft-float, glibc 2.44);
initramfs = BusyBox 1.37.0 (previous images: a 1.37.0.git snapshot), `vdiskcat`, `ts_linux` (full vocabulary, no `-DVOCAB_PRUNE`).
Entry `0x80000000`, kernel payload `0x80400000`, DTB `0x83000000` — unchanged. Boot banner `Aivado Linux` (was `QRISC-V996 Linux`).
No build-machine identity inside: kernel built by `aivado@aivado`, no absolute host paths (see build-os/README.md, item 8);
`vdiskcat` / `ts_linux` carry symbols but no debug info.

> Archiving note: these ELFs are each about 11MB. Whether they go into git is decided by `.gitignore` —
> include them and clone-and-run works, exclude them and you must rebuild via build-os first.
