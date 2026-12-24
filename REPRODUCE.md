# Aivado — Complete Reproduction Guide (Simulation / Verification Layer)

> **What Aivado is**: an open-source **framework for rapid AI SoC generation and deployment** (unified
> operator→SoC composition + analytical HW/NN-mapping DSE + automated project generation; FPGA + ASIC).
> See a document that is not in this release (repo ↔ paper map). **This guide covers the
> RTL-simulation / Linux-bring-up layer.** For the DSE→generate→deploy flow: [gui/README_node_editor.md](gui/README_node_editor.md)
> + `models/dse.py`; for the board reproduction of the nine models: a document that is not in this release.

Get the **Aivado** simulation layer (biRISC-V dual-issue core + full-RTL peripheral SoC, running a self-built
RV32IMA Linux 5.4) up and running on **WSL / Linux**, write programs, view waveforms, and rebuild the OS from source.

> For a quick overview see [README.md](README.md); for per-subsystem details see the README in each folder. This document is the end-to-end master flow.

> ⚠ **This document covers the simulation platform. For ZCU102 board deployment and reproduction of the nine NN models (VGG16 / ResNet20 / ResNet50 / MobileNetV2 / DeiT-S / ViT-S / GPT2-small / Qwen-0.5B / Gemma-3-270M), see a document that is not in this release (the single authoritative entry point) + a document that is not in this release.**
> **For the nine NN models' on-board deployment/reproduction, the single source of truth is a document that is not in this release.**

---

## 0. Terminology and the Big Picture

