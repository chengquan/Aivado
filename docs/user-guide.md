# Aivado User Guide — Simulation / Verification Layer

**RV32 Linux SoC simulation platform** — the **verification & bring-up layer** of the Aivado framework
(*An Open-Source Framework for Rapid AI SoC Generation and Deployment*). Aivado's full scope = unified
operator→SoC composition + analytical HW/NN-mapping DSE + automated project generation (FPGA + ASIC-ready
RTL); **this document covers only the RTL-simulation / Linux-bring-up part**.

> **★ What Aivado is (paper positioning) + repo↔paper mapping**: see a document that is not in this release
> (authoritative anchor: 3 capabilities, `Nin/Nout ↔ Tin/Tout`, FPGA+ASIC, paper-estimate vs board-measured).
> **NN-model DSE→generate→deploy flow**: GUI [../gui/README_node_editor.md](../gui/README_node_editor.md) + DSE `models/dse.py`.
> For **ZCU102 board reproduction of the six NN models**, see a document that is not in this release (the single authoritative entry point).

On WSL / Linux, run a fully-from-source-built RV32IMA Linux 5.4 on a cycle-accurate simulation of the **biRISC-V** dual-issue core + all-RTL peripherals (UART / Timer / GPIO / SPI / interrupt controller), together with an SBI bootloader, a dual-track (baremetal / Linux) SDK, a virtual disk, and a serial-console GUI.

| Item | Content |
|---|---|
| Kernel | Linux 5.4.0 (rv32ima, glibc) |
| Core | biRISC-V dual-issue RV32IMA + Zicsr, sv32 MMU |
| Peripherals | riscv_soc: uart_lite / timer / gpio / spi / irq_ctrl (all real RTL) |
| Simulation | Verilator (pure RTL, `--binary --timing`) |
| Boot | SBI bootloader (emulates atomic instructions in M-mode, provides an hvc0 console) |

> **Naming**: **Aivado** refers to the whole platform/distribution; **biRISC-V** refers to the CPU core it adopts (derived from ultraembedded/biriscv, keeping the original name for attribution).

---

## 1. What is this

Aivado is a complete RISC-V SoC platform: it runs a fully-from-source-built RV32IMA Linux on a cycle-accurate simulation of the open-source biRISC-V core plus a full set of real-RTL peripherals, and lets you interact with the running Linux through a serial-console GUI (or a terminal). The system image is already built and placed under `image/`, so you **do not need to compile the toolchain or kernel yourself** — just install the dependencies, build the simulator, and boot. To rebuild the entire system from scratch, see Chapter 9.

**Data flow**

```
GUI / terminal ──serial bytes──> tb_soc (Verilator: biRISC-V core + all-RTL peripherals)
                            └── loads image/*.elf (SBI + kernel + initramfs)
```

**Memory map** (physical addresses)

| Region | Base | Notes |
|---|---|---|
| DRAM | 0x80000000 | Kernel RAM 64MB; simulated DRAM 72MB; virtual-disk area @0x82000000 (read out by /init early at boot) |
| irq_ctrl | 0x90000000 | Xilinx INTC |
| timer | 0x91000000 | |
| uart_lite | 0x92000000 | RX@0 TX@4 STATUS@8 |
| spi_lite | 0x93000000 | CR@0x60 SR@0x64 DTR@0x68 DRR@0x6c SSR@0x70 |
| gpio | 0x94000000 | DIR@0 IN@4 OUT@8 |
| qspi_lite | 0x95000000 | QSPI flash controller (XIP window 0xA0000000) |
| acc CSR | 0x96000000 | Aivado accelerator control (windowed: +win*0x40000) |
| acc MMIO | 0x97000000 | Accelerator on-chip SRAM MMIO window |
| acc DMA pool | 0x84000000 | Linux accelerator DMA buffer (non-cached) |

Reset vector = 0x80000000.

---

## 2. Directory structure

