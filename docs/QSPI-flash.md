# Aivado QSPI Flash Subsystem

> **Scope — this subsystem is verified in RTL simulation only; it has never run on a board.**
> Every result below comes from a simulator driving `src/soc/flash_model/w25q_lite_model.v`, a
> behavioural W25Q128.
>
> ★ **2026-09-24 — re-verified on Verilator, and the provenance line above was corrected.** It used
> to say "iverilog", which had been stale since the repo standardised on Verilator on 2026-09-17.
> All three paths now run under **Verilator 5.038** with a single command:
> ```bash
> bash tb/tb_soc/run_qspi_all.sh      # 3/3 PASS  (~4 min; on Windows run it inside WSL)
> ```
> | path | criterion | result |
> |---|---|---|
> | `+QSPITEST` (`qspi_lite` controller via SBA) | JEDEC ID `ef 40 18` = W25Q128, and a written word reads back `de ad be ef` | PASS, 1 s |
> | `+QSPIBOOT` (`qspi_boot` copies flash→RAM, then releases the CPU) | **DRAM left empty** (`+IMAGE=__none__.hex`), program still prints its line | PASS, 109 s |
> | `+XIPBOOT` (`qspi_xip`, CPU fetches in place over `0xEB` Quad I/O) | `reset_vector=0xA0000000`, **DRAM left empty**, program still runs | PASS, 114 s |
>
> The empty-DRAM part is what makes those two criteria worth anything: the log shows
> `loaded __none__.hex into DRAM`, i.e. nothing was preloaded, so the code can only have come from
> flash. **None of this changes the hardware status below** — flash boot is still disabled on both
> boards and has still never run on silicon. In hardware, flash boot is disabled on both boards (`boot_mode_i` is tied
> to `1'b1`), and on ZCU102 the PL cannot reach a flash at all — the QSPI hangs off the PS MIO,
> `qspi_io_i` is tied to `4'hF`, and no XDC constrains a qspi pin. Treat the numbers here as
> simulation results.

This platform carries an off-chip **QSPI NOR flash** (behavioral model = Winbond **W25Q128JV**, JEDEC `EF 40 18`,
16 MB / 3-byte addressing), and implements three things around it:

1. **Command-style QSPI controller** (`qspi_lite`) — software/JTAG reads and writes flash via registers.
2. **OpenOCD standard flash commands** (`jtagspi` bypass) — program directly with `flash probe / write_image / verify_bank / read_bank`.
3. **Boot-from-flash**, with two modes selected by a single I/O pin `boot_mode_i`:
   - **copy-to-RAM**: a hardware bootloader copies the program from flash into DRAM, then releases the CPU;
   - **Quad XIP**: the CPU fetches and executes instructions in place directly from the flash-mapped window via **0xEB Quad I/O (four-line)**.

> The flash pins are a **4-line IO bus** (`IO[3:0]` + CS + SCK). Single-line commands use IO0=MOSI / IO1=MISO;
> XIP uses all 4 lines. Model port: `W25Q128JV(.CSn, .CLK, .IO[3:0])`.

---

## 1. Command-style controller `qspi_lite` (AXI-Lite @ `0x9500_0000`)

| Offset | Register | Description |
|---|---|---|
| `0x00` | CMD    | flash command byte (`0x9F` read ID / `0x03` read / `0x02` page program …) |
| `0x04` | ADDR   | flash address |
| `0x08` | LEN    | number of data bytes |
| `0x0C` | CTRL   | `[0]go [1]has_addr [2]has_data [3]is_write [8]addr_4byte` |
| `0x10` | STATUS | `[0]busy [1]done` |
| `0x14` | WDATA  | push one byte into the TX FIFO |
| `0x18` | RDATA  | pop one byte out of the RX FIFO |
| `0x1C` | FIFOCNT| `[7:0]rx [15:8]tx` |

**Self-test** (drives registers directly via SBA, bypassing slow JTAG):
```bash
cd tb/tb_soc && ./build.sh
./build_vl/tb_soc +QSPITEST
# [QSPI] JEDEC ID = ef 40 18   (expected EF 40 18 = W25Q128)
# [QSPI] read back = de ad be ef     (page program + read back PASS)
```

### 1.1 Driving the controller manually with OpenOCD's mdw/mww (sba_read/sba_write)

Besides the standard `flash` commands in Section 2, you can also use OpenOCD's **generic memory read/write**
(`mdw`/`mww`, wrapped on this platform as `sba_read`/`sba_write`, going through SBA→AXI **without halting the core**)
to poke the qspi_lite controller registers directly and drive the flash by hand — good for debugging the controller,
inspecting a single SPI command, or validating the register protocol.

