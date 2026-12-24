# tb_soc —— biRISC-V + full-RTL peripheral SoC

> _Part of **Aivado** — an open-source framework for rapid AI SoC generation & deployment. Repo ↔ paper map (sections, terms, numbers): a document that is not in this release._

> **Two console images** (same kernel, only the dtb changes; select with [`build-os/build_image.sh`](../../build-os/build_image.sh)):
> - **hvc0** (`image/biriscv-linux-5.4-hvc0.elf`, = the default `biriscv-linux-5.4.elf`): the console goes through SBI firmware,
>   **stable, fully interactive**. The UART is still real RTL, the kernel just drives it through SBI. ← Use this one day-to-day.
> - **ttyUL0** (`image/biriscv-linux-5.4-ttyul0.elf`): the console is driven directly by the **kernel's own uartlite driver** on the real UART,
>   with interrupts through irq_ctrl (Xilinx INTC). **✅ Now fully interactive** (boots to shell + `uname -a`/`cat /proc/cpuinfo`/`ls`
>   go through the real RTL interrupt path in both directions, verified). Slower than hvc0 (one trap + ISR per character); see "ttyUL0 status" at the end.
>
> ```bash
> ELF=image/biriscv-linux-5.4-hvc0.elf   ./tb/tb_soc/run.sh   # stable, interactive (default)
> ELF=image/biriscv-linux-5.4-ttyul0.elf ./tb/tb_soc/run.sh   # real driver (now fully interactive)
> ```

Here the **UART, Timer, GPIO, SPI, and interrupt controller are all real RTL** (taken from ultraembedded/riscv_soc,
now in [`src/soc/`](../../src/soc)), not C++/behavioral models. The biRISC-V core hangs off riscv_soc's
AXI interconnect (arb→tap); the peripherals are real registers with real logic; **the UART output is shifted out
one bit at a time on the real serial line `uart_tx`**, and the testbench just deserializes it back into bytes and prints them, like an oscilloscope.

```
   ┌──────────── biriscv_soc (DUT) ────────────────────────────────┐
   │  biRISC-V riscv_top ──(cpu_i/cpu_d AXI)──► axi4_arb ─► axi4_tap │
   │   (with i/d-cache)                                │            │
   │                       0x80000000.. (else) ────────┤► mem_* ────┼──► axi4_ram (DRAM, tb)
   │                       0x90000000 irq_ctrl  ◄───────┤            │
   │                       0x91000000 timer     ◄───────┤            │
   │                       0x92000000 uart_lite ◄───────┤ RTL periph. │──► uart_tx (real serial)
   │                       0x93000000 spi_lite  ◄───────┤            │
   │                       0x94000000 gpio      ◄───────┘            │
   │   irq_ctrl ─(intr)─► core                                       │
   └────────────────────────────────────────────────────────────────┘
                                                          the tb deserializes uart_tx → stdout
```

## Files (only the testbench remains in this directory; the design moved to src/)
| File | Purpose |
|---|---|
| `tb_soc.v`      | testbench: clock/reset + DRAM + **UART serial deserializer** (8N1, BIT_DIV=24) + JTAG bridge + debug self-test |
| `axi4_ram.v`    | behavioral AXI4 burst DRAM (accepts `mem_*`, loads +IMAGE/+DISK images itself via `$readmemh`) |
| `jtag_rbb.cpp`  | JTAG remote_bitbang TCP bridge (DPI-C): OpenOCD bit-bangs the JTAG TAP through it |
| `dbg_fast_test.vh` | fast debug self-test (`+DBGTEST`): drives DMI directly to run halt/register/single-step/software-breakpoint |
| `jtag_selftest.vh` | SBA + halt/register self-test through the real JTAG TAP (`+JTAGTEST`) |
| `build.sh`/`run.sh` | compile / run |

> The DUT `biriscv_soc.v` (integration top) + the riscv_soc peripheral interconnect now all live in
> [`src/soc/`](../../src/soc); `build.sh` pulls the design from there.
| `build.sh`/`run.sh` | build/run (verilator by default) |

## Usage
```bash
./build.sh            # verilator --binary --timing build (pure RTL, no C++ harness)
./run.sh              # boot Linux, UART output comes from the real serial line
# When debugging the AXI interconnect:
./build.sh && ./build_vl/tb_soc +IMAGE=image.hex +PROBE      # enable the fetch / data-access / R-channel counting probes
ELF=other.elf ./run.sh ; MAX_CYCLES=300000 ./run.sh ; TRACE=1 ./run.sh
```