```
Aivado/
├── README.md / REPRODUCE.md         overview / full reproduction guide
├── src/                             RTL design
│   ├── core/ top/ icache/ dcache/   biRISC-V dual-issue core
│   └── soc/                         riscv_soc peripherals + interconnect + biriscv_soc integration top
│       └── debug/                   JTAG debug modules (jtag_dtm/dm_sba/dm_axi_master/riscv_debug)
├── tb/tb_soc/                       testbench (pure Verilog, includes the JTAG remote_bitbang bridge)
├── tools/openocd/                   OpenOCD configuration + GDB debug notes
├── bootloader/                      SBI bootloader source
├── build-os/                        rebuild the OS from source: Makefile + scripts + configs + kernel patches + dts
├── sdk/                             writing programs: baremetal/ (bare metal) + linux/ (user space)
├── scripts/make_hex.py              ELF → $readmemh hex
├── gui/                             serial console GUI
├── image/                           prebuilt OS images (hvc0 / ttyul0)
└── docs/                            this guide
```

Every folder has its own README.md explaining what that layer is and how to use it.

---

## 3. Environment setup

Operating system: Windows 11 + WSL2 (Ubuntu recommended), or any native Linux. Windows 11's WSLg ships with graphics support, so the Tkinter GUI can pop up directly.

```bash
sudo apt update
sudo apt install -y gtkwave device-tree-compiler \
                    python3 python3-tk gcc-riscv64-unknown-elf \
                    build-essential git
```

| Package | Purpose |
|---|---|
| verilator **>= 5.0** (not from apt: Ubuntu 22.04 ships 4.038, too old; see [REPRODUCE.md](../REPRODUCE.md) section 1) | Compiles Verilog RTL into a pure-RTL simulation binary |
| gtkwave | View waveforms (FST) |
| device-tree-compiler | Compile the device tree (dts) |
| python3-tk | GUI |
| gcc-riscv64-unknown-elf | Baremetal SDK toolchain |
| openocd (optional, 0.12+) | JTAG debug client (Chapter 8.5) |
| gdb-multiarch (optional) | GDB debugging, connects to OpenOCD's gdb server |

> Running the pre-built image does **not** require a Linux cross-toolchain; only rebuilding Linux from source (Chapter 9) requires you to build the rv32ima-linux glibc toolchain yourself. The libsystemc-dev / binutils-dev / libelf-dev that earlier versions depended on are **no longer needed** (the testbench switched to pure RTL).

---

## 4. Quick start (using the pre-built image)

```bash
# 4.1 Build the simulator (once, pure RTL, about 1-2 minutes)
cd tb/tb_soc && ./build.sh && cd ../..

# 4.2 Boot Linux -- option A: GUI (recommended)
python3 gui/biriscv_soc_console.py
#   Set the mode to Linux, select hvc0, click ▶Start, wait for the ~ # prompt

# 4.2 Option B: command line only
./tb/tb_soc/run.sh
```

After reaching `~ #`, try:

```sh
uname -a
cat /proc/cpuinfo      # isa: rv32ima  mmu: sv32  ← biRISC-V core
ls /
```