> ⚠️ **Note**: this path reads/writes the **controller registers** (@0x95000000), **not the flash itself**
> (the flash hangs off the SPI lines and is not in the CPU address space). You write CMD/ADDR/CTRL, poll STATUS, and read
> RDATA; the controller performs the SPI transfer for you. Each `sba_read 0x95000018` **pops** one RX byte.

After bringing up the simulation + OpenOCD, in telnet :4444 (or `openocd ... -f script.tcl`):

```tcl
# -- Read the JEDEC ID (command 0x9F, no address, read 3 bytes). Simulation reads EF 40 18 --
sba_write 0x95000000 0x9F      ;# CMD  = 0x9F
sba_write 0x95000008 3         ;# LEN  = 3
sba_write 0x9500000c 0x5       ;# CTRL = has_data(bit2)|go(bit0) = 0x5, start
sba_read  0x95000010           ;# STATUS, wait for 0x..2 (done=bit1)
sba_read  0x95000018           ;# byte0 = 0xef
sba_read  0x95000018           ;# byte1 = 0x40
sba_read  0x95000018           ;# byte2 = 0x18

# -- Read flash data (command 0x03, with address, read N bytes) --
sba_write 0x95000000 0x03      ;# CMD  = 0x03 READ
sba_write 0x95000004 0x000000  ;# ADDR = flash offset
sba_write 0x95000008 4         ;# LEN  = 4
sba_write 0x9500000c 0x7       ;# CTRL = has_addr|has_data|go = 0x7
sba_read  0x95000010           ;# wait for done
sba_read  0x95000018           ;# read back bytes ×4 (each read pops one)

# -- Write flash (write enable 0x06 + page program 0x02, write DE AD BE EF to offset 0) --
sba_write 0x95000000 0x06      ;# WREN
sba_write 0x95000008 0
sba_write 0x9500000c 0x1       ;# go only (no address, no data)
sba_write 0x95000000 0x02      ;# CMD = 0x02 Page Program
sba_write 0x95000004 0x000000  ;# ADDR
sba_write 0x95000008 4         ;# LEN = 4
sba_write 0x95000014 0xDE      ;# WDATA push ×4
sba_write 0x95000014 0xAD
sba_write 0x95000014 0xBE
sba_write 0x95000014 0xEF
sba_write 0x9500000c 0xF       ;# CTRL = has_addr|has_data|is_write|go = 0xF
sba_read  0x95000010           ;# wait for done
```

> The native `mdw 0x95000010` / `mww 0x95000000 0x9F` go through the same SBA path (the "read/write" buttons at the
> bottom of the GUI are exactly `sba_read`/`sba_write`). **Prerequisite**: the main cfg must have `targets riscv.cpu`
> after the flash bank to set the default target back to the CPU, otherwise `mdw`/`sba_read` will hit the flash proxy
> target and crash OpenOCD.

**How to choose between the two paths**:

| What you want to do | Which path |
|---|---|
| Program an image into flash (erase+write+verify) | Section 2 **`flash write_image`** (one shot) |
| Read JEDEC ID / debug the controller / inspect a single SPI command / validate the register protocol | **`sba_read`/`sba_write`** (this section, manual) |

### 1.2 High-level one-shot procedures qflash_* (just give address/data to read/write)

Don't want to type out that long register sequence by hand? The main cfg (`aivado.cfg`) predefines three high-level
TCL procedures that internally use `sba_*` to write CMD/ADDR/LEN/CTRL, poll done, and read back automatically —
**you only provide the address/data**:

```tcl
qflash_id                    ;# read the JEDEC ID  -> [qflash] JEDEC ID = EF 40 18
qflash_read 0x0 4            ;# command 0x03, read 4 bytes -> [qflash] read @0x000000: DE AD BE EF
qflash_write 0x0 DE AD BE EF ;# automatic WREN + page program, write 4 bytes (bytes separated by spaces)
```

**GUI one-shot**: row 4 of the flash panel, "flash direct read/write": `Read JEDEC ID` · `Read flash by addr+length` ·
`Write flash @addr+data`. The buttons just fire the three procedures above; you only fill in address/data and never touch
register details. (All verified in simulation: read ID = EF 40 18 / write DE AD BE EF / read-back matches.)

---

## 2. OpenOCD standard flash commands (jtagspi bypass)

