# JTAG Debug (OpenOCD-compatible, full-featured)

> _Part of **Aivado** — an open-source framework for rapid AI SoC generation & deployment. Repo ↔ paper map (sections, terms, numbers): a document that is not in this release._

The **OpenOCD-compatible JTAG debug module** added to Aivado. Via JTAG → DMI → Debug Module,
it now supports the full range of in-core debug capabilities:

| Capability | Mechanism | Status |
|---|---|---|
| **halt / resume** | dmcontrol.haltreq → gate off issue/fetch; report halted after the pipeline drains | ✅ Verified |
| **Read/write GPR** | Abstract command access-register (core reads/writes the named register port while halted) | ✅ Verified |
| **Read CSR** | misa / dpc / dcsr (built-in values + the dpc register) | ✅ Verified |
| **Single step** | dcsr.step: force single-issue + auto re-halt after issuing one instruction | ✅ Verified |
| **Software breakpoint** | dcsr.ebreakm: entering debug on an ebreak hit, dpc = the ebreak's PC | ✅ Verified |
| **Resume redirect** | On resume, redirect pc_x_q + fetch to dpc via the branch_csr path | ✅ Verified |
| **System Bus Access** | sbcs/sbaddr/sbdata → AXI direct read/write to memory + peripherals (**without halting the core**) | ✅ Verified |

```
OpenOCD ──TCP(remote_bitbang)──> C++ bridge in tb_soc ──TCK/TMS/TDI/TDO──> jtag_dtm(TAP)
   │                              DMI ──> dm_sba(Debug Module)
   │                                       ├── abstract command ──> core halt/step/read-write GPR·CSR
   │                                       ├── ebreak ────> halt on hit (dcsr.ebreakm)
   │                                       └── SBA ───────> AXI master ──> interconnect ──> DRAM/peripherals
```

> **Design principle: all debug logic is gated** (dbg_halt / dbg_step / dbg_ebreakm / dbg_redirect).
> When debug is not active (no `+DBGTEST`, no `+JTAG` haltreq), these signals stay 0, and the core behaves
> exactly like the original biriscv — **normal Linux boot is unaffected** (confirmed by regression).

## Components
| File | Role |
|---|---|
| `src/soc/debug/jtag_dtm.v` | JTAG TAP/DTM (RISC-V Debug 0.13: IDCODE/DTMCS/DMI scan chains, single-clock-domain oversampling) |
| `src/soc/debug/dm_sba.v` | Debug Module: dmcontrol/dmstatus + abstract commands (GPR/CSR/halt/step/breakpoint) + sbcs/sbaddr/sbdata |
| `src/soc/debug/dm_axi_master.v` | SBA read/write → AXI4 single-beat transactions (8/16/32 bit), connected to the soc's idle inport |
| `src/soc/debug/riscv_debug.v` | Top-level wrapper of the above + a tb-driven DMI test port |
| Core changes | `biriscv_issue.v` (halt/single-step gating, GPR read/write port, redirect via branch_csr), `biriscv_csr.v` (ebreak→debug), `riscv_core.v` / `riscv_top.v` / `biriscv_soc.v` (wiring) |
| `tb/tb_soc/jtag_rbb.cpp` | Simulation-side remote_bitbang TCP bridge (DPI-C) |
| `tb/tb_soc/dbg_fast_test.vh` | Fast debug self-test (`+DBGTEST`, drives DMI directly, bypassing slow JTAG) |
| `tb/tb_soc/jtag_selftest.vh` | SBA self-test through the JTAG TAP (`+JTAGTEST`) |
| `tools/openocd/aivado.cfg` | OpenOCD config + TCL procedures for halt/step/breakpoint/SBA |

## Option 1: Fast self-test (no OpenOCD needed, verified all PASS)
Drives DMI directly; halt→read misa/dpc→read-write GPR→single step→software breakpoint runs in a few thousand cycles:
```bash
cd tb/tb_soc && ./build.sh
./build_vl/tb_soc +IMAGE=image.hex +DBGTEST +MAX_CYCLES=2000000
cat dbg_result.txt
```
Expected output (ERR=0, all PASS):
```
[DBG]   halt:PASS                          # dmstatus=0x382（allhalted）
[DBG]   read misa:PASS                     # 0x40001101 (RV32IMA)
[DBG]   read dpc:PASS                      # PC at halt
[DBG]   write/read GPR x10:PASS            # 0x1234abcd loopback
[DBG]   single step (PC advances):PASS     # dpc +4
[DBG]   SW breakpoint (ebreak->halt):PASS  # dpc = PC of the ebreak (0x80200004)
[DBG] ===== debug quick self-test: all PASS (halt/registers/single step/breakpoint) =====
```
There is also an SBA self-test through the real JTAG TAP:
```bash
./build_vl/tb_soc +IMAGE=image.hex +JTAGTEST +MAX_CYCLES=3000000
```

