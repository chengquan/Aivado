# Genesys2 Board Bring-up — From Zero to a Linux Shell (just copy it verbatim)

> Applies to: Stage ② bitstream (`genesys2_linux.bit`, DDR3 + UART loader).
> Artifact directory: `C:\qsoc_fpga\stage2\` (rebuild procedure at the end of this document).

## Step 0: Cabling (one-time)

1. **12V power** into the round barrel jack on the board, flip the power switch to ON (⚠️ Genesys2 does NOT run off USB power; plugging in only USB will not light it up);
2. Two micro-USB cables to the PC: **J17** (silkscreen USB JTAG, used for programming the bit) + **J15** (silkscreen UART, used for the console);
3. Windows Device Manager → Ports, note the **COM number** of the FT232R (e.g. COM5);
4. Install pyserial once: `pip install pyserial`.

## Step 1: Program the bitstream (required on every power-up; lost on power-off)

1. Vivado → **Open Hardware Manager** → Open target → Auto Connect → `xc7k325t_0` appears;
2. Right-click → **Program Device** → select `C:\qsoc_fpga\stage2\genesys2_linux.bit` → Program.

**Checkpoint (on-board LEDs)**:

| LED | Meaning | Expected |
|---|---|---|
| LED0 | DDR3 calibration complete | **Must be lit** (do not proceed if unlit) |
| LED1 | CPU heartbeat | Slow blink ~1.5Hz |
| LED2 | Clock locked | Steady on |
| LED3 | UART transmit activity | Blinks when there is output |

At this point the CPU is already running the **loader** burned into the bit (an 8KB boot ROM @0x8F000000), waiting on the serial port for the image.

## Step 2: Load Linux and boot (about 1 minute)

Windows command line:

```bat
cd C:\qsoc_fpga\stage2
python send_image.py --port COM4 --baud 1000000 --test 0x80000000:0x100000 --load linux_0_0x80000000.bin@0x80000000 --load linux_1_0x80400000.bin@0x80400000 --load linux_2_0x83000000.bin@0x83000000 --go 0x80000000
```

(Replace COM5 with the actual COM number; ⚠️ **the baud rate follows the bit version**: the all-operators build (SoC 25MHz) = **1000000**;
the early pool single-operator build (50MHz) = 2000000. The current stage2 artifact = all-operators v8 (all four board-level bugs fixed, MNIST measured 16/20 on the board), so use 1000000.)
When the script prints the `LDR1` banner at the start, **press the red reset button on the board once** so the loader checks in. Then automatically:

1. `DDR self-test ... PASS` (1MB address-pattern real read/write);
2. Three-segment image transfer (SBI 4.8KB + kernel 6.5MB + device tree 1.3KB, about 35 seconds);
3. Jump to 0x80000000 → the window turns into the **Linux console**, the kernel scrolls by.

The three-segment image = `image/biriscv-linux-5.4-hvc0.elf` sliced by PT_LOAD segment (elf2regions.py);
the first boot needs no disk image (initramfs is built in).

## Step 3: Use it

- Scrolling for one to a few minutes (the all-operators build core runs at 25MHz, be patient) → **`~ #` appears = you have the shell**;
- Type commands directly: `cat /proc/cpuinfo`, `free`, `ls /` — an ordinary terminal, whatever you type goes in;
- Exit the terminal with **Ctrl-]** (the board keeps running); reconnect (no need to reload):
  `python -m serial.tools.miniterm COM5 1000000` (all-operators build; pool build 2000000).

## Swapping programs / starting over

| Scenario | Action |
|---|---|
| Re-run Linux | Press reset → re-run Step 2 (no need to re-program the bit) |
| Power was cut | Start from Step 1 (both the bit and memory are volatile) |
| Swap in a bare-metal small program | `--load prog.bin@0x80000000 --go 0x80000000` (any bin works) |
| Just want to run Stage ① hello | Program `C:\qsoc_fpga\stage1\genesys2_top.bit`, serial **115200**, no loading needed |

## Running the operator demo: all-hardware MNIST (convint8 + POOL)

In the all-operators bit, pool is right there in window 4, no bit swap needed. Program and data are decoupled:
`mnist_int8.bin` (5.6KB program, no data) + `mnist_data.bin` (123KB data blueprint =
weights + 20 test images + labels, produced directly by the training script models/train_int8_cnn.py):

```bat
cd C:\qsoc_fpga\stage2
python send_image.py --port COM4 --baud 1000000 --load mnist_data.bin@0x81000000 --load mnist_int8.bin@0x80000000 --go 0x80000000
```

Press reset when `LDR1` appears. The banner first prints `[blob] MI81 @0x81000000, n_test=20` (data in place),
then prints prediction vs label image by image, **expected 16/20**, and the 4 wrong ones match the simulation's wrong ones (a bit-exact signal).
A missing blueprint or a dimension mismatch produces an explicit error with guidance. **To swap dataset/weights: retrain → only reload mnist_data.bin, the program is untouched.**