`jtag_dtm` embeds an OpenOCD **jtagspi proxy** (IR=`0x12`, same format as xilinx_bscan_spi/NEORV32:
`DR = [marker=1][32b length][SPI data]`), which pipes OpenOCD's flash driver straight through to the off-chip flash.
RISC-V debug (DMI, IR=`0x11`) and the jtagspi flash share the same TAP.

```bash
# 1) Start the simulation (with JTAG)
JTAG=9999 ./tb/tb_soc/run.sh

# 2) probe (in another terminal)
openocd -f tools/openocd/aivado-flash.cfg -c "shutdown"
#   Found flash device 'win w25q128fv/jv' (ID 0x1840ef)

# 3) Program + verify + read back (end-to-end PASS in simulation)
openocd -f tools/openocd/aivado-flash-wr.cfg
#   wrote 65536 bytes ... / verify ... contents match / read_bank ... identical
```

Configuration files:
- [`tools/openocd/aivado.cfg`](../tools/openocd/aivado.cfg) — **main config** (both debug + flash bank; the GUI uses this one).
- [`tools/openocd/aivado-flash.cfg`](../tools/openocd/aivado-flash.cfg) — probe / info (the script runs to completion and exits).
- [`tools/openocd/aivado-flash-wr.cfg`](../tools/openocd/aivado-flash-wr.cfg) — probe + write_image + verify_bank + read_bank end to end.

> flash bank line: `flash bank qspi0 jtagspi 0 0 0 0 $_CHIPNAME.proxy 0x12`,
> the proxy target and the RISC-V target hang off the same `-chain-position`.

### 2.1 Interactive operation (telnet :4444)

After bringing up the simulation + OpenOCD, telnet into the command line and type standard flash commands one by one:

```bash
JTAG=9999 ./tb/tb_soc/run.sh             # terminal A
openocd -f tools/openocd/aivado.cfg  # terminal B (main cfg, includes the flash bank)
telnet localhost 4444                     # terminal C
```
```
> flash probe qspi0                       # read the JEDEC ID, identify the device
    Found flash device 'win w25q128fv/jv' (ID 0x1840ef)
> flash info qspi0                         # show the sector layout/capacity
> flash write_bank qspi0 /path/app.bin 0x0     # program to flash offset 0 (explicit bank name, see the note below)
> flash verify_bank qspi0 /path/app.bin 0x0    # verify that the flash matches the file
> flash read_bank qspi0 /tmp/back.bin 0x0 256  # read 256 bytes from flash to a file
```
> ★ For programming use `flash write_bank qspi0` (explicit bank name), **not `flash write_image`** — the main cfg sets the
> default target to `riscv.cpu` (for mdw/mww), and `write_image` looks up the bank by the file/CPU address; if it can't find
> one it reports `no flash bank found for address ...` (the XIP `.elf` segment address 0xA0000000 collides in particular).
> `write_bank` programs by bank name + in-bank offset, ignores the file's link address, and works with `.bin`/`.hex`/`.elf`.
> The "offset" is the offset **inside the flash chip** (`0x0` = start of the chip), not a CPU-mapped address.

Quick reference of common commands:

| Command | Effect |
|---|---|
| `flash probe qspi0` | Read JEDEC ID, identify the flash (must probe first) |
| `flash info qspi0` | Capacity / sector layout |
| `flash write_bank qspi0 <file> <offset>` | Program (explicit bank, ignores file link address; offset = in-chip offset, e.g. 0x0) |
| `flash verify_bank qspi0 <file> <offset>` | Verify match (jtagspi does not support `verify_image`; use this) |
| `flash read_bank qspi0 <output file> <offset> <byte count>` | Read flash contents back |
| `flash erase_sector qspi0 <first sector> <last sector>` | Manually erase sectors |

### 2.2 GUI one-shot operation

Don't want to use the command line? In the GUI (`python3 gui/biriscv_soc_console.py`), tick "JTAG Debug" to launch →
click "Connect OpenOCD" → at the bottom, expand the **"▶ QSPI flash advanced"** collapsible region (collapsed by default;
normally only the connect + core-debug rows are shown) → **row 3, the "QSPI flash" panel**:

- **Probe flash** — equivalent to `flash probe + info`, directly shows the identified device.
- **File [...] @offset + Program** — pick a `.bin/.hex/.elf`, equivalent to `flash probe` + `flash write_bank qspi0`
  (programs by bank name + in-bank offset, ignoring the file's link address; more robust than `write_image` — the latter
  looks up the bank by ELF segment address, and the XIP `.elf` segment address 0xA0000000 finds no bank). **The "@offset"
  is the offset inside the flash chip (fill in `0x0`), not the mapped address 0xA0000000**; if you get it wrong, the GUI
  intercepts and warns.
