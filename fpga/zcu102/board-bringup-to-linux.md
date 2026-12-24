# ZCU102 Board Bring-up — From Zero to a Linux Shell

> Applies to: a **pure-PS** stage ② bitstream + UART loader. Main repository: `zcu102_linux_pso.bit`
> (`fpga/zcu102_psddr/build_linux_pso.tcl`, all five operators at Tout 8). Exported project: `zcu102_ps.bit`
> (`fpga/zcu102/scripts/run_stage2.sh`, in `<project>/build_fpga_zcu102/`). Rebuild procedure at the end.
>
> ⚠️ **Linux on the pure-PS platform has booted in simulation only** (2026-12-09, `tb/tb_soc` with the Linux bit's width
> and macros; record a document that is not in this release). `build_linux_pso.tcl` has not
> been built yet, and nobody has run this procedure on the board with a pure-PS bit. The loader, the image transfer and the
> Linux boot themselves were run on a real ZCU102 on 2026-10-03, on the PL DDR4 stage ② top that was removed on 2026-12-09
> (history; see [README.md](README.md) Status). The programming step (FSBL → bit → `psu_init`) is the one every delivered
> pure-PS bit uses on the board. Where a step is an inference rather than a measurement, it says so.
> On a board you have never run this on, **do stage ① first**.

## Step 0: Cabling (one-time)

1. **12V power** into the barrel jack, main switch to ON;
2. USB cables to the PC: **J2** (silkscreen USB JTAG, Digilent module — xsct programs the PS and the bit through it)
   + **J83** (silkscreen USB UART, the CP2108 quad bridge — the console);
3. Windows Device Manager → Ports: the CP2108 enumerates **four** COM ports.
   ⚠️ The one wired to the **PL** (pins E13/F13) is *not* the PS console. It is CP2108 **Interface 2**
   (`COM12` on the machine used here; the number varies, the interface index does not).
4. Set the boot-mode DIP **SW6** to JTAG mode: the xsct step resets the system and downloads the FSBL over JTAG, and a PS
   image booting from SD on its own can hold the console COM port busy and confuse you.
5. Install pyserial once: `pip install pyserial`. You also need `xsct` (Vitis / Vivado install) on PATH.

## Step 1: Bring up the PS and program the bit (required on every power-up; lost on power-off)

The SoC's DRAM is the **PS DDR4**, so the PS has to be up before the RISC-V touches DRAM. Do not program with the Vivado
Hardware Manager alone: the bit would configure, but the PS DDR would not be initialised.

```bat
rem main repository (psu_init.tcl is taken from next to the bit)
xsct fpga/zcu102_psddr/board/boot_ps_program.tcl fpga/zcu102_psddr/linux_pso/zcu102_linux_pso.bit

rem exported project, from the project root (default bit: build_fpga_zcu102/zcu102_ps.bit)
xsct fpga/zcu102/scripts/program_ps.tcl
```

Both run the same sequence: system reset → FSBL on A53 #0 (brings up the PS DDR) → `fpga -file <bit>` → `psu_init` →
PS/PL isolation removal. Expect `STEP: FSBL done, ...` and `STEP: programmed ...`.

**Checkpoint (on-board LEDs, all active-high; meanings from the RTL of `zcu102_top_psonly.v`)**:

| LED | Meaning | Expected |
|---|---|---|
| LED0 | SoC MMCM locked | **Must be lit** (do not proceed if unlit) |
| LED1 | Heartbeat | Slow blink |
| LED2 | HP-side clock domain out of reset | Steady on |
| LED3 | UART transmit activity | Blinks when there is output |
| LED4 | SoC out of reset | Steady on |
| LED5 | PS `pl_resetn0` | Steady on once the PS is up |
| LED6/7 | DIP SW0 / SW7 echo | Follows the switches — a free sanity check that inputs work |

At this point the CPU is already running the **loader** baked into the bit (an 8KB boot ROM
@`0x8F000000`, in the PL), waiting on the serial port. The loader runs from ROM and does not touch DRAM until it gets a
command. Unlike Genesys2, **there is no SW0 boot-source switch** — this board always comes up in UART-loader mode.

## Step 2: Load Linux and boot