**★Zero-copy version (MI82, weights/images pre-arranged offline into the hardware stream order, the accelerator DMA reads them directly, the CPU no longer re-arranges at runtime)**:
use `mnist_int8_zc.bin` + `mnist_data_hw.bin` (the training script produces them directly alongside mnist_data.bin):
```bat
python send_image.py --port COM4 --baud 1000000 --load mnist_data_hw.bin@0x81000000 --load mnist_int8_zc.bin@0x80000000 --go 0x80000000
```
The banner prints `[blob] MI82 zero-copy`, also 16/20 (measured on bare metal + Linux, bit-identical to MI81). The program recognizes the magic
and auto-routes (MI81 runtime packing / MI82 zero-copy); one program handles both blueprint types. ★Zero-copy requires the whole layer of weights to be un-batched
(the small MNIST layers satisfy this); exceeding the cache produces an explicit error.

★**Zero-rearrange optimization (v10 POOL_T8, measured on real silicon)**: eliminates the per-element inter-layer CPU rearrangement —
①image zero-copy: the conv1 input is read directly from the blueprint by the accelerator (no CPU move); ②conv↔pool layout unified (POOL_TOUT=8=conv Tout):
pool reads conv output directly, conv2 reads pool output directly, zero rearrange. Real-silicon speedup: conv1 30642→17758,
**conv2 16051→5679 (-65%!)**, result still 16/20 bit-exact. Cost: pool Tout8 is slightly slower per cycle at half-channel (+70%),
but conv saves 40-65%, a net win. ★Needs the POOL_T8 bit (v10); the old v9=POOL_T16 paired with the zero-rearrange program will compute wrong.
Performance profiling: compile the `-DMNIST_PROF` version, each layer prints `[prof] layer-name cyc=` (CPU mcycle read, image 0),
load mnist_int8_prof.bin to see each layer's real-silicon cycle.

- ⚠️ The `acc_*_driver_hs.c` (handshake version) used in simulation **cannot run on the board** — its data loading/comparison relies on
  the simulation tb backdoor; a real board has no tb, so it will hang forever at "waiting for tb". On the board you can only use self-checking programs.
- Recompiling the program: `cd sdk/baremetal && riscv64-unknown-elf-gcc ... examples/acc_mnist_int8.c`
  (see the file header comment; the tiers must match the bit: convint8 Tout=8, POOL Tout=16, both the default tier).

### Running MNIST under Linux (as a process, via the /dev/aivado_operator driver)

When loading Linux, **bring one extra virtual disk** (`disk.cpio.bin`, containing the Linux builds of acc_mnist_int8/acc_demo/hello,
auto-extracted to /opt by /init at boot):

```bat
cd C:\qsoc_fpga\stage2
python send_image.py --port COM4 --baud 1000000 --load linux_0_0x80000000.bin@0x80000000 --load linux_1_0x80400000.bin@0x80400000 --load linux_2_0x83000000.bin@0x83000000 --load disk.cpio.bin@0x82000000 --go 0x80000000
```

After Linux boots to `~ #`:

```sh
~ # acc_mnist_int8        # all-hardware MNIST; MI82 true zero-copy (read directly into the DMA pool, no second memcpy); 16/20
~ # acc_demo all          # bonus: full user-space test of all 9 FP16 operators
```

Principle: the kernel driver `/dev/aivado_operator` mmaps the CSR window (2MB, 8 windows) and the 4MB DMA pool
(0x84000000, outside kernel RAM) **non-cached** to user space; the accelerator DMA uses physical addresses,
the CPU goes through the mapped pointer, same block of memory, naturally coherent. Source `sdk/linux/examples/acc_mnist_int8.c`
(a mechanical port of the bare-metal version), recompile: `cd sdk/linux && ./mkdisk.sh acc_demo.c acc_mnist_int8.c hello.c`,
the artifact `build/disk.cpio` is copied to stage2 and renamed `disk.cpio.bin`.

## Troubleshooting quick reference

| Symptom | Points to |
|---|---|
| LED0 not lit | DDR3 calibration failed (power/bit version), re-program once; if still unlit, send for repair |
| `LDR1` never arrives | Wrong COM number / wrong baud rate (all-operators build=1000000) / reset button not pressed / J15 not plugged in / **SW0 not flipped down** (flipped up = flash boot mode, the loader does not run) |
| `DDR self-test` FAIL | DDR path problem, note the symptom |
| `E` mid-transfer | Serial bit error, re-run; if frequent, try lowering the baud rate (requires recompiling the bit to change UART_BIT_DIV) |
| Scrolling stops midway | Note the last few lines of kernel log |

## Advanced I: GDB/telnet debugging of the on-board CPU (on-board USB J17, driverless direct connect, verified working)

The on-board USB (J17) FT2232 connects directly to the four fabric JTAG pins (AD27/W27/W28/W29, already constrained in the XDC), with no routing switch.
**Use the Nuclei/riscv-mcu openocd (which ships ftd2xx.dll) for a driverless direct connect** — no Zadig, no WSL:
it automatically falls back libusb→D2xx, going through the FTDI stock driver. (The xPack build has only the libusb backend, which is why Windows needs Zadig.)