> Cycle-accurate RTL simulation is slow, and the old figure here ("tens of seconds to a few minutes") was off by one to two orders of magnitude. **Measured 2026-09-25** (Verilator 5.038, 4 threads, WSL on Windows, `MAX_CYCLES=400000000`): the simulator runs at **about 1.08 ms of simulated time per wall-clock second** (measured twice: 4 s / 3613 s and 12 s / 11145 s of wall). `Run /init as init process` appears at **~382M cycles** and the **`~ #` prompt at ~400M cycles = about 62 minutes of wall time**; the 1.2B-cycle run took 3 h 6 min in total. So budget **an hour** to reach a prompt and set `MAX_CYCLES` well above 400M (`run.sh`'s default is fine; **400M is not**). What that proves end to end: the kernel boots, `printk: console [hvc0] enabled`, `smp: Brought up 1 node, 1 CPU`, `aivado_operator: /dev/aivado_operator ready (CSR 0x96000000 MMIO 0x97000000 DMA 0x84000000+0x400000)` -- the accelerator driver binds -- `/init` starts, the busybox banner prints, and a command fed over the UART is answered: `uname -a` -> `Linux rv32 5.4.0 #20 SMP ... riscv32 GNU/Linux`. **So in simulation the shell is reachable and interactive, not merely 'it boots'.**
>
> ⚠ **Feeding commands (`INPUT=`) has a rate trap.** The bench injects one byte every 256 cycles from `INPUT_DELAY` onward, so a whole script is delivered within ~60k cycles -- if that lands before the shell exists, it is simply lost. The 1.2B run used `INPUT_DELAY=390000000` and **only the last line made it** (which is why exactly one `uname -a` was answered and the earlier lines produced nothing). Put `INPUT_DELAY` **at or after the prompt (~410M)**; for several commands, use separate runs or pad the file so each one lands after the previous has finished.
>
> ⚠ **Two ways to misread this log.** (1) The kernel's own timestamps are **2x inflated in simulation**: `tb/tb_soc/tb_soc.v` drives the clock at 100 MHz (`always #5`) while `build-os/dts/config32*.dts` declares `timebase-frequency = 50000000` (which is right for the board). So `[7.64] Run /init` is 3.82 s of simulated time, not 7.64 -- the same family of trap as `CYC_PER_MS` defaulting to 25 MHz in the CNN firmwares. Count cycles, not kernel seconds. (2) Verilator's own `speed ... us/s` line is **per CPU-second summed over its threads**, not per wall-clock second: that run printed `speed 266.690 us/s`, and indeed 4 s / 14998.685 s of CPU = 266.7 us/s while 4 s / 3613.5 s of wall = 1.107 ms/s -- a 4x gap, because it ran on 4 threads. Divide by wall time if you want to predict how long you will be waiting. (3) **The first character of a command is occasionally eaten** (`ls`→`s`): **leave a leading space** before typing the command to work around it.

---

## 5. Two console variants

| Image | Console | Characteristics |
|---|---|---|
| `image/…-hvc0.elf` (default) | SBI (hvc0) | Polling-based, **fast**; the UART is still real RTL, but the kernel accesses it via SBI |
| `image/…-ttyul0.elf` | Kernel uartlite driver (ttyUL0) | **Real interrupt-driven path** (irq_ctrl + uartlite), slower but most authentic |

Command-line switch: `ELF=image/biriscv-linux-5.4-ttyul0.elf ./tb/tb_soc/run.sh`; in the GUI, select it from the "Mode=Linux" dropdown. ttyUL0 goes through real interrupts (one trap + ISR per character) and is slower; use hvc0 for daily work, and ttyUL0 to validate the real driver stack.

---

## 6. Writing programs: baremetal (no OS, fastest iteration)

Run directly on the core and drive peripherals by writing MMIO directly — it comes up in just a few thousand cycles. See `sdk/baremetal/README.md` for details.

```bash
cd sdk/baremetal
./build_run.sh examples/hello_uart.c     # build + run, UART output within a few seconds
./build_run.sh examples/gpio.c           # toggle GPIO
TRACE=1 ./build_run.sh examples/gpio.c   # record a waveform to view the gpio_out pin
```

To write your own: drop a `.c` in `examples/` (`#include "../bm.h"`, write an `int main()`), then `./build_run.sh examples/yours.c`. You can also select and run it under "Mode=Baremetal" in the GUI. The toolchain uses `riscv64-unknown-elf-gcc -march=rv32ima_zicsr` (zicsr is required to use csr instructions).

---

## 7. Writing programs: Linux userspace (two routes)

Run as a process, driving peripherals via `/dev/mem` mmap. See `sdk/linux/README.md` for details.

### Route A: virtual disk (recommended, changing programs doesn't rebuild the kernel)

```bash
cd sdk/linux
./mkdisk.sh              # build examples/ → tb/tb_soc/disk.hex (~a few seconds)
```

In the GUI (Linux mode), tick "Virtual disk" and boot → after `~ #` (leaving a leading space):

```sh
 ls /opt                # gpio_mmap  hello
 hello
 gpio_mmap
```

After changing a program, just re-run `./mkdisk.sh` + restart the simulation — **the kernel stays untouched**.

> How it works: the program cpio is placed at 0x82000000 (kernel RAM is now 64MB, the tb DRAM model is 72MB). At boot, `/init` uses `vdiskcat` (reading via /dev/mem **mmap**) to unpack it to `/opt`.

### Route B: bake into initramfs (distributed with the image, incremental kernel rebuild ~1-2 minutes)

```bash
cd sdk/linux
./build_install.sh      # build + install into rootfs/usr/bin + rebuild the kernel image
```

The program goes into `/usr/bin`. You must first have built the Linux toolchain (Chapter 9).

---

## 8. Recording waveforms

In the GUI, tick "Record waveform" + choose depth + cycles → boot → it auto-stops when the cycle count is reached → click "📊 View waveform" to open gtkwave.

- Outputs FST format (about 20× smaller than VCD).
- Depth 1 = top level only (DRAM's AXI / UART serial lines / interrupts — smallest and fastest); go deeper to see SoC-internal interfaces.
- Baremetal mode is the best fit for recording waveforms of GPIO / SPI pin timing.

Command line: `TRACE=1 ./tb/tb_soc/run.sh`, or baremetal `TRACE=1 ./build_run.sh ...`.

---

## 8.5 JTAG debugging (OpenOCD / GDB)

The platform ships an **OpenOCD-compatible JTAG debug module** (RISC-V Debug Spec 0.13): JTAG TAP/DTM → DMI → Debug Module (`src/soc/debug/dm_sba.v`). Capabilities: **halt/resume, single-step, software breakpoints (ebreak, encoded `0x00100073`), read/write GPR·CSR, System Bus Access (read/write memory/peripherals without halting the core)**. All debug logic is gated and stays at constant 0 when inactive — **normal Linux boot is unaffected**. Full documentation and pitfalls are in [`tools/openocd/README.md`](../tools/openocd/README.md).

> The JTAG TAP accesses the Debug Module via DMI and **occupies no physical address space**; SBA has its own AXI master port connecting to a spare SoC inport, and can read/write the entire memory map from Chapters 1/2 (DRAM/uart/gpio/…).

### 8.5.1 Quick self-test (no OpenOCD needed)
Drive DMI directly; in a few thousand cycles it runs halt→read register→single-step→software breakpoint:
```bash
cd tb/tb_soc
./build_vl/tb_soc +IMAGE=image.hex +DBGTEST +MAX_CYCLES=2000000
cat dbg_result.txt        # expected ERR=0, all 7 items PASS
./build_vl/tb_soc +IMAGE=image.hex +JTAGTEST +MAX_CYCLES=3000000   # self-test through the real TAP, all PASS
```

### 8.5.2 Real OpenOCD client
```bash
# Terminal A: start the simulation, open the JTAG port
cd tb/tb_soc && JTAG=9999 ./run.sh
# Terminal B: connect OpenOCD (examine passes, gdb server starts on :3333)
openocd -f tools/openocd/aivado.cfg
```
Standard commands (telnet localhost 4444): `halt` / `reg pc` / `step` (PC +4) / `mdw 0x80000000` / `resume`.

> The bridge supports repeated OpenOCD connect/disconnect without restarting the simulation. **Cannot connect, reports `Bad file descriptor`, or commands (including those in the GUI) do nothing at all** — almost always a leftover openocd occupying the simulation's single connection slot: `pkill -9 openocd` and reconnect. (If you changed `jtag_rbb.cpp`, you must `cd tb/tb_soc && ./build.sh` to recompile.)

### 8.5.3 GDB
```bash
gdb-multiarch vmlinux
(gdb) set arch riscv:rv32
(gdb) set remotetimeout 300
(gdb) target extended-remote :3333
(gdb) info reg pc sp ra a0       # read registers
(gdb) x/2xw 0x80000000           # read memory (through SBA)
(gdb) monitor step               # single step (in simulation faster than GDB's own stepi)
```
> Verified end-to-end with OpenOCD 0.12 + gdb-multiarch 15.1 (connect / read-write registers / read memory / single-step). examine (recognizing the core) is fast (~0.1 s); only GDB's built-in `stepi` is slow in simulation (multiple JTAG round-trips per step, seconds), so use `monitor step` for speed; on real FPGA, `stepi` is not slow either.

## 8.6 QSPI flash: programming / boot from flash / update

> **Simulation only** — verified against a behavioural flash model, never on a board; flash boot is disabled in hardware on both boards and ZCU102's PL cannot reach a flash at all.

The platform ships an off-chip **QSPI flash** (behavioral model = W25Q128, JEDEC `EF 40 18`), hung on a jtagspi proxy (sharing the same TAP as the RISC-V debug, IR=0x12). It supports **programming/reading back with standard OpenOCD flash commands**, and can also make the CPU **boot from flash** (two ways). Detailed principles / troubleshooting are in [`docs/QSPI-flash.md`](QSPI-flash.md).

**① Program / read back flash** (command line, terminal C connected via telnet:4444):
```tcl
flash probe qspi0                          # read the JEDEC ID, identify the device (probe must come first)
flash write_bank qspi0 /path/app.bin 0x0   # program to flash offset 0 (explicit bank name)
flash verify_bank qspi0 /path/app.bin 0x0  # verify
flash read_bank  qspi0 /tmp/back.bin 0x0 256
```
> ★ Use `flash write_bank qspi0` (by bank name + intra-bank offset), **do not use `flash write_image`** — the main cfg sets the default target to `riscv.cpu` (for mdw/mww), and `write_image` looks up the bank by file/CPU address, which reports `no flash bank found for address ...`. The "offset" is the offset within the flash chip (`0x0` = chip head), **not** the CPU-mapped address (XIP's 0xA0000000 / DRAM's 0x80000000).

**② Boot from flash — two ways** (selected by the one-bit I/O `boot_mode_i`):
- **copy-to-RAM**: the bootloader (`qspi_qe_init`+`qspi_boot`) copies the first 4KB of flash to DRAM `0x80000000`, then releases the CPU. The program links at `0x80000000`. Preloading the image with `+QSPIBOOT` takes this path.
- **Quad XIP**: on reset the CPU **fetches in place** directly from the flash-mapped window `0xA0000000` via `0xEB` four-wire (Quad I/O), without copying to RAM. The program links at `0xA0000000` (`link_xip.ld`+`crt0_xip.S`). `+XIPBOOT` takes this path.

**③ JTAG program flash → restart and boot from flash** (real-machine flow): after programming flash, issue a standard **`ndmreset`** (`dmcontrol.ndmreset`, which resets the entire system except the DM) → the bootloader re-copies from the just-programmed flash to DRAM → the CPU runs.
```bash
./tools/openocd/jtag-flash-boot.sh helloworld   # build→program→ndmreset→boot from flash→print
```
> `ndmreset` is a real-machine standard DM capability, **replacing the earlier simulation "doorbell"** (writing a magic value to a magic address so the tb asserts reset — that was just testbench code, does not exist on real hardware, and should not be treated as a reset source).

**④ After updating flash, make the XIP program run the new one**: XIP instruction fetches enter the I-cache, so after changing flash, a direct resume will hit the **old cache** and run old instructions — you must first `fence.i` to clear the I-cache. One-shot script:
```bash
./tools/openocd/flash-update-icache-test.sh fencei   # program A and run→update to B→fence.i flushes the cache→B runs
```

**⑤ GUI one-click**: tick "JTAG debug" and boot → connect OpenOCD → click the **"▶ QSPI flash Advanced"** collapsible at the bottom:
- Row 3 "QSPI flash": `Probe flash` / `File@offset Program` (= `write_bank`, fill offset with `0x0`) / `Verify` / `Read back`.
- Row 4 "flash direct read/write": fill in address/data, drive the qspi_lite controller read/write via SBA.
- Row 5 "XIP update→run": `Update flash+clear cache+run (XIP)` (program + fence.i + resume in one click), etc.
- Row 6 "JTAG copy boot": `Program flash+ndmreset→copy to DRAM and run` (paired with the top "JTAG copy boot" mode).

> ⚠️ **Flash-boot-type buttons must be matched with the corresponding boot mode; don't use them in Linux/baremetal mode**: Row 5 (XIP update→run) must be started in "QSPI XIP boot" mode, and Row 6 in "JTAG copy boot" mode. Both require the CPU to start from a **clean reset state** (equivalent to a real-machine `reset halt`). If you click them in Linux mode, the CPU is running in kernel mode (MMU on) and gets halted mid-flight; when it resumes to `0xA0000000` to run a baremetal program, both permissions and addresses are wrong (`csrw mie` has no M privilege, page-table translation is garbage, the baremetal stack collides with Linux memory) → **it simply runs off the rails**. This is not a bug; the combination "take over a running Linux to run baremetal" simply does not hold.

> For an XIP program, first `./sdk/baremetal/build_xip_bin.sh xip_helloworld` to build the `.bin` (in `sdk/baremetal/build/`, which the GUI browse box opens by default). Full GUI documentation is in [`gui/README.md`](../gui/README.md).

---

## 9. Rebuild the entire OS from source

The external sources (Linux 5.4 / BusyBox / toolchain) are huge, are not checked into the repo, and are fetched by `build-os/Makefile`. See `build-os/README.md` for details.

```bash
# 1) Toolchain: fetch the sources + build the rv32ima-linux GCC (slow, ~1 hour)
make -C build-os clone_toolchain
make -C build-os build_gcc_linux
# 2) Kernel 5.4 + BusyBox 1.37.0 sources
make -C build-os clone_kernel           # torvalds/linux @ v5.4
make -C build-os clone_busybox          # busybox @ 1_37_0
# 3) Build (uses the configs/patches/dts in build-os/)
make -C build-os busybox kernel image   # rootfs → kernel → image -> image/
```

> ⚠️ The kernel must be ≥ 5.4: modern rv32 glibc uses a 64-bit time_t, which needs the time64 syscalls from 5.1+; a 5.0 kernel boots but userspace deadlocks.

---

## 10. Kernel changes auto-applied by `_kernel54.sh`

From a clean Linux 5.4 source, the build script automatically applies the changes this platform requires (no manual editing of the kernel source):

1. **Xilinx INTC driver**: overwritten with `build-os/kernel-patches/irq-xilinx-intc.c`, adding the root interrupt handler `xil_intc_handle_irq` + `set_handle_irq` (5.4 RISC-V has no `riscv,cpu-intc` domain, so you must wire the root yourself).
2. **Kconfig**: make `XILINX_INTC` selectable on RISC-V (originally 5.4 only MicroBlaze/Zynq).
3. **arch/riscv/Makefile** add `_zicsr_zifencei`; **old CSR names** `sbadaddr→stval` / `sptbr→satp` / `mbadaddr→mtval` (adapting to GCC16 / new binutils).
4. **.config**: enable XILINX_INTC / SERIAL_UARTLITE / DEVMEM / virtual-disk-related options, etc.
5. **rootfs**: write `/init` (mount proc/sys, unpack the virtual disk to /opt, start a shell), device nodes, `/etc/passwd`, bake in `vdiskcat`.

In addition, there are two RTL fixes to the core itself (in `src/`): AXI ID routing (`biriscv_soc.v` passing `ICACHE_AXI_ID=8 / DCACHE_AXI_ID=4`), and changing sticky-SEIP to level-following (`biriscv_csr_regfile.v`).

---

## 11. FAQ

| Symptom | Cause / fix |
|---|---|
| First character of a command eaten (`ls`→`s`) | Serial-injection timing boundary; **leave a space before the command**. |
| `/opt` is empty | Didn't tick "Virtual disk" / didn't add `+DISK` / didn't run `mkdisk.sh`. It's only mounted if you see "Virtual disk mounted to /opt" at boot. |
| Chinese / `ls` color garbled | The GUI does incremental UTF-8 decode + strips `\r` + strips ANSI; use the latest `gui/`. |
| Blocks in the GUI title bar | The WSLg window manager font has no Chinese glyphs; the title has been changed to pure ASCII. |
| GUI window not visible | `xdotool search --name Aivado windowmove 60 60 windowactivate`. |
| ttyUL0 very slow | Real interrupt-driven, one trap+ISR per character — inherently slow; use hvc0 for speed. |
| `whoami: unknown uid 0` | Missing `/etc/passwd`, now added in rootfs (takes effect after rebuilding the kernel). |

---

## 12. Acknowledgments / license

- CPU core RTL: ultraembedded/biriscv (Apache 2.0)
- SoC peripherals / interconnect RTL: ultraembedded/riscv_soc (Apache 2.0)
- SBI bootloader: ultraembedded/riscv-linux-boot (MIT)
- Linux 5.4 · BusyBox 1.37.0 · RISC-V GNU toolchain (all compiled from source)

License files: root `LICENSE.biriscv-riscv_soc-Apache-2.0` (core/peripherals), `bootloader/LICENSE.md` (bootloader).