- **Verify** — equivalent to `flash verify_bank`.

Row 4, "flash direct read/write": `Read JEDEC ID` / `Read flash by addr+length` / `Write flash @addr+data` — you only fill
in address/data; the GUI drives qspi_lite over SBA, with `qflash_id`/`qflash_read`/`qflash_write` underneath.

**Row 5, "XIP update → run"** (corresponds to §3.7: after **updating** flash you must flush the I-cache before resuming):

- **Update flash + flush cache + run (XIP)** — one shot: `halt` → program the new file picked in row 3 → a DRAM stub runs
  `fence.i` to flush the I-cache → `resume 0xA0000000`, fetching the **new** instructions from flash. Equivalent to the
  `flash-update-icache-test.sh` flow.
- **Erase sector @** — erase a single sector via a qspi_lite software command (`qflash_erase` = WREN+SE 0x20); a real NOR
  must be erased before writing.
- **Flush I-cache + run XIP** — after manually modifying flash, just flush the I-cache and resume to the XIP entry point.

**Row 6, "JTAG copy boot"** (after updating flash, run the program **copied into DRAM** instead of XIP in place):

- **Program flash + ndmreset → copy to DRAM and run** — with row 3's "file@offset", pick a `.bin` linked at `0x80000000` →
  `flash write_bank qspi0` to program → `ndm_reset` (the standard `dmcontrol.ndmreset` system soft reset) → the hardware
  bootloader copies 4KB from the just-programmed flash into DRAM `0x80000000` → the CPU runs. Equivalent to the
  command-line `jtag-flash-boot.sh`.
  > **Prerequisite**: the simulation must be launched in the top "JTAG copy boot" mode (`boot_mode=0`) so that after reset
  > the bootloader copies from flash.
  > **ndmreset is not a doorbell**: it is a real-silicon standard DM capability (replacing the old simulation doorbell, see §3.5).
  > **XIP vs copy-to-DRAM**: XIP (row 5) runs the program in place in flash; this row has the bootloader move the program into
  > DRAM and then run it.

The buttons call, over telnet:4444, exactly those standard commands / cfg procedures — fully equivalent to the command line.
See the "OpenOCD / JTAG debug panel" in [`gui/README.md`](../gui/README.md) for details.

---

## 3. Boot from flash (dual mode, selected by `boot_mode_i`)

After reset, the I/O pin `boot_mode_i` decides where the CPU's first instruction comes from:

```
boot_mode_i = 0  ──►  copy-to-RAM: the hardware bootloader (qspi_boot) copies flash into DRAM, then releases the CPU
boot_mode_i = 1  ──►  XIP: the CPU fetches in quad mode directly from the flash-mapped window (0xA0000000) and executes in place
```

### 3.0 Set QE first at power-up (`qspi_qe_init.v`)

On a real W25Q: before `0xEB` Quad Read (XIP), you **must first set the QE (Quad Enable) bit in status register 2**,
otherwise IO2/IO3 remain WP#/HOLD# and the quad read fails. This design adds `qspi_qe_init`: **it runs first after reset**,
a single-line sequence `0x06 WREN → 0x31 WRSR2 (SR2=0x02)` that sets flash QE to 1; during this it occupies the flash pins
while both the CPU and boot stay held in reset; only after `qe_done` are boot/xip released. The full boot chain:

```
reset → qspi_qe_init (set QE) → boot (copy) / xip (fetch) → release the CPU
```

The flash model (`w25q_lite_model.v`) implements the QE bit: `0xEB` responds in quad only when QE=1 (matching real silicon);
QE defaults to 0 at power-up. Pin mux priority: **qe_init > xip > jtagspi > boot > controller**.

> **QE enables only the "quad read" capability and does not affect any single-line command.** After QE is set, the flash
> still listens to single-line commands `0x9F/0x06/0x02/0x03/0x20` etc. as usual — so **even after boot, OpenOCD can still
> program/read flash normally** (OpenOCD jtagspi programming uses only single-line commands, independent of QE). On real
> silicon QE is retained across power cycles and is usually set once.

### 3.1 copy-to-RAM (`qspi_boot.v`)