## Option 2: Real OpenOCD client (examine + standard commands tested and passing)
```bash
sudo apt install -y openocd   # requires 0.12+
```
Two terminals:
```bash
# Terminal A: start the simulation, open JTAG port 9999 (matches the remote_bitbang port in the .cfg)
cd tb/tb_soc && JTAG=9999 ./run.sh
# Terminal B: connect OpenOCD
openocd -f tools/openocd/aivado.cfg
```
**OpenOCD examine passes completely**, and a gdb server is started (measured output):
```
Info :  hart 0: XLEN=32, misa=0x40001101
Info : starting gdb server for riscv.cpu on 3333
Info : Listening on port 3333 for gdb connections
```
**Standard OpenOCD debug commands work directly** (tested: halt / reg pc / step / mdw / resume):
```
> halt
> reg pc
pc (/32): 0x80000104
> step ; reg pc
pc (/32): 0x80000108        # single step, PC exactly +4
> step ; reg pc
pc (/32): 0x8000010c        # another +4
> mdw 0x80000000
0x80000000: 15c0006f        # read memory through SBA
> resume
```
You can also telnet in for interactive use (port 4444) with the procedures wrapped in the `.cfg` (`dbg_halt` / `dbg_regs` /
`dbg_step` / `dbg_bp_set` / `sba_read` …), equivalent to the standard commands but going through the low-level DMI.

> **Reconnect**: The JTAG bridge (`jtag_rbb.cpp`) supports OpenOCD connecting/disconnecting repeatedly — after one OpenOCD
> exits (normal shutdown, disconnect, or even being killed), **the simulation keeps running**, and the next OpenOCD can
> connect again directly, with no need to restart the simulation.

### Troubleshooting connection failure (`Bad file descriptor`)
If OpenOCD reports:
```
Info : Connecting to localhost:9999
Error: Error on socket 'Failed to connect': errno==9, Bad file descriptor.
```
it means **the simulation's JTAG connection slot is held by a leftover OpenOCD** (a single simulation accepts only one OpenOCD at a time).
In this case examine actually failed, the core is not really connected, so commands like `mdw`/halt get **no response**. Fix:
```bash
pkill -9 openocd        # kill all leftover openocd processes, then reconnect
```
The GUI case is the same: if the bottom panel never shows "[Ready]", or commands get no response, it's most likely a leftover openocd —
first run `pkill -9 openocd` in the terminal, then click "Connect OpenOCD". (The bridge has been fixed to support reconnect, but if the old
simulation binary was not rebuilt, it is still one-shot connection, so remember `cd tb/tb_soc && ./build.sh` to recompile.)

### Protocol adaptations the DM makes so standard OpenOCD works
| Symptom | Root cause | Fix (dm_sba.v) |
|---|---|---|
| OpenOCD mis-detects XLEN=64 | examine first tries a 64-bit access-register; if we don't report cmderr it's taken as supported | For aarsize>2 (64/128-bit) return `abstractcs.cmderr=2`, so OpenOCD falls back to 32-bit → XLEN=32 |
| `unable to resume` (examine hangs) | After resume, OpenOCD waits for `dmstatus.allresumeack` (bit17), which we hadn't implemented | Add `resumeack_q` (bit16/17), set after handling resumereq; **sticky** — cleared only by haltreq/a new resumereq, not by the auto-halt of single-step/ebreak (otherwise OpenOCD won't see it in time) |
| `Failed to read mstatus` | OpenOCD reads CSRs like mstatus, we returned cmderr=2 → abort | Reads of unmodeled CSRs all return 0 (no error); with no in-core CSR read port this is an honest approximation (halt is in M-mode) |
| Polling data0 gets a stale value | abstractcs.busy stuck at 0 | Set busy=1 while a command is being processed (abs_go!=0), so the debugger waits for the result |

> **Still a minimal DM**: progbuf, hardware triggers (triggers, OpenOCD reports "Found 0 triggers"), and
> abstractauto are not implemented. GDB breakpoints just use **software breakpoints** (ebreak); hardware watchpoints are unsupported.
> `mdw/mww` go through SBA (without halting the core); with progbuf=0 OpenOCD gives a fence-consistency warning, but functionality is unaffected.

