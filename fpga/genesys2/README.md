# Genesys2 Board Bring-up (Digilent Genesys2, XC7K325T-2FFG900C)

## Current scripts (2026-12-04)

A separate sub-project (Kintex-7, DDR3), not part of the ZCU102 delivery lines.
One-off scripts from single experiments are in [scripts/archive/](scripts/archive/).

| Script (in `scripts/`) | What it does |
|---|---|
| `run_stage1_bringup.sh --stage-only` then `run_stage2.sh` | daily build: DDR3 + operators + Linux → `genesys2_linux.bit` + the three Linux segments |
| `run_stage1_bringup.sh` | first light of a new board (on-chip BRAM, pool + hello) |
| `send_image.py`, `elf2regions.py`, `hex32to256.py`, `pack_flash.py` | load images through the UART loader; make BRAM / flash images |
| `isa28/` | the ISA28 (instruction-word SECDED) builds and board tests |
| `tinystories/`, `tinystories/win/` | TinyStories-8M on the board (build, JTAG boot, chat) |


> _Part of **Aivado** — an open-source framework for rapid AI SoC generation & deployment. Repo ↔ paper map (sections, terms, numbers): a document that is not in this release._

> Sibling port: [../zcu102/](../zcu102/) (Zynq UltraScale+ ZCU102). It **shares** this directory's
> `rtl/{axi4_bram,axi_router2}.v`, `sw/{loader.c,link_*.ld}` and `scripts/{send_image,elf2regions}.py`
> rather than copying them — if you change one of those, you are changing both boards.
> See [../README.md](../README.md).

Put the GUI-exported QSoC project onto real hardware. Three phases. **The board operation manual (from zero to Linux, copy-paste ready) is in [board-bringup-to-linux.md](board-bringup-to-linux.md).**

## Phase Roadmap

| Phase | Memory | Program Loading | Acceptance | Status |
|---|---|---|---|---|
| ① Power-on | On-chip axi4_bram 256KB (program baked into bitstream) | None (readmemh) | UART hello + echo, LED heartbeat | **Board bring-up passed** (2026-07-09, user tested) |
| ② Real DDR3 + operators | MIG 7-series (on-board 1GB) + axi_clock_converter | UART loader (boot ROM @0x8F000000) | DDR self-test + Linux to shell + **operators on board** | ✅**Full chain runs on board** (2026-07-10 v7 tested: bare-metal MNIST **16/20** bit-identical with simulation; under Linux `acc_mnist_int8` 16/20 + `acc_demo all` **all nine operators PASS** (including convres, all four board-level bugs closed on hardware 2026-07-11). Five operators, SoC 25MHz, **baud rate 1M**, WNS +0.04, LUT 71.2%) |
| ③ Boot + Debug | Same as ② | **On-board USB (J17) direct to RISC-V JTAG** + **QSPI flash self-boot** (SW0 selects, STARTUPE2 borrows CCLK, BOOT_DST=0x8F000000 parameterized) | GDB/telnet halt/breakpoint/read memory; SW0=self-boot Linux without a host PC | ✅**JTAG debug tested and passing** (2026-07-11: online halt/read registers/read accelerator CSR while Linux runs, tap 0xdeb10001; Nuclei openocd D2xx driver-free). QSPI self-boot v10 tested and passing (SW0 down=flash / up=UART, switchable back and forth). ⚠️UART loader mode requires **SW0 toggled down** |

> ⚠️**Four major board-level bugs fixed** (fixed 2026-07-10):
> AWLEN live-wire (deadlock) / read crossing 4KB (data corruption) / **accumulator multi-always sharded memory writes** (7 sites across the operator family) /
> **data crossbar ID truncation** (convres read deadlock with 5 operators) — none of the four are visible in simulation or fall into the default-configuration blind spot,
> newly added +AXI_AUDIT/+MEMRAND/XBAR_TRACE/gate-level netlist back-annotation bisection and the board-level diagnostic acc_diag are kept on standby.

## One-Click Build (WSL side)

```bash
cd fpga/genesys2/scripts
# Daily: Phase ② (DDR3 + all operators + Linux) — this is the main build entry
OPS='["conv","convint8","elem","matrix","pool"]' ./run_stage1_bringup.sh --stage-only  # export RTL first
./run_stage2.sh                             # produce genesys2_linux.bit + Linux three segments

# Phase ① (first power-on probe for a new board, on-chip BRAM, no DDR/operators):
./run_stage1_bringup.sh                     # pool single operator + hello → genesys2_top.bit
```

Flow: ① export self-contained project (pool minimal tier, GUI same-source) → ② riscv-gcc compiles the bare-metal program, make_hex converts it into the `$readmemh` image (linker script `sw/link_bram.ld`, LENGTH=256K) →
③ staging is placed at `/mnt/c/qsoc_fpga/stage1` (clean Windows Vivado path) →
④ `vivado.bat -mode batch -source build_stage1.tcl` produces the bitstream + timing/resource reports directly in non-project mode.

## Key Design Facts

- **Clock**: on-board 200MHz differential → manually instantiated MMCME2_BASE (×5/÷20) → **50MHz SoC single clock**.
  No clk_wiz IP — Phase ① has zero Xilinx IP, fully script-portable.
- **UART baud rate**: `uart_lite.v`'s BIT_DIV defaults to 24 (simulation tier); synthesis passes
  `UART_BIT_DIV=433` → 50MHz/434 ≈ **115200 8N1** (configure the terminal accordingly).