### JTAG debugging (OpenOCD / GDB)
The tb has a built-in JTAG remote_bitbang bridge (`jtag_rbb.cpp`) that lets OpenOCD bit-bang the SoC's
JTAG debug module ([`src/soc/debug/`](../../src/soc/debug)) over TCP. Two self-tests + a real OpenOCD entry point:
```bash
# 1) Quick self-test (drives DMI directly, no OpenOCD needed; expected ERR=0 in dbg_result.txt)
./build_vl/tb_soc +IMAGE=image.hex +DBGTEST  +MAX_CYCLES=2000000
# 2) Self-test through the real JTAG TAP (SBA + halt + register read/write)
./build_vl/tb_soc +IMAGE=image.hex +JTAGTEST +MAX_CYCLES=3000000
# 3) Open the JTAG port for a remote OpenOCD/GDB connection (remote_bitbang)
JTAG=9999 ./run.sh        # then start openocd -f tools/openocd/aivado.cfg
```
The bridge supports OpenOCD **connecting/disconnecting repeatedly** (after one OpenOCD exits the simulation continues, and the next one can reconnect right away).
> Can't connect, getting `Bad file descriptor`? A leftover openocd is holding the connection slot — `pkill -9 openocd` and reconnect.
> (After editing `jtag_rbb.cpp`, remember to `./build.sh` to recompile, otherwise you still get the old one-shot connection behavior.)

For the full OpenOCD/GDB flow see [`tools/openocd/README.md`](../../tools/openocd/README.md).

