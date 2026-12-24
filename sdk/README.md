# SDK — Writing Programs for the biRISC-V SoC (Baremetal + Linux)

> _Part of **Aivado** — an open-source framework for rapid AI SoC generation & deployment. Repo ↔ paper map (sections, terms, numbers): a document that is not in this release._

On this biRISC-V + riscv_soc platform, you write programs that drive peripherals such as UART / SPI / GPIO. There are two tracks:

| | **Baremetal** | **Linux** |
|---|---|---|
| Where it runs | Directly on the biRISC-V core, **no operating system** | Inside a booted Linux, as a **process** |
| Peripheral access | Read/write physical MMIO registers directly | Physical registers via `/dev/mem` mmap (user-space driver) |
| Toolchain | `riscv64-unknown-elf-gcc` (newlib) | `riscv32-unknown-linux-gnu-gcc` (glibc, static) |
| How it's loaded | Program linked at 0x80000000, run directly as an image | Compiled into the rootfs, shipped together with the kernel image |
| Best for | Baremetal driver / peripheral-timing verification; fast boot, fully controllable | Running apps, using Linux facilities (printf / files / network stack) |

Peripheral register definitions are shared in [`soc.h`](soc.h) (UART@0x92000000 / SPI@0x93000000 / GPIO@0x94000000 ...).

---

## 1. Baremetal (`baremetal/`)

```bash
cd sdk/baremetal
./build_run.sh examples/hello_uart.c     # build + run on tb_soc
./build_run.sh examples/gpio.c
./build_run.sh examples/spi.c
TRACE=1 ./build_run.sh examples/gpio.c    # record a waveform, view the gpio_out / spi pins
```
- Compiled with `riscv64-unknown-elf-gcc -march=rv32ima_zicsr`; `crt0.S` does the startup, `link.ld` links at 0x80000000.
- Peripheral-operation functions live in [`baremetal/bm.h`](baremetal/bm.h): `uart_putc/puts/getc_nb`, `gpio_set_dir/write/read`, `spi_init/xfer`.
- Runs on `tb/tb_soc`; UART output is deserialized over a real serial line and printed; GPIO/SPI effects are observed in the waveform (`TRACE=1`).
- To write your own program: drop a `.c` into `examples/` (`#include "../bm.h"`, write `int main()`), then `./build_run.sh examples/yours.c`.

**Examples:**
- `hello_uart.c` — UART print + echo (you can feed characters via the GUI input box)
- `gpio.c` — set GPIO as output, toggle it (waveform `gpio_out`)
- `spi.c` — send bytes over SPI (waveform `spi_clk/mosi/cs`)

---

## 2. Linux (`linux/`)

There are **two paths** to get a program into Linux:

| | **A. Virtual disk (recommended, fast)** | **B. Baked into initramfs** |
|---|---|---|
| Script | `./mkdisk.sh` | `./build_install.sh` |
| Where the program goes | A standalone `disk.hex` (top of DRAM, 0x82000000) | Inside the kernel image (rootfs) |
| How long a program change takes | **Rebuild the disk in ~seconds, kernel untouched** | Rebuild the kernel (incremental ~1-2 minutes) |
| Program appears in | `/opt` (auto-extracted at boot, already on PATH) | `/usr/bin` |
| How to use it in simulation | Add `+DISK=disk.hex` to the tb (check "virtual disk" in the GUI) | Automatic (it's in the image) |

### A. Virtual disk (use this for day-to-day iteration)
```bash
cd sdk/linux
./mkdisk.sh                # build all .c in examples/ -> tb/tb_soc/disk.hex
./mkdisk.sh hello.c        # build only one
```
Then, in the GUI (Linux mode), check "virtual disk" to launch, or on the command line:
```bash
./tb/tb_soc/build_vl/tb_soc +IMAGE=image.hex +DISK=disk.hex +INPUT=...
```
Once you reach `~ #`:
```sh
~ # ls /opt              # the programs on the disk are all here
gpio_mmap  hello
~ # hello                # just type the name (/opt is already in PATH)
~ # gpio_mmap            # drive GPIO through /dev/mem
```
**After changing a program, just run `./mkdisk.sh` (~seconds) + restart the simulation — no kernel rebuild needed.**

> How it works: the disk data is placed in DRAM at 0x82000000 (kernel RAM is currently 64MB, the tb DRAM model is 72MB).
> At boot, `/init` uses `vdiskcat` (reads via `/dev/mem` **mmap**)
> to extract the program cpio into `/opt`. `vdiskcat` is a stable helper — compile it once, bake it into initramfs, and never touch it when you change your programs.

### B. Baked into initramfs (when the program must ship with the image, or you don't want to carry `disk.hex`)
```bash
cd sdk/linux
./build_install.sh                 # build all examples + install into rootfs + rebuild the image
./build_install.sh hello.c         # build only one
./build_install.sh --no-rebuild    # collect several programs, rebuild once at the end
```
The program goes into `/usr/bin` and travels with the kernel image. Each change requires a kernel rebuild (incremental ~1-2 minutes).

- Both paths compile with `riscv32-unknown-linux-gnu-gcc -static`.
- Peripheral access goes through `mmio_map(physical base)` in [`linux/mmio.h`](linux/mmio.h) (`/dev/mem` mmap); after that, read/write with `REG32()` exactly like baremetal. Requires root (this system is root by default) + kernel `CONFIG_DEVMEM=y` (already enabled) + a `/dev/mem` node (already added).
- Why you can't "copy a file in at runtime": the root filesystem is initramfs (in-memory, read-only, no network/disk). The virtual disk is precisely the way around this limitation — put the program in a chunk of physical memory the kernel never touches, mmap it out at boot, and change it without touching the kernel.

**Examples:**
- `hello.c` — an ordinary user-space program (printf + uname)
- `gpio_mmap.c` — drives GPIO via `/dev/mem` (same effect as the baremetal gpio.c, but running inside Linux)
- `acc_demo.c` — the Aivado accelerator's unified app (operator table has 10 entries; after the cfg hardware was removed, 9 are usable; sizes are configurable on the command line), driven via `/dev/aivado_operator`;
  `acc_demo all` measured all 9 entries PASS. See [linux/README.md](linux/README.md) for details.

---

## 3. When to Use Which

- **Verifying peripheral RTL / timing, want it fast and controllable** → baremetal (it runs after a few thousand boot cycles, with no OS/MMU interference).
- **Writing apps, want printf / files / strings / networking later** → Linux.
- The **register operations are identical** in both (both rely on `soc.h` + `REG32`); the only difference is "whether the base address must be mmap'd first."

## 4. Peripheral Address Quick Reference (`soc.h`)

| Peripheral | Base | Key registers |
|---|---|---|
| irq_ctrl | 0x90000000 | (Xilinx INTC) |
| timer | 0x91000000 | VALUE@0 |
| **uart** | 0x92000000 | RX@0 TX@4 STATUS@8 (bit0 RX valid / bit3 TX full) |
| **spi** | 0x93000000 | CR@0x60 SR@0x64 DTR@0x68 DRR@0x6c SSR@0x70 |
| **gpio** | 0x94000000 | DIR@0 IN@4 OUT@8 |
| **Aivado accelerator CSR** | 0x96000000 | Control registers (per operator; see [docs/](../docs)) |
| **Aivado accelerator MMIO** | 0x97000000 | On-chip SRAM window |
| DRAM | 0x80000000 | 64MB kernel RAM (dts memory reg); accelerator DMA shared with CPU |
| **Accelerator DMA pool** | 0x84000000 | 4MB; after the kernel RAM (64MB), non-cached from the CPU's view (holds DMA inputs/outputs) |

> Aivado accelerator operator programs: see the "Aivado accelerator operators" section of [baremetal/README.md](baremetal/README.md)
> and the per-operator configuration docs under [docs/](../docs); the co-verification platforms are in [tb/tb_soc_<op>/](../tb).
> **On the Linux side**: accelerator operators use `acc_demo`, via the misc driver `/dev/aivado_operator` (not `/dev/mem`);
> see [linux/README.md](linux/README.md) and [../docs/accelerator-on-linux.md](../docs/accelerator-on-linux.md).