| Name | What it is |
|---|---|
| **Aivado** | The entire platform/release (this project) |
| **biRISC-V** | The CPU core in use ([ultraembedded/biriscv](https://github.com/ultraembedded/biriscv), RV32IMA dual-issue, i/d-cache, sv32 MMU) |
| **riscv_soc** | Peripherals + AXI interconnect ([ultraembedded/riscv_soc](https://github.com/ultraembedded/riscv_soc): uart_lite/timer/gpio/spi/irq_ctrl) |
| **SBI bootloader** | `bootloader/` (derived from ultraembedded/riscv-linux-boot): packs vmlinux+dtb into a bootable ELF, emulates atomic instructions in M-mode, provides the hvc0 console |
| **tb_soc** | Pure-Verilog testbench (Verilator), DUT = biRISC-V + full-RTL peripherals |
| **JTAG debug** | `src/soc/debug/`: OpenOCD-compatible JTAG DTM → DMI → Debug Module (`dm_sba.v`), supports halt/single-step/breakpoint/read-write registers/memory. See [tools/openocd/README.md](tools/openocd/README.md) for details |

Data flow:
```
GUI/terminal ──serial bytes──> tb_soc(Verilator: biRISC-V core + riscv_soc peripherals) ──loads──> image/*.elf(SBI+kernel+initramfs)
```

Memory map: DRAM `0x80000000` (dts kernel RAM **64MB**; sim tb DRAM **72MB**) ·
virtual disk 4MB `0x82000000` (inside kernel RAM, mmap-read early by /init) ·
Aivado accelerator CSR `0x96000000` / MMIO `0x97000000` / DMA pool 4MB `0x84000000` (= after the 64MB kernel RAM) ·
irq_ctrl `0x90000000` · timer `0x91000000` · uart_lite `0x92000000` · spi `0x93000000` · gpio `0x94000000`.

> Cache region `MEM_CACHE_ADDR_MAX = 0x83ffffff`: covers only the 64MB kernel RAM; the DMA pool at `0x84000000` is non-cached,
> so that the CPU and the accelerator DMA see the same copy of DRAM (see [docs/accelerator-on-linux.md](docs/accelerator-on-linux.md) for details).

---

## 1. Install Dependencies (Ubuntu / WSL)

> ⚠ **2026-09-18 corrected.** The previous version told you to `apt install verilator`,
> which on Ubuntu 22.04 gives **4.038**. Every testbench here uses `verilator --binary --timing`,
> which is **5.0+ only** — so the old instructions left you unable to run a single simulation.
> It also listed `python3-tk` "for the GUI", but the node editor is PySide6/NodeGraphQt
> (tk is used only by `gui/biriscv_soc_console.py`, the serial console).

```bash
sudo apt update
sudo apt install -y \
    gtkwave device-tree-compiler \
    python3 python3-venv \
    gcc-riscv64-unknown-elf \
    build-essential git
```

### Verilator >= 5.0 (NOT from apt)

All testbenches use `--binary --timing`, which is 5.x-only. apt's 4.038 is **rejected** by the locator
(`src/operator/tb_common/verilator_env.sh` checks the version and says so). Get 5.x by building from
source, or from a prebuilt bundle such as oss-cad-suite.

> ⚠ **Check what you actually got** — `verilator --version` must print 5.x:
> apt's 4.038 is the known-bad case, and a bundle's contents depend on its release date. This repo is
> verified against **5.038**. (2026-09-18: apt candidate re-confirmed as 4.038-1; the xPack toolchain URL
> above re-confirmed HTTP 200. The oss-cad-suite bundle's Verilator version was **not** verified here —
> it is a ~1GB download — hence this check-it-yourself note rather than a promise.)

If it lands off `PATH`, point at it — the locator honours `$VERILATOR`:

```bash
VERILATOR=/path/to/verilator bash tb/tb_soc_pool/build.sh
```

> ⚠ **On Windows, run every simulation inside WSL, not Git Bash.** Verilator is a Linux binary, so
> a Git Bash / MSYS shell cannot see it even when it is installed — including the nix-installed copy
> under `/nix/store`, which exists only inside the WSL filesystem. The locator used to report this as
> plain "Verilator not found", which reads like "you did not install it"; since 2026-09-23 it detects
> the shell and says to use WSL instead. Paths become `/mnt/c/...`:
> ```bash
> wsl -d Ubuntu-22.04 -- bash -c 'cd /mnt/c/Projects/<repo> && bash tb/regress_all.sh'
> ```
> This applies to generated projects too (`bash run_sim.sh <op>` inside the exported tree).

### Baremetal RISC-V toolchain (either triple works)

Two conventions coexist here; `sdk/baremetal/riscv_env.sh` accepts both:

| triple | how to get it |
|---|---|
| `riscv64-unknown-elf-*` | `sudo apt install gcc-riscv64-unknown-elf` |
| `riscv-none-elf-*` (xPack, newer gcc) | download the xPack release, untar into `~/opt/` |

Elsewhere? `RV=/path/to/<triple>- bash <script>`.
⚠ **Firmware must be compiled inside WSL** via `sdk/baremetal/build_qwen.sh` —
native-Windows gcc miscompiles it and the firmware dies on the board.

### The node-editor GUI runs on **native Windows**, not WSL

```powershell
# native Windows Python (NOT the WSL one)
winget install Python.Python.3.12
pip install PySide6-Essentials NodeGraphQt "setuptools<81"
python aivado.py gui
```

⚠ **WSLg is a dead end for this GUI** (recorded finding; `gui/README_node_editor.md` still
mentions `DISPLAY=:0`, the older superseded instruction). 2026-09-18 verified on native Windows:
every GUI module imports, `MainWindow` instantiates, the built-in example canvas loads 19 nodes.

Since 2026-09-23 that is no longer a one-off manual check: `python scripts/check_gui_smoke.py`
(self-check #11) does it headless via `QT_QPA_PLATFORM=offscreen` — it instantiates `MainWindow`
and builds all six built-in examples, asserting that **every operator an example names actually
appears on the canvas**. That criterion, rather than a node count, is what catches the real failure
mode: `_load_example` filters unknown keys out silently, which is how `depthwise` went missing from
MobileNetV2's canvas in 2026-09-12. Without PySide6/NodeGraphQt installed it reports SKIP, not PASS.

### Optional / situational

- **JTAG debug** (§7): `openocd` 0.12+ and a RISC-V gdb (`gdb-multiarch`, or the toolchain's own).
- **Rebuilding Linux** (§5): the rv32ima-linux glibc toolchain (self-built). Not needed for the prebuilt image.
- **Bitstreams / board runs**: Vivado + Vitis (verified on **2025.2**) and a ZCU102 board.
  ⚠ No `.bit`, firmware `.bin` or weight blob is committed — all three are generated.
  See the table at the top of a document that is not in this release.
- **ML / PTQ scripts** (`models/*_ptq.py`, `models/ref_*.py`): run in WSL with torch (CPU build suffices).

### Self-checks: what you can verify without a board, Vivado or Verilator

```bash
python scripts/check_all.py      # 52 checks: doc links, portable paths, shared AXI
                                 #   macros, deploy manifests (incl. firmware md5), every optional
                                 #   operator in the flat tops is DISABLE-able, on-board load
                                 #   addresses vs firmware image / baremetal stack, the three
                                 #   DSE error tables (structural / latency / hardware cost),
                                 #   flow smoke test, exported HP ports per read-path macro, headless GUI smoke test, the PC-side board
                                 #   agent's two zero-dependency test suites, "numbers quoted
                                 #   in the docs still equal what the scripts print", py/sh syntax
                                 # About 16 min on the developers' machine (measured 2026-12-18: 968 s); the slowest
                                 #   are the generated-contract check, the headless GUI test and the Lean checks
                                 #   (these need Lean 4 in WSL).
                                 # A check whose dependency is absent reports SKIP, not PASS,
                                 #   and is excluded from the "n/n passed" count.
python scripts/check_all.py --list   # what it runs -- and, in its header, what it does NOT
```

> **Measured from a fresh clone (2026-12-19, commit bb120e2b).** `git clone` into an empty directory, then
> `python scripts/check_all.py` -> **52/52** on the developers' machine (Windows + WSL with Lean 4 and the baremetal
> toolchain). The first run was 51/52: one check needs the git tag `frozen-1210`, which had never been pushed;
> it is on GitHub now and a plain `git clone` fetches it.
>
> The board half was walked once from that clone for one model, the per-channel ResNet-20 of Table V
> (`resnet20_pc`), using only the commands `python aivado.py prepare resnet20_pc` prints: the weight blob and the
> firmware came out byte-identical to the md5 in the manifest, the bitstream built in 60 min and met timing
> (+0.195 ns), and three board runs passed the golden at 155,877 cycles / image (1.559 ms, -0.017% from the
> delivered bitstream). The other models, another machine and another board were **not** walked. Details and the
> gaps found: a document that is not in this release.
>
> The simulation half was last run from a fresh clone on 2026-09-25 (`bash tb/regress_more.sh` -> 9/9,
> `bash tb/regress_all.sh` -> 11/11); it was not repeated on 2026-12-19.

Two heavier ones, both offline but slow:

```bash
bash tb/regress_all.sh           # 11 full-SoC operator co-verification benches (~30-60 min,
                                 #   needs Verilator >= 5.0 + a baremetal RISC-V toolchain)
python models/verify_calib.py --both   # DSE per-operator error, uncalibrated vs calibrated
```

A green `check_all.py` does **not** mean the board still works: golden runs need the hardware
(`python aivado.py deploy <model>`), timing needs Vivado. The script says so itself.

---

---

## 2. Run the Prebuilt Image (Fastest, No Kernel Build)

The project ships a pre-built OS image (`image/`); clone and run.

```bash
# Build the simulator (pure RTL, Verilator, once, ~1-2 minutes)
cd tb/tb_soc && ./build.sh && cd ../..

# Option A: GUI (recommended)
python3 gui/biriscv_soc_console.py
#   → set mode to Linux, select hvc0, click ▶ Start, wait until the ~ # prompt

# Option B: command line
./tb/tb_soc/run.sh
```

After reaching `~ #`, try:
```sh
uname -a
cat /proc/cpuinfo      # isa: rv32ima  mmu: sv32  ← the biRISC-V core
ls /
```

> ⏱️ Cycle-accurate RTL simulation is slow; reaching the shell takes tens of seconds to a few minutes. **The first character of a command is occasionally eaten**
> (`ls`→`s`): just **leave a leading space** before typing the command.

### Two Console Variants
| Image | Console | Characteristics |
|---|---|---|
| `image/biriscv-linux-5.4-hvc0.elf` (default) | SBI (hvc0) | polling, **fast** |
| `image/biriscv-linux-5.4-ttyul0.elf` | kernel uartlite driver (ttyUL0) | **real interrupt path** (irq_ctrl+uartlite), slower but most realistic |

Switch on the command line: `ELF=image/biriscv-linux-5.4-ttyul0.elf ./tb/tb_soc/run.sh`;
in the GUI use the dropdown under "mode=Linux".

---

## 3. Writing Programs: Baremetal (No OS, Fastest Iteration)

Run directly on the core and operate peripherals by writing MMIO directly. See [sdk/baremetal/README.md](sdk/baremetal/README.md) for details.

```bash
cd sdk/baremetal
./build_run.sh examples/hello_uart.c     # compile + run, UART output in a few seconds
./build_run.sh examples/gpio.c           # toggle GPIO
TRACE=1 ./build_run.sh examples/gpio.c   # record a waveform to watch the gpio_out pin
```
To write your own: put a `.c` in `examples/` (`#include "../bm.h"`, write `int main()`),
then `./build_run.sh examples/yours.c`. You can also select and run it in the GUI under "mode=baremetal".

---

## 4. Writing Programs: Linux Userspace (Two Paths)

See [sdk/linux/README.md](sdk/linux/README.md) for details. Operate peripherals via `/dev/mem` mmap.

### Path A: Virtual Disk (Recommended, No Kernel Rebuild When Changing Programs, ~seconds)
```bash
cd sdk/linux
./mkdisk.sh                  # compile examples/ → tb/tb_soc/disk.hex
```
Start the GUI (Linux mode) with "virtual disk" checked → after `~ #`:
```sh
 ls /opt                     # gpio_mmap  hello   (leading space to avoid eaten characters)
 hello
 gpio_mmap
```
After changing a program, just re-run `./mkdisk.sh` + restart the simulation; **the kernel is untouched**.

**Running Aivado accelerator operators** (`acc_demo` is also in `/opt`, driving the real accelerator hardware):
```sh
 acc_demo                              # list operators + tunable dimensions
 acc_demo all                          # run the 9 available operators → each prints PASS/FAIL (cfg hardware removed, auto-skipped)
 acc_demo softmax --token 64 --head 1  # a single operator, tune sizes on the command line
```
To build only acc_demo use `./mkdisk.sh acc_demo.c` (needs `-lm`, already included in the script). For the end-to-end flow (nodes/cache/debug/all PASS)
see [docs/accelerator-on-linux.md](docs/accelerator-on-linux.md).

**How `disk.hex` is generated** (this chain inside `mkdisk.sh`, fully automatic):

```
sdk/linux/examples/*.c
   │  ① riscv32-unknown-linux-gnu-gcc -static + strip        (compile into a static RV32 executable)
   ▼
sdk/linux/build/disk/{hello,gpio_mmap,...}
   │  ② mkcpio.py  pack into newc-format cpio                (host has no cpio, roll our own with Python)
   ▼
sdk/linux/build/disk.cpio   (4MB cap, errors out if exceeded)
   │  ③ bin2hex.py  raw binary → $readmemh hex, landing at 0x82000000
   ▼
tb/tb_soc/disk.hex
```

All three scripts are in `sdk/linux/`: `mkdisk.sh` (master control) · `mkcpio.py` (pack cpio) · `bin2hex.py` (convert to hex).
The manual equivalent is:
```bash
cd sdk/linux
riscv32-unknown-linux-gnu-gcc -march=rv32ima -mabi=ilp32 -O2 -static \
    examples/hello.c -o build/disk/hello          # ① compile (can strip further to shrink)
python3 mkcpio.py build/disk build/disk.cpio       # ② directory → newc cpio
python3 bin2hex.py build/disk.cpio ../../tb/tb_soc/disk.hex 0x82000000   # ③ → hex@0x82000000
```

**Then how the whole chain gets used**:
```
disk.hex ──tb loads (+DISK)──> DRAM 0x82000000  ──boot /init: vdiskcat | cpio──> /opt/{programs}
```
- The tb uses `+DISK=disk.hex` to `$readmemh` it into the top of DRAM (the hex carries its own `@0x800000` word offset, so it does not conflict with the kernel's
  `image.hex` in the same block of memory); checking "virtual disk" in the GUI adds `+DISK` automatically.
- At boot `/init` uses `vdiskcat` (reading 0x82000000 via **mmap** through `/dev/mem`, because read() cannot reach
  beyond the kernel RAM) to extract the cpio into `/opt` and add it to PATH.
- Placing it at 0x82000000: dts kernel RAM is 64MB, the virtual disk is stuffed at 0x82000000 (inside kernel RAM, but /init
  mmap-reads it away early on and it is not stepped on afterward); the accelerator DMA pool is separately at 0x84000000 (after kernel RAM). Sim tb DRAM = 72MB,
  covering up to the end of the DMA pool at 0x84800000.

### Path B: Baked into initramfs (Distributed with the Image, Incremental Kernel Rebuild ~1-2 minutes)
```bash
cd sdk/linux
./build_install.sh           # compile + install into rootfs/usr/bin + rebuild the kernel image
```
The program lands in `/usr/bin`. Requires a self-built Linux toolchain (§5).

---

## 5. Rebuild the Entire OS from Source (Optional)

External source (Linux 5.4 / BusyBox / toolchain) is not committed; it is fetched by `build-os/Makefile`.
See [build-os/README.md](build-os/README.md) for details.

```bash
# 1) RISC-V toolchain: fetch source + self-build the rv32ima-linux GCC (slow, ~1 hour)
make -C build-os clone_toolchain
make -C build-os build_gcc_linux        # installs to ~/rvlinux/toolchain/riscv32ima-linux

# 2) Kernel 5.4 + BusyBox 1.37.0 source
make -C build-os clone_kernel           # torvalds/linux @ v5.4 -> ~/rvlinux/linux-5.4
make -C build-os clone_busybox          # busybox @ 1_37_0   -> ~/rvlinux/busybox

# 3) Build (using the config/patches/dts in build-os/)
make -C build-os busybox                # static rootfs
make -C build-os kernel                 # apply patches + build vmlinux
make -C build-os image                  # pack the hvc0 + ttyUL0 images -> image/
```

`_kernel54.sh` **automatically applies this platform's kernel changes** (no manual editing of kernel source needed):
- **Aivado accelerator driver**: `kernel-patches/aivado_operator.c` is automatically `cp`'d into `drivers/misc/` + appends `obj-y += aivado_operator.o` (idempotent) → builds `/dev/aivado_operator`;
- adds a root interrupt handler to the Xilinx INTC driver (`kernel-patches/irq-xilinx-intc.c` overlaid in);
- Kconfig makes `XILINX_INTC` selectable on RISC-V;
- arch/riscv/Makefile adds `_zicsr_zifencei`, the old CSR name `sbadaddr→stval`, etc. (GCC16/binutils);
- writes `/init` (**mounts devtmpfs**→device nodes appear automatically, extracts the virtual disk to /opt, starts a shell), the static device-node table, `/etc/passwd`, and bakes in `vdiskcat`;
- `scripts/config` enables `DEVTMPFS + DEVTMPFS_MOUNT` (double safeguard, so `/dev/aivado_operator` shows up).

> **Source not committed, only the change points are patched**: Linux 5.4 / BusyBox / toolchain are clean upstream; the **only new kernel source file** this project adds (the accelerator driver) is archived at `build-os/kernel-patches/aivado_operator.c`, and all other changes are in-place patches / config / here-docs inside the scripts. A reproducer running the `make -C build-os kernel` above applies everything fully automatically and **does not need to touch the kernel source tree by hand**. For the accelerator's run/debug/cache details on Linux see [docs/accelerator-on-linux.md](docs/accelerator-on-linux.md).

> ⚠️ The kernel must be **≥ 5.4**: modern rv32 glibc uses 64-bit time_t, which needs the time64
> syscalls from 5.1+; 5.0 boots but userspace deadlocks.

---

## 6. Recording Waveforms

In the GUI check "record waveform" + pick a depth (top-level/deeper) + a cycle count → Start → run to the cycle count then auto-stop → "📊 View waveform" opens gtkwave.
- Outputs FST format (~20× smaller than VCD).
- Depth 1 = top-level only (DRAM's AXI / the UART serial line / interrupts, the smallest and fastest); deeper shows SoC-internal interfaces.
- Baremetal mode is the best fit for recording waveforms to look at GPIO/SPI pin timing.

Command line: `TRACE=1 ./tb/tb_soc/run.sh` (produces `tb_soc.fst`), or baremetal `TRACE=1 ./build_run.sh ...`.

---

## 7. JTAG Debug (OpenOCD / GDB)

The platform includes an **OpenOCD-compatible JTAG debug module** (RISC-V Debug Spec 0.13): JTAG DTM → DMI →
Debug Module (`dm_sba.v`). Supports **halt/resume, single-step, software breakpoints (ebreak), read-write GPR·CSR,
System Bus Access (read-write memory/peripherals without halting the core)**. When debug is inactive all gating signals stay 0,
so **normal Linux boot is unaffected** (regression-confirmed). For the full write-up see [tools/openocd/README.md](tools/openocd/README.md).

### 7.1 Quick Self-Test (No OpenOCD Needed, Verified All PASS)
Drive DMI directly; in a few thousand cycles it runs halt→read misa/dpc→read-write GPR→single-step→software breakpoint:
```bash
cd tb/tb_soc
./build_vl/tb_soc +IMAGE=image.hex +DBGTEST +MAX_CYCLES=2000000
cat dbg_result.txt      # expect ERR=0, all 7 items PASS
```
There is also an SBA + halt/register self-test through a real JTAG TAP:
```bash
./build_vl/tb_soc +IMAGE=image.hex +JTAGTEST +MAX_CYCLES=3000000   # all PASS
```

### 7.2 Real OpenOCD Client (examine Verified to Pass)
Two terminals:
```bash
# Terminal A: start the simulation, open JTAG port 9999
cd tb/tb_soc && JTAG=9999 ./run.sh
# Terminal B: connect OpenOCD (examine passes, gdb server comes up on :3333)
openocd -f tools/openocd/aivado.cfg
```
Standard OpenOCD commands verified to work (telnet localhost 4444 or GDB's `monitor`):
```
halt ; reg pc            # pc (/32): 0x...
step ; reg pc            # single-step, PC +4
mdw 0x80000000           # read memory via SBA = 0x15c0006f
resume
```
The bridge supports OpenOCD connecting/disconnecting repeatedly (after one exits the simulation continues, and the next can reconnect directly).
> **Can't connect / commands unresponsive**: a `Bad file descriptor` report means a leftover openocd is holding the connection slot —— `pkill -9 openocd`
> and reconnect. After editing `jtag_rbb.cpp` you need `cd tb/tb_soc && ./build.sh` to rebuild (otherwise it's still the old one-shot connection).

### 7.3 GDB (gdb-multiarch Verified End-to-End)
```bash
gdb-multiarch vmlinux                  # or your .elf
(gdb) set arch riscv:rv32
(gdb) set remotetimeout 300            # in sim GDB's stepi single-step needs many JTAG round-trips, seconds per step; raise the timeout
(gdb) target extended-remote :3333
(gdb) info reg pc sp ra a0             # read registers (verified)
(gdb) x/2xw 0x80000000                 # read memory, first word 0x15c0006f (verified)
(gdb) set $a0 = 0x1234abcd             # write register (verified, read-back matches)
(gdb) monitor step                     # single-step (PC advances; much faster in sim than GDB's own stepi)
```
> In sim JTAG is oversampled bit by bit; GDB's own `stepi` needs many DMI round-trips + a full register read-back per step, taking seconds (triggers
> the OpenOCD keep_alive warning and retries); use `monitor step` to single-step on the OpenOCD side, which is faster. On real FPGA
> JTAG is parallel hardware and `stepi` is fast too.

---

## 8. FAQ

| Symptom | Cause / Fix |
|---|---|
| First character of a command eaten (`ls`→`s`) | tb serial injection races the timing boundary at the prompt instant; **leave a space before the command**. |
| `/opt` is empty | "virtual disk" not checked or `+DISK` not added; or `mkdisk.sh` not run. It is mounted only if boot shows "virtual disk mounted at /opt". |
| Garbled Chinese / `ls` colors | An old-version issue; the GUI now does incremental UTF-8 decoding + strips `\r` + strips ANSI; use the latest `gui/`. |
| GUI title-bar squares | The WSLg window manager font has no Chinese glyphs; the title has been changed to pure ASCII. |
| GUI window invisible | WSLg opened it off-screen: `xdotool search --name Aivado windowmove 60 60 windowactivate`. |
| ttyUL0 very slow | The real interrupt driver takes one trap+ISR per character, inherently slow; use hvc0 for speed. |
| `whoami: unknown uid 0` | Missing `/etc/passwd`; already added into rootfs (effective after rebuilding the kernel). |
| Fetch stall / boot hang | AXI ID routing: `biriscv_soc.v` must pass the core `ICACHE_AXI_ID=8 / DCACHE_AXI_ID=4` (already set). |
| External interrupt arrives once then hangs | sticky-SEIP: `biriscv_csr_regfile.v` needs to level-follow `ext_intr_i` (already fixed). |

---

## 9. Directory Quick Reference
| Directory | Contents |
|---|---|
| [src/](src) | RTL design ([core/top/icache/dcache](src) + [soc/](src/soc) + [soc/debug/](src/soc/debug) JTAG + [operator/](src/operator) accelerator operators) |
| [tb/tb_soc/](tb/tb_soc) | testbench (includes the JTAG remote_bitbang bridge); `tb/tb_soc_<op>/` = per-operator baremetal co-verification |
| [tools/openocd/](tools/openocd) | OpenOCD config + GDB debug notes |
| [bootloader/](bootloader) | SBI bootloader source |
| [build-os/](build-os) | rebuild the OS from source; `kernel-patches/` = archived kernel changes (including the accelerator driver `aivado_operator.c`) |
| [sdk/](sdk) | [baremetal](sdk/baremetal) + [Linux](sdk/linux) SDK (Linux includes the `acc_demo` accelerator app) |
| [gui/](gui) | serial console GUI |
| [scripts/](scripts) | make_hex.py |
| [image/](image) | prebuilt images |
| [docs/](docs) | operation guides + per-operator config + [accelerator Linux run/debug](docs/accelerator-on-linux.md) |

## Acknowledgments
biRISC-V core · riscv_soc peripherals · riscv-linux-boot (all ultraembedded) · Linux 5.4 · BusyBox 1.37.0 · RISC-V GNU toolchain.