A pure-RTL hardware bootloader (equivalent to the boot ROM a real SoC runs at reset, but without needing ROM code):
holds the CPU during reset → uses `0x03` READ to read the program at flash offset 0 continuously → writes it into DRAM
`0x80000000` through the mem AXI write port → releases the CPU to boot from `0x80000000` once done.

The program is just an **ordinary bare-metal program** (linked at `0x80000000`, using the normal `link.ld` / `crt0.S`);
no special handling is required.

```bash
# 1) Normal build (exactly the same as bare-metal mode)
cd sdk/baremetal
riscv64-unknown-elf-gcc -march=rv32ima_zicsr -mabi=ilp32 -mcmodel=medany \
  -O2 -ffreestanding -nostdlib -Wall -T link.ld \
  crt0.S examples/helloworld.c -o build/helloworld.elf -lgcc
# 2) ELF -> flash hex (base address 0x80000000)
python3 ../../scripts/make_hex.py build/helloworld.elf ../../tb/tb_soc/flash_helloworld.hex 0x80000000
cd ../../tb/tb_soc
# 3) Run copy boot (DRAM left empty, which proves the bootloader really copied it from flash)
./build_vl/tb_soc +QSPIBOOT +FLASHIMG=flash_helloworld.hex +IMAGE=__none__.hex +MAX_CYCLES=12000000
#   Hello, World! -- I am running after being copied from QSPI flash to RAM.   ← the program booted from flash
```

### 3.2 Quad XIP (`qspi_xip.v`)

`qspi_xip` is an **AXI4 read slave + Quad SPI host**: it translates the CPU's fetch/read requests to the XIP window
(`0xA000_0000`, mask `0xF000_0000`) in real time into the flash's **`0xEB` Fast Read Quad I/O** (command on 1 line;
address + dummy + data on the four lines IO[3:0], 4 bits per clock). The I-cache fetches 8 words at a time (32B, `arlen=7`),
which maps to one `0xEB` transaction reading 8 words returned cycle by cycle.

Both the CPU's I port (fetch) and D port (rodata reads) are routed to XIP via address decode (with 2-master arbitration,
fetch priority).

An XIP program must use **`link_xip.ld`** (code/rodata → `0xA0000000`) + **`crt0_xip.S`** (stack set to DRAM).

```bash
# 1) Build with the XIP linker script (code -> 0xA0000000, stack -> DRAM)
cd sdk/baremetal
riscv64-unknown-elf-gcc -march=rv32ima_zicsr -mabi=ilp32 -mcmodel=medany \
  -O2 -ffreestanding -nostdlib -Wall -T link_xip.ld \
  crt0_xip.S examples/xip_helloworld.c -o build/xip_helloworld.elf -lgcc
# 2) ELF -> flash hex (base address 0xA0000000)
python3 ../../scripts/make_hex.py build/xip_helloworld.elf ../../tb/tb_soc/flash_xip_helloworld.hex 0xA0000000
cd ../../tb/tb_soc
# 3) Reset vector = 0xA0000000, the CPU fetches in quad mode directly from flash and executes (DRAM all empty)
./build_vl/tb_soc +XIPBOOT +FLASHIMG=flash_xip_helloworld.hex +IMAGE=__none__.hex +MAX_CYCLES=20000000
#   Hello, World! -- I am running in place (XIP) from QSPI flash.   ← the CPU executes in place on flash
```

> **XIP firmware constraints**: code + rodata live in flash (read-only); stack / .data / .bss must be in RAM.
> `crt0_xip.S` uses the absolute address `li sp, 0x82000000` to set the stack in DRAM (cannot use PC-relative, since PC is in flash).
> On real silicon, single-line fetch is too slow; a practical XIP requires an **instruction cache + Quad QSPI** (this design is exactly quad).

### 3.3 Comparison of the two boot modes

| | **Copy boot** (QSPIBOOT) | **XIP boot** (XIPBOOT) |
|---|---|---|
| Reset vector | `0x80000000` (DRAM) | `0xA0000000` (flash window) |
| Link script / crt0 | `link.ld` / `crt0.S` (**normal**) | `link_xip.ld` / `crt0_xip.S` (code@0xA0000000, stack@DRAM) |
| Where the program runs | Bootloader copies it into **RAM** to run | Runs **in place in flash** (0xEB quad) |
| How to write the program | **Same as an ordinary bare-metal program** | Note: stack/writable data must be in RAM |
| RAM footprint | Occupies (the whole program) | Doesn't (only stack/data) |
| Flash fetch | Read once at boot only | Every instruction (backed by the I-cache) |