## ⚠️ Key fix: the AXI ID of biRISC-V through the riscv_soc interconnect (otherwise fetch stalls)
Plugging biRISC-V straight into riscv_soc **hangs right after fetching the first cache line and runs 0 instructions**.
The root cause is in `rtl/axi4_arb.v`: it routes read responses back to a given inport by the **top 2 bits of the read-response ID `rid[3:2]`**,
but **does not change the ID** when forwarding AR (it passes the master's arid through unchanged). soc.v wires them up as `inport1=cpu_d,
inport2=cpu_i`, which therefore requires:

| master | wired to arb | needs ID[3:2] | AXI_ID set |
|---|---|---|---|
| icache (cpu_i) | inport2 | `2'b10` | **8** |
| dcache (cpu_d) | inport1 | `2'b01` | **4** |

But biRISC-V defaults `ICACHE_AXI_ID = DCACHE_AXI_ID = 0` → all responses get routed to inport0 (no core attached) →
read data never gets back to the icache → stall. The fix is to pass the core
`.ICACHE_AXI_ID(4'd8)` and `.DCACHE_AXI_ID(4'd4)` in `biriscv_soc.v`. With that it boots all the way to a shell.

Diagnostic method (kept for reference): with `+PROBE` on, you can see `mem_R` (the read beats issued by DRAM) keep climbing while
`core_R` (the read beats received by the icache) stays 0 — meaning the read data is dying inside the interconnect, which points to the arb's rid routing.

## Why tb_soc (the two earlier generations were deleted)
Early on there were `tb_top` (SystemC+C++, both UART and memory were C++ models) and `tb_rtl` (pure RTL but the UART was
a tb-internal MMIO hook, no real peripheral). Both generations have been replaced by **tb_soc** and deleted: tb_soc's UART/Timer/
GPIO/SPI/interrupt-controller are **all real RTL**, the UART output is **deserialized bit by bit off the real serial line**, and it supports
a **real interrupt-driven path (ttyUL0)** — none of which the earlier two could do. The generic ELF→hex tool has moved to
[`scripts/make_hex.py`](../../scripts).

## Interactive input (supported, real serial)
The tb has a serial **transmitter**: it shifts the characters from the `+INPUT` file into the real
uart_lite's `rx_i` pin one bit at a time at 8N1/BIT_DIV → SBI getchar → hvc0 → shell. The character source uses "reopen file + fseek",
so you can `echo 'ls /' >> live.txt` in another terminal to send commands live.

```bash
# Command line:
: > live.txt
INPUT=live.txt ./run.sh
# In another terminal, after ~ # appears:
echo 'uname -a' >> live.txt

# Or use the GUI directly (recommended):
python3 ../../gui/biriscv_soc_console.py
```

**★ Flow control (key)**: Linux's hvc0 is adaptive polling — when idle it may only read the UART once every few seconds,
while uart_lite RX has only a 1-deep buffer. So the transmitter **watches `u_dut.u_soc.u_uart.rx_ready_q`**
(=1 when full, =0 after the kernel reads the RX register) and only sends the next character once the previous one has been drained — so
no matter how slowly the kernel polls, nothing is dropped. In practice `uname -a / ls / cat /proc/cpuinfo` command echo + output all come through complete.

## GUI
[`gui/biriscv_soc_console.py`](../../gui/biriscv_soc_console.py) (+ `run_soc_backend.sh`)
is tb_soc's Tkinter console: start button / output window / input box / command history / Ctrl-C / virtual disk /
waveform recording. Input goes through file append (fed in by the serial transmitter above). Needs `python3-tk`. See [`gui/README.md`](../../gui/README.md).

## ttyUL0 status (kernel directly drives uartlite, now fully interactive)
Goal: have the kernel's own uartlite driver + Xilinx INTC driver drive the real UART directly (interrupt-driven), not through SBI.

**Changes made** (all in the repo, reproducible):
- `~/rvlinux/linux-5.4/drivers/irqchip/irq-xilinx-intc.c`: patched so that in primary mode it calls `set_handle_irq()`
  + adds a root interrupt handler, letting the custom `irq_ctrl` (= Xilinx XPS INTC) act as **the root interrupt controller on RISC-V 5.4**
  (5.4 has no `riscv,cpu-intc` domain; the original driver only supported MicroBlaze). Kconfig adds a prompt for `XILINX_INTC`.
- Kernel config (see [`build-os/_kernel54.sh`](../../build-os/_kernel54.sh)): enable `CONFIG_XILINX_INTC` /
  `CONFIG_SERIAL_UARTLITE` / `_CONSOLE`.
- dts ([`build-os/dts/config32_ttyul0.dts`](../../build-os/dts/config32_ttyul0.dts)): add `intc` (xps-intc @0x90000000)
  + `uart0` (uartlite @0x92000000, interrupt on intc line 1), `console=ttyUL0`.

**Verified working**:
- the intc driver initializes `irq-xilinx: num_irq=4`; uartlite probe `ttyUL0 at MMIO 0x92000000 (irq=1)`;
- `console [ttyUL0] enabled`, **the entire kernel boot log is output through the real uartlite driver (polled)**;
- the SBI firmware `mideleg` delegates external interrupts to S-mode; the UART fires one interrupt per character (the hardware path works).

**Key root cause (biriscv core sticky SEIP) — fixed**: in `src/core/biriscv_csr_regfile.v`,
`csr_mip_r = csr_mip_r | csr_mip_next_r` (OR only, never cleared), and `mip.SEIP` is read-only to software, so once
an external interrupt sets SEIP it **sticks permanently** → after the first external interrupt the core is trapped on a phantom pending. Fix: before the OR,
clear `csr_mip_r[MEIP]/[SEIP]` so they follow the level of `ext_intr_i` (the timer/software bits are untouched; hvc0 has no external interrupts and is unaffected).
**This is a real biriscv RTL bug** — anyone using it for interrupt-driven peripherals will hit it. After the fix external interrupts can chain-fire, and
ttyUL0 boots fully to a shell and is interactive in both directions.

**What was earlier misjudged as a "hang" was really "slow + a display artifact"**: interrupt-driven output takes one CPU trap + ISR per character (with the MMU on it also
walks page tables), far slower than hvc0's polling; on top of that the tb's deserializer originally dropped the **back-to-back (no-gap) characters** of interrupt-driven TX,
and the two together made "slow" look like "dead". **The deserializer has been hardened** (sample the stop bit, remove the U_DONE delay, no back-to-back drops).

**Debug tools (kept, useful for RTL work)**: the tb's `+PROBE` (counts intr_edges/intr_hi/tx_wr/tx_chars + prints
intc pending/enable, uart rx_ready), `+EVLOG=<cycle>` (per-event logging of TX write / IAR ack / intr edge);
the isolation image `build-os/dts/config32_diag.dts` (console=hvc0 + uart0/intc nodes) lets you `echo >/dev/ttyUL0`
to test interrupt-driven TX in isolation (initramfs has a static `/dev/ttyUL0` node `c 204 187`, already in `_kernel54.sh`).

> Minor blemish: during interaction the **first character** of the first command is occasionally lost (a first-character RX timing edge); just retype it; it does not affect anything after.