## GDB (tested and passing with gdb-multiarch)
Install RISC-V's gdb:
```bash
sudo apt install -y gdb-multiarch          # generic, can connect to RV32 (this repository was tested with it)
# or riscv32-unknown-elf-gdb / riscv-none-elf-gdb (shipped with the toolchain)
```
Three-layer chain: `gdb ──RSP──> OpenOCD(gdb server :3333) ──DMI/JTAG──> Debug Module ──> core`
```bash
gdb-multiarch vmlinux           # or your .elf (works without symbols too)
(gdb) set arch riscv:rv32
(gdb) set remotetimeout 300     # in simulation GDB's stepi needs several JTAG round trips and takes seconds per step, so raise the timeout
(gdb) target extended-remote :3333
(gdb) info reg pc sp ra a0      # read GPRs + pc (tested)
(gdb) x/2xw 0x80000000          # read memory, first word 0x15c0006f (through SBA, tested)
(gdb) set $a0 = 0x1234abcd      # write a register (tested, reads back the same)
(gdb) monitor step              # single step (PC +4, tested)
(gdb) break *0x80200004         # software breakpoint (GDB writes ebreak)
(gdb) continue
```
**Tested end-to-end and passing with gdb-multiarch 15.1 + OpenOCD 0.12**: connect / `info reg` (reads out the real
pc·sp·ra·a0) / `x` (reads memory correctly) / `set $reg` (write-read consistent) / single step (PC advances) all OK.
> **Use `monitor step` for single-stepping instead of GDB's `stepi`**: in simulation, JTAG is bit-by-bit oversampled, so one `stepi`
> requires several DMI rounds + a full register readback, taking several seconds, which triggers OpenOCD's 1s keep_alive warning (it retries but is slow).
> `monitor step` does the single step on the OpenOCD side, one fewer GDB readback round, and is much faster. On a real FPGA, JTAG is parallel hardware,
> so `stepi` is fast there too. Complex scenarios (hardware watchpoints) are limited by the minimal DM; use software breakpoints instead.

## QSPI flash (standard flash commands, jtagspi bypass)

On the same TAP, besides RISC-V debug (DMI, IR=0x11), there is also a built-in **OpenOCD jtagspi proxy** (IR=0x12),
which lets you use **OpenOCD's standard flash commands** to directly program the off-chip QSPI flash (behavioral model = W25Q128, JEDEC `EF 40 18`).
`aivado.cfg` already includes a flash bank (`qspi0`); just connect and it works.

```bash
JTAG=9999 ./run.sh                            # terminal A: start the simulation
openocd -f tools/openocd/aivado.cfg       # terminal B: connect OpenOCD (includes the flash bank)
telnet localhost 4444                          # terminal C: command line
```
```
> flash probe qspi0                            # read the JEDEC ID, identify the device (probe must come first)
    Found flash device 'win w25q128fv/jv' (ID 0x1840ef)
> flash info qspi0                             # capacity / sector layout
> flash write_bank qspi0 /path/app.bin 0x0     # program to flash offset 0 (explicit bank name, .bin/.hex/.elf)
> flash verify_bank qspi0 /path/app.bin 0x0     # verify they match (jtagspi does not support verify_image, use this)
> flash read_bank qspi0 /tmp/back.bin 0x0 256   # read back 256 bytes to a file
```
> ★ Use `flash write_bank qspi0` (explicit bank name), **do not use `flash write_image`** — the main cfg sets the default target
> to `riscv.cpu` (for mdw/mww), and `write_image` looks up the bank by the file/CPU address, which reports `no flash bank found
> for address ...` (the XIP `.elf` segment address 0xA0000000 collides especially). The dedicated script `aivado-flash-wr.cfg`
> has no `targets riscv.cpu`, and there `write_image` can be used. The offset is the offset inside the flash chip (`0x0` = chip head).

**Tested end-to-end and passing with OpenOCD 0.12**: probe (`win w25q128`) / write_image (65536 bytes) /
verify_bank (contents match) / read_bank (readback cmp consistent) all OK.

- Dedicated scripts: `aivado-flash.cfg` (exits after probe), `aivado-flash-wr.cfg`
  (probe+write+verify+read all in one).
- **GUI**: check "JTAG debug" to start → connect OpenOCD → open the bottom "▶ QSPI flash advanced" collapsible section → "QSPI flash" panel:
  `Probe flash` / `File+offset Program` (= `flash write_bank`, put `0x0` in "@offset" not the link address) / `Verify`.