> In one line: **copy boot** = just drop an ordinary program into flash, lowest barrier; **XIP** = the program runs in place
> in flash, saves RAM but needs dedicated linking.

### 3.4 GUI one-click boot

`python3 gui/biriscv_soc_console.py`, the "Mode" dropdown in the toolbar:

- **QSPI copy boot** → pick a bare-metal program (all are listed) → ▶ Launch: automatic normal compile → load into flash →
  bootloader copies to DRAM and runs.
- **QSPI XIP boot** → pick an XIP program (only those whose name contains `xip` are listed, e.g. `xip_helloworld`) →
  ▶ Launch: compile with `link_xip.ld` → load into flash → the CPU fetches in place from `0xA0000000` in quad.

Behind the GUI are exactly the command-line steps above (see `MODE=qspiboot/xipboot` in [`gui/run_soc_backend.sh`](../gui/run_soc_backend.sh)).

### 3.5 The flow real silicon would use: JTAG program flash → reboot → boot from flash (simulated)

The boots above all have the tb preload the image into flash and then boot. **The complete real-silicon flow** is:
OpenOCD **programs the program into flash** over JTAG → **reboots** → the bootloader boots from flash. This full chain has
also been verified:

```bash
./tools/openocd/jtag-flash-boot.sh helloworld
#   == Build helloworld.c -> bin ==
#   == OpenOCD: program helloworld.bin into flash over JTAG, then send ndmreset to trigger a system soft reset ==
#   The bootloader copies flash to DRAM again and releases the CPU to start from 0x80000000
#   Hello, World! -- I am running after being copied from QSPI flash to RAM.
```

**Mechanism: reset with the standard `ndmreset`, not a doorbell.** After OpenOCD finishes programming flash, it writes
`dmcontrol.ndmreset` (the RISC-V Debug Spec standard "reset the whole system except the DM") → inside the SoC, `ndmreset`
is folded into the resets of the QE init + bootloader + CPU (`sys_soft_rst`, see `biriscv_soc.v`); they re-run, re-copy from
the **just-programmed** flash into DRAM, and the CPU boots. **This is a capability real silicon's DM already has** — it uses
no I/O and relies on no magic address.

> **About the doorbell**: early simulation used a "doorbell" — writing the magic `0xB007B007` to the reserved address
> `0x80FFFFF0` to make the tb manually assert reset. But the doorbell is just **testbench code** (`tb_soc.v`, not synthesized
> into the chip); it simply doesn't exist in real silicon, and shouldn't — you can't leave a magic address as a doorbell in a
> real chip. **It has now been replaced by `ndmreset`**: it goes through DM standard registers and holds on real silicon too.
> `dm_sba.v`'s `ndmreset_o` was implemented long ago but previously left dangling and unconnected in `biriscv_soc.v`; it is now
> wired into the reset chain (the DM itself is still reset only by `rst_i`, so OpenOCD does not drop after `ndmreset`). The tb
> doorbell always block is kept but no longer triggers (backward compatible). On the OpenOCD side: the cfg's `ndm_reset` proc
> writes `dmcontrol=0x3` (assert ndmreset), then `0x1` (release); verified in simulation as program flash → `ndm_reset` →
> bootloader re-copies → bare-metal banner, never writing the doorbell address.

> Note: OpenOCD programs flash with `flash write_bank qspi0` (explicit bank name), not `flash write_image` — because the main
> cfg sets the default target to `riscv.cpu` (for mdw/mww), and `write_image` looks up the bank by CPU address and finds none;
> `write_bank` programs directly by bank name and is unaffected by the default target.

### 3.6 A cleaner way: `resume` straight to the XIP entry after programming flash (no reset needed, recommended)

§3.5's `ndmreset` soft reset is designed for **copy-to-RAM** (that mode needs a reset to trigger the bootloader moving
flash→DRAM). For **XIP** there's a more direct approach: **after programming flash, use OpenOCD to point the PC at the XIP
entry and resume** — the CPU fetches and executes in place from the flash-mapped region, no reset needed at all. This is
exactly the real-silicon `reset halt -> program flash -> resume 0xA0000000` flow.

```bash
./tools/openocd/xip-resume.sh xip_helloworld
#   == Build xip_helloworld.c (XIP, linked at 0xA0000000) -> bin ==
#   == OpenOCD: halt -> program flash -> set PC=0xA0000000 -> resume ==
#   Hello, World! -- I am running in place (XIP) from QSPI flash.
```