Cut the image into its PT_LOAD segments (the exported project's `run_stage2.sh` has already done this into
`build_fpga_zcu102/linux_*.bin` and copied `send_image.py` next to them):

```bat
rem main repository
python fpga/genesys2/scripts/elf2regions.py image/biriscv-linux-5.4-hvc0.elf linux_img/linux
cd linux_img
python ../fpga/genesys2/scripts/send_image.py --port COM4 --baud 1000000 --test 0x80000000:0x100000 --load linux_0_0x80000000.bin@0x80000000 --load linux_1_0x80400000.bin@0x80400000 --load linux_2_0x83000000.bin@0x83000000 --go 0x80000000
```

(create `linux_img/` first; `elf2regions.py` prints the exact `--load` arguments.) Replace COM4 with the actual PL COM
port. **Baud 1000000** matches the 100MHz SoC build (`SOC_100MHZ` + `UART_BIT_DIV=99` → 100M/100 = 1M exactly).

The addresses are SoC addresses: `axi_router_psonly` maps SoC `0x8000_0000..` to PS DDR `0x4000_0000..`, so the kernel
lands at PS `0x40000000`. The device tree inside the image declares 64 MB of memory at `0x80000000`; nothing changes on the
Linux side.

When the script prints the `LDR1` banner (if it waits, **press the CPU_RESET button once** — it resets the PL SoC only;
the PS and the PS DDR keep running). Then:

1. `DDR self-test ... PASS` (1MB address-pattern read/write at SoC `0x80000000`, i.e. PS DDR through HP0);
2. Three-segment image transfer (SBI 4.8KB + kernel 6.5MB + device tree 1.3KB, about 35 s at 1M baud);
3. Jump to `0x80000000` → the window becomes the **Linux console**.

The three segments = `image/biriscv-linux-5.4-hvc0.elf` sliced by PT_LOAD (`elf2regions.py`);
the first boot needs no disk image (initramfs is built in).

## Step 3: Use it

- Kernel log scrolls → **`~ #` = you have the shell**. The boot time on this platform (100MHz core) has not been measured
  on the board; on the removed PL DDR4 top (25MHz core, history) it took one to a few minutes;
- `cat /proc/cpuinfo`, `free`, `ls /` — an ordinary terminal;
- Exit with **Ctrl-]** (the board keeps running); reconnect with
  `python -m serial.tools.miniterm COM4 1000000`.

## Swapping programs / starting over

| Scenario | Action |
|---|---|
| Re-run Linux | Press CPU_RESET → re-run Step 2 (expected to work without Step 1, since CPU_RESET leaves the PS DDR up; if not, redo Step 1) |
| Power was cut | Start from Step 1 (the bit and the PS DDR contents are volatile) |
| Swap in a bare-metal small program | `--load prog.bin@0x80000000 --go 0x80000000` |
| Just want to run stage ① hello | Program the stage ① bit (`C:\qsoc_fpga\zcu102_stage1\zcu102_top.bit`; it does not use the PS, so the Hardware Manager or `xsct` `fpga -file` is enough), serial **115200**, no loading needed |

## Running the operator demos

The accelerator, its address map and the user programs are the same as on Genesys2. See
[../genesys2/board-bringup-to-linux.md](../genesys2/board-bringup-to-linux.md) for the MNIST
(`acc_mnist_int8`, expected 16/20) and `acc_demo all` walkthroughs; only the COM port, the bit and the programming step
(Step 1 above) differ. `acc_demo` is written for Tout 8 / Tin 16, which is what `build_linux_pso.tcl` builds.
Under Linux, bring the virtual disk along:

```bat
python send_image.py --port COM4 --baud 1000000 --load linux_0_0x80000000.bin@0x80000000 --load linux_1_0x80400000.bin@0x80400000 --load linux_2_0x83000000.bin@0x83000000 --load disk.cpio.bin@0x82000000 --go 0x80000000
```

⚠️ The `acc_*_driver_hs.c` (handshake) programs used in simulation **cannot run on a board** —
they rely on the simulation tb backdoor and will hang forever at "waiting for tb".

## Troubleshooting quick reference