- For **booting** from flash (copy-to-RAM / Quad XIP), see [`docs/QSPI-flash.md`](../../docs/QSPI-flash.md).

> Proxy format = same as xilinx_bscan_spi/NEORV32: `DR = [marker=1][32b length][SPI data]`,
> not a raw SPI stream; the proxy state machine inside `jtag_dtm.v` parses it and drives the flash pins directly.

> **QE does not affect programming**: at power-on the SoC first sets the flash QE bit to 1 (for XIP quad-line reads), but OpenOCD programming
> goes entirely through single-line commands (WREN/PageProgram/Read/Erase), unrelated to QE — **after boot, connecting OpenOCD
> can still probe / write_image / verify / read as usual**.

**Low-level method (mdw/mww / sba_read / sba_write)**: besides the `flash` command, you can also use generic memory read/write
to directly poke the qspi_lite controller registers (@0x95000000) to manually drive the flash — for reading the JEDEC ID, debugging the controller,
and verifying the register protocol. See §1.1 of [`docs/QSPI-flash.md`](../../docs/QSPI-flash.md).
> Note that in the main cfg, after the flash bank there is `targets riscv.cpu`: it sets the default target back to the CPU, otherwise
> `mdw`/`sba_read` will hit the flash proxy target and make OpenOCD crash on an assertion.

**High-level one-shot procedures (just fill in address/data to read/write)**: the main cfg also predefines three procedures that internally
drive the controller via `sba_*`, poll done, and read back; you only provide the address/data:
```tcl
qflash_id                    ;# read the JEDEC ID -> EF 40 18
qflash_read 0x0 4            ;# command 0x03, read 4 bytes, printed in hex
qflash_write 0x0 DE AD BE EF ;# automatic WREN + page program, write bytes (separated by spaces)
```
The buttons on line 4 "flash direct read/write" of the GUI flash panel are exactly these three procedures. See §1.2.

> **QE / setting QE at power-on**: after SoC reset, `qspi_qe_init` first sets the flash QE bit to 1 (for XIP 0xEB quad-line reads);
> it only affects quad-line reads, not single-line commands, so programming after boot works as usual. See docs/QSPI-flash.md §3.0.

## Parameters
- IDCODE: `0xDEB10001` (see `jtag_dtm.v` and the `.cfg`'s `-expected-id`)
- JTAG port: in simulation use `+JTAG=<port>` (or `JTAG=<port> ./run.sh`)
- ebreak encoding: `0x00100073` (note `0x00000073` is **ECALL**, not EBREAK)
- Memory map: DRAM 0x80000000 / irq 0x90000000 / timer 0x91000000 / uart 0x92000000 / spi 0x93000000 / gpio 0x94000000 / **qspi controller 0x95000000** / **XIP window 0xA0000000**

## Implementation notes / pitfalls
- **halt = gate off issue/fetch**: `fetch0_accept_o &= ~dbg_halt`; the pipeline drains naturally, without touching fetch's branch logic.
- **Single step**: force single-issue + re-halt immediately after detecting `dbg_issued` (one instruction issued).
- **Software breakpoint**: when `dcsr.ebreakm` is on, the CSR suppresses the ebreak trap and instead emits a `dbg_ebreak` pulse to make the DM enter halt, and dpc latches the ebreak's PC.
- **Resume redirect (key)**: to make the core jump to an arbitrary dpc after resume, you **must not** clear halt first and then jump (it would first execute the instruction at the old PC and derail). The correct way: **while the core is still halted (frozen)**, use the core's own `branch_csr_request` path (highest priority at trap level) to redirect `pc_x_q` and fetch **together** to dpc, and only after fetch is aligned to dpc do you clear halt — so the core starts cleanly from dpc.
- **Single-clock-domain oversampling**: the DTM does a 2-FF synchronization + edge detection on TCK/TMS/TDI at the system clock, avoiding cross-clock-domain issues.
- **Reconnectable JTAG bridge**: `jtag_rbb.cpp` detects abnormal OpenOCD disconnect (recv returns RST/`n<0`) and releases the connection slot;
  OpenOCD `shutdown` (sends `Q`) only disconnects, **no longer makes the simulation $finish** — so the same simulation can be connected/disconnected repeatedly.
  The early one-shot-connection implementation would make the second connection report `Bad file descriptor` with unresponsive commands (see troubleshooting above).
- **AW/W must be concurrent**: peripherals go through axi4_lite_tap converted to AXI-Lite, which requires AW and W to be valid at the same time.
- **Response routing**: arb routes responses by `bid/rid[3:2]`; the debug master port uses id=0 to connect to inport0.