The OpenOCD side is just three steps:
```tcl
dbg_halt                              ;# halt the CPU (in clean M-mode)
flash write_bank qspi0 xip.bin 0x0    ;# program the XIP program into flash
dbg_csr_write 0x07b1 0xA0000000       ;# dpc = XIP entry
dbg_resume                            ;# the CPU fetches and executes in place from 0xA0000000
```

Mechanism (`+JTAGRESUME`... actually `+XIPRESUME`): in simulation the CPU is reset and parked spinning in DRAM (`j .`,
keeping a clean M state and not running flash garbage), equivalent to real-silicon `reset halt`; then OpenOCD halt→program→resume.

> **Why a "clean M state" is required**: `resume` to XIP runs the CPU from 0xA0000000; the first instruction is often
> `csrw mie` (crt0), which needs M privilege. If the CPU ran garbage before halt and corrupted the privilege state
> (`mstatus`), this instruction raises an illegal-instruction exception → jumps to mtvec=0 in a dead loop. Real-silicon
> `reset halt` guarantees starting from a clean reset M state, which is why this path is stable on real silicon.
>
> **Core changes (so that resume redirection into the slow-region XIP is correct)**, in three layers:
> 1. The criterion for the DM to release halt changes from "wait a fixed number of cycles" to "wait until the front end
>    actually fetches back an aligned instruction from dpc (`dbg_fetch_ready`, only recognizing fetch0)" (`dm_sba.v` / `biriscv_issue.v`).
> 2. Suppress spurious mispredicts within the redirect window (`redirect_pending_q`, `biriscv_issue.v`) — otherwise, while
>    the slow-region fetch hasn't returned, a backward branch would compute the PC as 0 and run off.
> 3. **The 1-cycle race on the first instruction issued after releasing halt** (`allow_redirect_issue_w`, `biriscv_issue.v`):
>    the fetch_fifo is register-based, and in the slow region (XIP) dpc is "aligned and issuable" in the FIFO for only 1 cycle,
>    yet that very cycle is eaten by the issue gate `~dbg_halt_i` — the DM releases halt one cycle later than "the first
>    instruction actually issues," so the first instruction is never consumed, and after releasing halt the issue sees an
>    already-advanced/invalidated slot → illegal-instruction exception (0x12) → jumps to mtvec=0 in a dead loop. Fix: on the
>    cycle where "redirect window && fetch0 aligned with dpc && halt still high", allow the first instruction in the primary
>    slot to issue (this cycle only, primary slot only); the first instruction is popped, the window is cleared, and the DM
>    cleanly releases halt on the next cycle.
>
> All three are strictly gated on `redirect_pending_q & dbg_halt_i`; in normal operation (`dbg_halt_i≡0`) the logic is
> bit-for-bit equivalent to the original. **DRAM redirect (DBGTEST single-step/breakpoint) + Linux boot + copy/QSPI/reset-XIP
> all regress without impact.**

### 3.7 Resume after **updating** flash: you must `fence.i` to flush the I-cache first

§3.6 is the **first** program: after reset the I-cache is empty, so a resume to XIP naturally misses → fetches the new
instructions from flash, so no cache flush is needed. But **updating flash after the program has already run in XIP** is
different:

> **The I-cache caches XIP fetches.** Once the program has run in XIP → code lines have entered the I-cache; if you then
> change flash and `resume` to the entry, the front end hits the old cache lines and runs the **old** instructions, not
> re-reading from flash automatically.
> (`dbg_redirect` only changes the PC, not the cache; the single-line `icache_invalidate` port is tied to 0; only a full flush works.)

**Empirically confirmed** (`tools/openocd/flash-update-icache-test.sh`): two programs A/B differing by just one immediate in
one instruction (printing `AAAA` vs `BBBB`, the differing byte inside an already-cached code line). Program A ran → update to
B → resume:
- **Without flushing cache**: prints `AAAA` (old instruction, I-cache hits the old line) ❌
- **With `fence.i` first**: prints `BBBB` (new instruction) ✅

> ⚠️ Don't be fooled by "string difference": if A/B differ only in the printed **string constant**, it will "look correct"
> even without flushing the cache, because strings are read with `lbu` over the **D port**, and the XIP region (`0xA...`) is
> **uncacheable** for the D port (only DRAM `0x8...` is cacheable) → the string is re-read from flash each time. To test
> I-cache invalidation, the difference must land on **instruction** bytes.