| Symptom | Points to |
|---|---|
| xsct stops with `ERROR: missing ...` before touching the board | The bit, its `psu_init.tcl` (exported next to the bit by every pure-PS build) or the FSBL is missing; the message names the file and how to get it |
| LED0 not lit | The SoC MMCM never locked: the Si570 300MHz clock is not arriving, or CPU_RESET is held (it is active-HIGH on this board — a stuck-pressed button holds everything in reset) |
| LED5 not lit | The PS has not released `pl_resetn0`: the FSBL / `psu_init` part of Step 1 did not run or failed. Re-run Step 1 (inference from the RTL) |
| `LDR1` never arrives | Wrong COM port (**four** CP2108 ports; the PL one is Interface 2, not the PS console) / wrong baud (1000000) / J83 not plugged in. Press CPU_RESET while the script waits |
| A host script dies at once with `UnicodeEncodeError` | The Windows console code page cannot hold Chinese. `send_image.py` / `elf2regions.py` / `hex32wide.py` / `make_hex.py` reconfigure stdout to UTF-8 themselves (fixed 2026-10-02); **50+ other scripts still have the problem**, work around with `PYTHONIOENCODING=utf-8 python ...` |
| `DDR self-test` FAIL or hangs | The PS DDR path: Step 1 was skipped or done with the Hardware Manager only (PS DDR not initialised, PS/PL isolation still on). Redo Step 1; note whether it fails at the write or the read-back |
| `E` mid-transfer | Serial bit error, re-run; if frequent, rebuild with a larger `UART_BIT_DIV` (slower baud) |
| Scrolling stops midway | Note the last few kernel log lines |
| Everything looks dead but LEDs are fine | Remember the reset polarity flip vs. Genesys2 — if you hand-modified the top, `cpu_reset` is **active-high** here |

## Advanced: GDB/telnet debugging of the on-board CPU

**Not the on-board USB.** ZCU102's USB-JTAG only reaches the PS/config TAP, so the RISC-V debug
port is brought out to **PMOD0 (J55)** for an external FTDI adapter:

| PMOD0 pin | FPGA pin | Signal |
|---|---|---|
| 1 | A20 | TMS |
| 2 | B20 | TDI |
| 3 | A22 | TDO |
| 4 | A21 | TCK |
| 5 | — | GND |
| 6 | — | VCC3V3 |

```bat
openocd -f openocd_pmod.cfg
telnet localhost 4444          rem reg pc / reg / mdw 0x80000000 4 / resume
riscv-none-elf-gdb -ex "target extended-remote localhost:3333"
```

Expect `tap/device found: 0xdeb10001` (the SoC DTM's ID) and `XLEN=32`. Edit the `ftdi vid_pid` /
`layout` lines in the cfg (`fpga/zcu102/scripts/openocd_pmod.cfg`) to match your adapter.

> An alternative exists in the RTL — `+define+FPGA_BSCAN_JTAG` routes the DTM through `BSCANE2`
> so the on-board USB-JTAG could reach it with no extra cable. The IR codes already line up with
> Xilinx USER1/3/4. But on a Zynq MPSoC the PL TAP sits behind the PS in the JTAG chain and the
> OpenOCD-side chain description for that is **untested here** — treat it as a research path.

## Rebuilding the artifacts

```bash
# stage ① bit (new-board light-up probe, BRAM, hello), WSL side, main repo
cd fpga/zcu102/scripts && ./run_stage1_bringup.sh          # → C:\qsoc_fpga\zcu102_stage1\zcu102_top.bit

# stage ② inside an exported project
cd fpga/zcu102/scripts
./run_stage2.sh --stage-only                                # loader + staging + Linux segments → build_fpga_zcu102/
( cd ../../../build_fpga_zcu102 && vivado -mode batch -source gen_ips.tcl )   # once: axi_cdc / axi_cdc256 / axi_dwconv
./run_stage2.sh                                             # → build_fpga_zcu102/zcu102_ps.bit + psu_init.tcl
```

```powershell
# the main repository's Linux bit
cd fpga/zcu102_psddr
vivado -mode batch -source gen_ips_psddr.tcl                # once
powershell -File run_cnn_ps.ps1 -Cfg linux                  # → linux_pso/zcu102_linux_pso.bit (+ psu_init.tcl)
```

Design details and the full Genesys2→ZCU102 diff are in [README.md](README.md).