- **Required macro**: `DRAM_WIDE` (always-on configuration, actually used by src RTL).
- **Pins** (taken from Digilent's official Genesys-2-Master.xdc): sysclk AD12/AD11 (LVDS),
  reset key R19 (active-low), UART Y20 (into FPGA = SoC RX) / Y23 (out of FPGA = SoC TX,
  Digilent naming is from the FTDI perspective), LED T28/V19/U30/U29. CFGBVS GND / CONFIG_VOLTAGE 1.8.
- **Memory**: `rtl/axi4_bram.v` implements the mem_* AXI subset of biriscv_soc (INCR/WRAP burst,
  no size signal so beats are always full, synchronous read one cycle), address taken modulo capacity; `MEM_INIT_FILE` uses
  the word-index @ format of `scripts/make_hex.py`.
- **boot_mode_i=1** (direct release): the CPU fetches from 0x80000000 right out of reset, no QSPI boot.
- **tie-off**: JTAG (TMS=TDI=1 holds test-logic-reset), SPI/GPIO/QSPI left unconnected;
  the `tdmi_*` ports exist only under SIM_SELFTEST and are absent in the synthesized state.
- **LED**: 0=boot_done, 1=heartbeat (~1.5Hz), 2=MMCM locked, 3=UART TX activity.

## Phase ② Usage (Linux on board)

```bash
./scripts/run_stage2.sh                  # rebuild bitstream (prerequisite: stage2 directory already has ip_repo)
# Program C:\qsoc_fpga\stage2\genesys2_linux.bit → wait for LED0 to light (DDR calibration done)
cd /mnt/c/qsoc_fpga/stage2 && python3 <repo>/fpga/genesys2/scripts/send_image.py \
    --port COMx --baud 1000000 \
    --test 0x80000000:0x100000 \
    --load linux_0_0x80000000.bin@0x80000000 \
    --load linux_1_0x80400000.bin@0x80400000 \
    --load linux_2_0x83000000.bin@0x83000000 \
    --load disk.cpio.bin@0x82000000 --go 0x80000000
```
Loader protocol: R=write segment (byte-by-byte running checksum) T=DDR self-test (address pattern) G=jump (dcache_flush+fence.i first).
Note: baud rate follows the SoC clock — the all-operator version at 25MHz = **1000000** (BIT_DIV defaults to 24); configure the serial terminal to match.
The disk segment = virtual disk of Linux user-space programs (acc_mnist_int8/acc_demo/hello, auto-extracted to /opt on boot);
Linux also boots without the disk segment (initramfs built-in), just without the accelerator applications.

## Board Files (board_files)

`board_files/` (vendored from [Digilent/vivado-boards](https://github.com/Digilent/vivado-boards)
new/board_files/genesys2 rev H) has been installed into the local Vivado at
`C:\AMDDesignTools\2025.2\Vivado\data\boards\board_files\genesys2\`,
and `get_board_parts` returns `digilentinc.com:genesys2:part0:1.1`. When switching machines, copy this directory to the same location
(or use `set_param board.repoPaths`). Among these, **mig.prj = the complete MIG preset for the on-board DDR3** (used directly in Phase ②,
no need to manually fill in the die/pins); in the GUI, New Project → Boards select Genesys 2.

## Board Operation

1. `run_stage1_bringup.sh` produces `/mnt/c/qsoc_fpga/stage1/genesys2_top.bit`;
2. Vivado Hardware Manager (or `djtgcfg`) programs the bit;
3. In Windows Device Manager find the Genesys2 USB serial port, terminal at **115200 8N1**;
4. Expected: LED2 (locked) steady on, LED1 heartbeat blinking, LED0 (boot_done) on, the serial port prints
   `==== biRISC-V bare-metal Hello (no OS) ====` and echoes typed characters.

## Known Limits

- Phase ① BRAM has only 256KB and the address wraps modulo: the program must be linked with `sw/link_bram.ld`;
  do not run a program that accesses >256KB (the same goes for accelerator DMA — in Phase ① don't dispatch large-buffer tasks).
- Timing: 50MHz is very relaxed for biRISC-V (-2 speed grade K7); if raising the frequency, first check
  the WNS in `post_route_timing.rpt`.
- The verilator lint command for the board-level top (including Xilinx primitive stubs) is in the git log of this directory's first commit note.

## Phase ① Measured Results (2026-07-09, Vivado 2025.2, pool single operator + hello_uart)

- **genesys2_top.bit generated successfully**; post-route **WNS = +2.29ns @50MHz** (could go up to ~65MHz), hold clean.
- Resources: LUT 21,361 (10.5%) / FF 14,233 (3.5%) / **BRAM 82/445 (18.4%)** — huge headroom across the die,
  ample room for swapping in larger operator combinations later.
- Synthesis troubleshooting log (rules baked into build_stage1.tcl):
  ① simulation files mixed into the exported rtl/ — `flash_model/` (flash behavioral model) and `shared_misc/04_Perip/`
    (tb task library) are not synthesizable, filtered out when rtl.f is read;
  ② **BRAM inference pitfall**: the axi4_bram read register was initially in an async-reset always block → the whole 256KB
    fell into LUT distributed RAM (132K RAMD64E, the device has only 64K), blowing up the die directly; after switching to the
    "synchronous read + enable + no reset" standard template, LUT as Memory went 131,920 → 848;
  ③ the `tdmi_*` ports exist only under SIM_SELFTEST and must not be connected in the board-level top;
  ④ include headers come in three modes: `*.vh` + `*_defs.v` + `*_defines.v` (the CPU side is called biriscv_defs.v);
  ⑤ WSL calling Windows Vivado: must use `cmd.exe /c 'C:\...\vivado.bat ...'` (bash executing
    the .bat directly gets interpreted by the shell; paths with quote escapes get taken literally by cmd).