**How to flush**: have the CPU execute a `fence.i` (`CSR ifence → fetch_invalidate → full icache flush`). OpenOCD has no
ready-made cache-flush command, so use a DRAM stub and let the core run through it:

```tcl
dbg_halt
# ① Update flash (one of two ways):
flash write_bank qspi0 new.bin 0x0                 ;# path ①: program with jtagspi
#   or path ②: qspi_lite software commands -- WREN(0x06)+SE(0x20 sector erase)+PP(0x02 write), see the qflash_* procs
# ② Put a stub in DRAM: fence.i; lui t0,0xa0000; jr t0
sba_write 0x80001000 0x0000100f                    ;# fence.i (flush the I-cache)
sba_write 0x80001004 0xa00002b7                    ;# lui  t0,0xa0000
sba_write 0x80001008 0x00028067                    ;# jr   t0  -> 0xA0000000
# ③ resume into the stub: run fence.i to flush the cache -> jump to the XIP entry, fetch the NEW instructions from flash
dbg_csr_write 0x07b1 0x80001000
dbg_resume
```

One-shot script (A/B comparison, running all three arms noflush/fencei/qspilite):
```bash
./tools/openocd/flash-update-icache-test.sh fencei     # A->update to B->fence.i->resume, prints BBBB
./tools/openocd/flash-update-icache-test.sh qspilite   # update with qspi_lite WREN+SE+PP, prints BBBB
```

> **Both update paths are verified in simulation**, and both need this `fence.i` step:
> ① OpenOCD `flash write_bank` (jtagspi); ② qspi_lite software commands (WREN+SE erase+PP write, driving 0x95000000 over SBA).
> Note the `qflash_write` proc only does WREN+PP; **before updating existing content you must first WREN+SE (0x20) to erase the
> sector** (a real NOR flash must be erased before writing; the script's qspilite arm already includes the erase step).

---

## Pin mux priority (`biriscv_soc.v`)

The flash pins are multiplexed among several users, with priority:

```
qe_init (set QE at power-up)  >  xip (fetch)  >  jtagspi (OpenOCD debug)  >  boot (hardware boot copy)  >  qspi_lite (software commands)
```

- Single-line sources (qe_init/jtagspi/boot/ctrl): drive IO0=MOSI, read IO1=MISO, IO2/IO3 not driven.
- Quad source (xip): drive/sample IO[3:0] per `xip_io_oe`.

---

## Module list

| File | Role |
|---|---|
| `src/soc/qspi_lite.v` | Command-style QSPI controller (AXI-Lite @0x95000000) |
| `src/soc/qspi_qe_init.v` | Set the QE bit at power-up (WREN+WRSR2) to make 0xEB quad read available |
| `src/soc/qspi_boot.v` | Hardware bootloader (copy-to-RAM) + boot_mode selection |
| `src/soc/qspi_xip.v`  | Quad XIP read controller (AXI read slave + 0xEB quad host) |
| `src/soc/flash_model/w25q_lite_model.v` | W25Q128 behavioral model (4-line IO, single-line commands + 0xEB, with QE bit) |
| `src/soc/debug/jtag_dtm.v` | Contains the jtagspi proxy (IR=0x12) bypass |
| `tools/openocd/aivado.cfg` | Main config (debug + flash bank, used by the GUI) |
| `tools/openocd/aivado-flash*.cfg` | flash-specific scripts (probe / write_image / verify) |
| `sdk/baremetal/examples/helloworld.c` | Copy-boot example (normal link at 0x80000000) |
| `sdk/baremetal/{link_xip.ld,crt0_xip.S,examples/xip_helloworld.c}` | XIP example (linked at 0xA0000000, stack in DRAM) |

## Simulation plusargs

| plusarg | Effect |
|---|---|
| `+QSPITEST` | qspi_lite controller self-test (read ID / page program / read back) |
| `+QSPIBOOT` | copy-to-RAM boot (boot_mode=0, copy from `+FLASHIMG` into DRAM) |
| `+XIPBOOT`  | Quad XIP boot (reset=0xA0000000, quad fetch from flash) |
| `+JTAGFLASHBOOT` | the flow real silicon would use (reproduced in sim): flash initially empty (boot_mode=0), wait for OpenOCD to program + `ndmreset` soft reset, then boot from flash (see §3.5) |
| `+FLASHIMG=<hex>` | preload the image at flash offset 0 (with QSPIBOOT/XIPBOOT) |
| `+JSTRACE` | print the SPI bytes actually sent/received by flash (debugging jtagspi) |