On Windows: double-click `C:\qsoc_fpga\stage2\debug.bat` (= openocd.exe -f openocd_usb.cfg).
Measured key output lines: `tap/device found: 0xdeb10001` (SoC DTM ID) + `XLEN=32 misa=0x40001101`
+ `Listening on port 3333/4444`. ⚠️Prerequisite: the board has a v9-or-later bit (the JTAG pins only switch to fabric in that build).

Open another terminal to connect:
```bat
telnet localhost 4444          rem command console: reg pc / reg / mdw 0x80000000 4 / mdw 0x90040004 1 (peek at convint8 done) / resume
riscv-none-elf-gdb -ex "target extended-remote localhost:3333"   rem source level
```
openocd tool: `C:\qsoc_fpga\tools\nuclei_openocd\` (riscv-mcu release, ships ftd2xx.dll;
if it complains about a missing libgcc_s_dw2-1.dll, copy it into bin/ from Vivado's i686-w64-mingw32/lib-dll).

## Advanced II: QSPI flash self-boot (v10 verified working, the SW0 selection can be switched back and forth)

Burn Linux into the on-board flash once, and thereafter **flip SW0 down + reset for offline self-boot** (no need to load Linux over serial).

★**SW0 polarity (v10 measured)**: **flipped up = UART loader (LDR1)**; **flipped down = flash self-boot (FBOOT)**.
  The switch takes effect on reset and can be toggled back and forth an unlimited number of times (v10 fixed the "switch over and can't come back" lockup bug, see the issue log at the end).

Three steps:

1. **Assemble the image** (WSL, already baked into the rebuild script; for manual use see the `scripts/pack_flash.py` header comment):
   the flashboot logic that used to be compiled separately is now merged into the loader; you only need to compile flash_writer.bin (link_bram.ld);
   `pack_flash.py flashboot.bin flash_image.bin linux_0..@0x80000000
   linux_1..@0x80400000 linux_2..@0x83000000 disk.cpio.bin@0x82000000 --entry 0x80000000`
   (★include the disk.cpio.bin segment so the self-booting Linux has the /opt MNIST/acc_demo);
2. **Burn it** (SW0 **flipped up** = UART mode, so the writer can be loaded):
   `send_image.py --port COMx --baud 1000000 --load flash_image.hdr.bin@0x81000000
   --load flash_writer.bin@0x80000000 --go 0x80000000` → serial FWRITER → erase/program/
   verify → **FLASH OK** (about 2-3 minutes, including the 8.5MB disk);
3. **Self-boot**: SW0 **flipped down** + press reset → serial FBOOT → seg segment load → Linux comes up by itself → `~ #`.

After a power cycle: you still need to first program the v10 bit (the bit is lost on power-off), then open the serial port + reset (SW0 down) to see Linux self-boot;
true plug-in-and-run (the bit also goes into the configuration flash) is a subsequent .mcs burn, not done.

Principle: the hardware never moves the flash (boot_mode_i=1'b1), avoiding the flash stub overwriting the loader BRAM; SW0 is wired into
GPIO bit0, and the loader reads it at boot to branch on its own (1=wait for UART / 0=software uses qflash_read to read the segment table into DDR and jump).

## Rebuilding the artifacts (WSL side)

```bash
cd fpga/genesys2/scripts
./run_stage1_bringup.sh  # Stage ① bit (new-board light-up probe, BRAM version, hello) → C:\qsoc_fpga\stage1\
./run_stage2.sh        # Stage ② bit (DDR3+loader) + Linux three-segment bin → C:\qsoc_fpga\stage2\
```

For the principles and design details see [README.md](README.md) (three storage layers: bit=FPGA configuration SRAM, loader=BRAM initial values shipped with the bit,
Linux=serial-downloaded to DDR3, all volatile; persistent QSPI flash boot is Stage ③).

## Issue log: QSPI self-boot "switch over and can't come back" (fixed in v10)

**Symptom** (v9 and earlier): right after programming the bit, SW0 in one position is UART (LDR1) ✓; switch to the other position becomes flash (FBOOT) ✓;
but **switching back does not take effect, still FBOOT, only re-programming the bit returns to UART**.

**Root cause**: the hardware flash boot (qspi_boot) moves the flash stub into `0x8F000000`, and **that is exactly the boot BRAM where the UART loader
lives** — the same block of memory! Switching to flash lets the stub overwrite the loader; switching back to UART, the CPU still fetches instructions from
`0x8F000000`, but that is now stub residue → still FBOOT. Only re-programming the bit restores the BRAM initial values (loader).

**Fix** (v10): ① hardware permanently `boot_mode_i=1'b1` (never move the flash) → the loader BRAM is never overwritten;
② SW0 wired into GPIO bit0; ③ the flashboot logic is merged into the loader, which reads GPIO at boot to branch (1=UART / 0=software reads flash).
→ the loader is the only boot program, permanently resident in BRAM, and SW0+reset can toggle back and forth an unlimited number of times. ★This kind of "the move destination collides with memory used for another purpose"
is a layout hazard; before copying this to a new board, first check whether BOOT_DST overlaps other fixed-purpose BRAM/ROM.
