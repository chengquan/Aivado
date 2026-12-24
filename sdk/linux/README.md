# sdk/linux/ —— Linux Userspace Programs

> _Part of **Aivado** — an open-source framework for rapid AI SoC generation & deployment. Repo ↔ paper map (sections, terms, numbers): a document that is not in this release._

Run **as processes** inside a booted Linux, driving peripherals through `/dev/mem` mmap (userspace drivers).
Compiled with `riscv32-unknown-linux-gnu-gcc -static`.

There are **two ways** to get a program into Linux:

| | **A. Virtual disk (recommended, fast)** | **B. Baked into initramfs** |
|---|---|---|
| Script | `./mkdisk.sh` | `./build_install.sh` |
| Where the program goes | Standalone `disk.hex` (top of DRAM `0x82000000`) | Inside the kernel image (rootfs `/usr/bin`) |
| Time to change a program | **Rebuild disk ~seconds, kernel untouched** | Incremental kernel rebuild ~1-2 min |
| Program shows up in | `/opt` (auto-extracted at boot, already on PATH) | `/usr/bin` |
| How to use in simulation | Add `+DISK=disk.hex` to tb (tick "Virtual disk" in GUI) | Automatic (it's in the image) |

## A. Virtual disk (day-to-day iteration)
```bash
./mkdisk.sh                # compile all .c in examples/ -> ../../tb/tb_soc/disk.hex
./mkdisk.sh hello.c        # compile just one
./mkdisk.sh acc_demo.c     # Aivado accelerator unified app (script adds -lm itself, since it uses expf/sqrtf)
```
Launch the GUI (Linux mode) with "Virtual disk" ticked → at the `~ #` prompt run `ls /opt`, then type a program name to run it.
**After editing a program, just rerun `./mkdisk.sh` (~seconds) + restart the simulation; no kernel rebuild needed.**

How it works: the disk data lives at `0x82000000` (kernel RAM is currently 64MB, the tb DRAM model is 72MB).
At boot `/init` uses `vdiskcat` (which reads via `/dev/mem` **mmap**)
to extract the program cpio into `/opt`. `vdiskcat` is compiled once and baked into initramfs; changing programs doesn't touch it.

## B. Baked into initramfs
```bash
./build_install.sh                 # compile all examples + install into rootfs + rebuild image
./build_install.sh hello.c         # compile just one
./build_install.sh --no-rebuild    # accumulate several, rebuild once at the end
```
Programs go into `/usr/bin`, distributed with the kernel image; each change triggers an incremental kernel rebuild (~1-2 min).

## Files
| File | Purpose |
|---|---|
| `mmio.h` | `mmio_map(physical base)` (/dev/mem mmap) → afterwards `REG32()` read/write just like bare-metal |
| `../soc.h` | Peripheral register addresses (shared by bare-metal/Linux) |
| `mkdisk.sh` | compile program → `mkcpio.py` packs a newc cpio → `bin2hex.py` generates disk.hex |
| `mkcpio.py` / `bin2hex.py` | The host has no cpio, so Python rolls its own cpio + raw binary→hex@0x82000000 |
| `build_install.sh` | compile program + copy into rootfs + rebuild kernel/image |
| `examples/` | `hello.c` (printf+uname) / `gpio_mmap.c` (drives GPIO via /dev/mem) / `acc_demo.c` (Aivado accelerator unified app, see below) |

Requires root (this system defaults to root) + kernel `CONFIG_DEVMEM=y` (enabled) + a `/dev/mem` node (added).

## Aivado accelerator (`acc_demo`)

`acc_demo` is the **unified accelerator userspace app**, with a 10-entry operator table (elementwise / chpool / mvm / mvmtrp /
filter / conv / convres / softmax / layernorm / cfg — cfg has been removed from hardware, so 9 are currently usable), with command-line-adjustable sizes.

```sh
~ # acc_demo                              # no args → list the 10 operators + adjustable dims + defaults
~ # acc_demo all                          # run everything (default sizes); cfg removed, all 9 usable ones PASS
~ # acc_demo softmax --token 64 --head 1  # run a single operator, adjust sizes on the command line
```

Compile into the virtual disk: `./mkdisk.sh acc_demo.c` (the script already includes `-lm`, since it uses `expf`/`sqrtf`).

Unlike `gpio_mmap` (which goes through `/dev/mem`), `acc_demo` accesses the hardware through the **accelerator misc driver `/dev/aivado_operator`**
(mmap CSR @0x96000000 / MMIO @0x97000000 / DMA pool @0x84000000 + ioctl to fetch the DMA physical base).

> For end-to-end details (nodes / cache / debugging) see [../../docs/accelerator-on-linux.md](../../docs/accelerator-on-linux.md).
