# gui/ —— Serial Console GUI

> **⚠ Two different GUIs live in `gui/`**: **(1) this serial-console GUI** (`biriscv_soc_console.py`, below) talks
> to the Linux/baremetal running inside the simulation; **(2) the node-editor GUI** (`acc_app.py`, see
> **[README_node_editor.md](README_node_editor.md)**) is the framework's **AI-SoC composition** front-end (drag AI
> operators → DSE → export project) — that's Aivado capability #1/#2/#3 per the paper map.

A Tkinter graphical console on WSLg / X11 that interacts with the Linux (or bare-metal program) running inside the simulation.

```bash
python3 gui/biriscv_soc_console.py
```

## Files
| File | Purpose |
|---|---|
| `biriscv_soc_console.py` | The GUI itself (Tkinter): toolbar + output pane + input box + command history |
| `run_soc_backend.sh` | The backend the GUI calls: compile/fetch image per mode → convert to hex → launch `tb/tb_soc` |
| `../sdk/baremetal/build_xip_bin.sh` | One-shot build of an XIP example into a `.bin` placed in `sdk/baremetal/build/` (for the flash panel's "File…" picker) |

## Which one should I use? (quick lookup)
| What you want | How to do it |
|---|---|
| Run Linux | Mode = **Linux** → ▶ |
| Run a small bare-metal program to check something | Mode = **Baremetal** → pick program → ▶ |
| Boot from flash (preloaded image) | Mode = **QSPI Copy Boot** (copy to DRAM) or **QSPI XIP Boot** (run in place) → ▶ |
| Just flash / read flash | Check JTAG Debug → ▶ → connect OpenOCD → "▶ QSPI flash advanced" rows 3/4 |
| **After changing flash, make the XIP program run the new one** | See "XIP Update→Run" below (row 5); needs I-cache flush |
| **After changing flash, copy to DRAM and restart** | "JTAG Copy Boot" mode + row 6 (ndmreset soft reset) |

> **XIP vs copy-to-DRAM**: XIP = the program stays in flash and fetches instructions in place (linked at `0xA0000000`); copy-to-DRAM = the bootloader moves the
> program into DRAM before running (linked at `0x80000000`). The two have **different link addresses** — don't mix them up.

## Toolbar
```
[▶Start][■Stop][Ctrl-C][Clear]  Mode:[Linux/Bare metal/QSPI copy boot/QSPI XIP boot/JTAG copy boot/QSPI controller self-test]  Select:[…]  ☐Virtual disk  ☐JTAG debug  ☐Record waveform Cycles[…] Depth:[…] [📊View waveform]
```
- **Mode = Linux**: pick the hvc0 / ttyUL0 image, boot to `~ #`.
  - **Virtual disk** (checked by default): mounts `disk.hex`, the program shows up under `/opt` (works with `sdk/linux/mkdisk.sh`).
  - **Running Aivado accelerator operators**: the GUI has no dedicated operator button — set Mode to **Linux**, pick **hvc0**, check "**Virtual disk**",
    click **▶ Start** → once at `~ #`, in the "Input" box type `acc_demo all` (runs all 10; measured 10/10 all PASS) or
    `acc_demo softmax --token 64 --head 1` (tune the size of a single operator). Prerequisite: `acc_demo` has been built into the virtual disk
    (`sdk/linux/mkdisk.sh acc_demo.c`). For end-to-end, see
    [../docs/accelerator-on-linux.md](../docs/accelerator-on-linux.md).
- **Mode = Baremetal**: pick a `.c` under `sdk/baremetal/examples/`, **build-and-run right now** (no OS, result in a few seconds).
- **Mode = QSPI Copy Boot**: pick a bare-metal program → after compiling, **load it into QSPI flash**; the hardware bootloader (`boot_mode=0`)
  copies it from flash to DRAM `0x80000000` and then releases the CPU (DRAM starts empty, proving it truly boots from flash).
- **Mode = QSPI XIP Boot**: pick an XIP program (name contains `xip`, linked at `0xA0000000`) → at CPU reset it fetches instructions in place
  from the flash window via the **`0xEB` quad-line (Quad I/O) XIP fetch**, without copying to RAM. Stack/data live in DRAM.
- **Mode = JTAG Copy Boot**: flash/DRAM start **empty**, `boot_mode=0` (after reset the bootloader copies from flash), JTAG is checked
  automatically. After the simulation starts, connect OpenOCD and use the debug panel's **row 6 "flash+ndmreset→copy to DRAM and run"**: over JTAG,
  flash the `.bin` linked at `0x80000000` into flash + issue a standard `ndmreset` system soft reset → the bootloader copies from the **just-flashed** flash to DRAM →
  CPU runs. This is the real-hardware flow of "**update** flash at runtime, then copy to DRAM and run" (corresponds to `jtag-flash-boot.sh`).
  `ndmreset` (`dmcontrol.ndmreset`) is a standard DM capability of real hardware, replacing the old simulation doorbell.
- **Mode = QSPI Controller Self-Test**: no program needed; drives the qspi_lite controller directly via SBA to read the JEDEC ID (EF 40 18) +
  write enable + page program + read-back check, result in a few seconds (= command line `+QSPITEST`).
- **JTAG Debug**: when checked, the simulation starts with `+JTAG`, and the OpenOCD panel below can connect (see below).
- **Record waveform**: when checked + pick depth/period → after the run, use "📊 View waveform" to open gtkwave and view the FST (GPIO/SPI pin timing, etc.).

## OpenOCD / JTAG Debug Panel (bottom of window)
After checking "JTAG Debug" and starting the simulation, click "Connect OpenOCD" to launch openocd and connect to the simulation's JTAG (examine passes,
gdb server comes up at :3333). **By default only the two commonly used top rows are shown** (connect + core debug); all flash operations
are tucked into the collapsed "**▶ QSPI flash advanced**", click once to expand (click again to collapse), keeping the interface clean normally.

- **Row 1 (memory/peripherals, does not halt the core)**: command input box + memory address box + read/write — goes through SBA (`sba_read`/`sba_write`),
  can read/write the entire memory map (DRAM/uart/gpio/…) without interrupting the CPU.
- **Row 2 (core debug)**: `Halt` · `Resume` · `Step` (PC +4) · `Registers` (print x0..x31+pc) ·
  `Breakpoint@<addr> Set breakpoint` (write ebreak as software breakpoint) · `Start GDB` (open a new terminal running `gdb-multiarch` connecting to :3333).

After opening "**▶ QSPI flash advanced**", the following 4 rows appear (no need to look when not operating flash):
- **Row 3 (QSPI flash, jtagspi bypass)**: `Probe flash` (read JEDEC ID, identify model) ·
  `File[…]@offset` + `Flash` (`flash write_bank qspi0`, program by bank name + intra-bank offset) · `Verify` (`flash verify_bank`) ·
  `Read[N] bytes` + `Read back` (`flash read_bank`). `.bin`/`.hex`/`.elf` can all be flashed.
  > ⚠️ **"@offset" is the offset within the flash chip, not a CPU-mapped address**: for an XIP program fill in `0x0` (chip start), **do not fill in
  > the link address `0xA0000000`** — that is the mapped address the CPU sees at instruction fetch; putting it in the offset reports `out of range / no flash bank`.
  > The GUI already intercepts and warns on offsets ≥0x10000000. Using `flash write_bank` (not `write_image`) means it ignores the file's
  > link address, so the `.elf` segment addresses 0x8/0xA don't matter; both link 0x80000000 (copy) and 0xA0000000 (XIP) can be flashed.
- **Row 4 (flash direct read/write)**: `Read JEDEC ID` (one click, → EF 40 18) · `Address[…] Read[N] bytes [Read flash]` ·
  `Write@[…] Data[DE AD BE EF] [Write flash]`. **You only fill in address/data**; the GUI automatically drives the qspi_lite
  controller via SBA (write CMD/ADDR/LEN/CTRL, poll done, read back), no need to touch register details. Under the hood are the cfg's
  `qflash_id`/`qflash_read`/`qflash_write` procedures (via `sba_read`/`sba_write`, i.e. the same SBA path as mdw/mww).
- **Row 5 (XIP Update→Run)**: for use when the program **has already run in XIP and you then [update] flash**. XIP instruction fetch enters the I-cache,
  so after changing flash, a direct resume will hit the **old cache** and run old instructions; therefore you must first `fence.i` to flush the cache, then resume.
  > ⚠️ **Only use this row on a simulation started in "QSPI XIP Boot" mode** — it runs the XIP program from a clean reset state. **Do not click it in Linux/baremetal
  > mode**: at that point the CPU is in kernel mode (with the MMU on) and gets `halt`ed mid-flight; after resuming to bare-metal `0xA0000000`, `csrw mie`
  > has no M privilege / the address gets scrambled by page-table translation / the bare-metal stack `0x82000000` collides with Linux memory → **it just runs off the rails**. This is not a bug; it's that
  > "taking over a running Linux to run a bare-metal program" as a combination is inherently invalid (the equivalent real-hardware `reset halt` is the only clean starting point).
  - `Update flash+flush cache+run (XIP)`: one click — `halt` → `flash write_bank qspi0` flash → a DRAM stub runs `fence.i`
    to flush the I-cache → `resume 0xA0000000`, fetching **new** instructions from flash.
  - `Erase sector@[…]`: erase one 4KB sector via a qspi_lite software command (`WREN`+`SE 0x20`, cfg's `qflash_erase`).
    Real NOR flash must be erased before writing; combined with row 4's "Write flash" this is a "software-command erase+write".
  - `Flush I-cache+run XIP`: when flash has already been changed by some other means, just flush the I-cache (`fence.i`) and resume to the XIP entry, without flashing.

  **How to configure "Update flash+flush cache+run (XIP)" (follow along):**
  1. **Build the `.bin`**: the XIP program must be **linked at `0xA0000000`** (a normal `0x80000000` bare-metal program won't do — that is for
     row 6's "copy to DRAM"). Build with the one-shot script (automatically places it in `sdk/baremetal/build/`):
     ```bash
     ./sdk/baremetal/build_xip_bin.sh xip_helloworld   # without a name defaults to xip_helloworld; a wrong name lists the available examples
     # -> generates sdk/baremetal/build/xip_helloworld.bin
     ```
     > The `.bin` is right in **`sdk/baremetal/build/`** — don't go looking in `/tmp` or the project root. To write your own program, put the `.c` in
     > `sdk/baremetal/examples/` (name containing `xip`), then `build_xip_bin.sh your_program`.
  2. **Start the simulation**: at the top, set "Mode" to **QSPI XIP Boot** + check **JTAG Debug** → ▶.
  3. **Connect + fill in the boxes**: click "Connect OpenOCD" (wait for "[Ready]") → open "▶ QSPI flash advanced" → in **row 3**
     pick your `.bin` in "File…" (the browse box **opens `sdk/baremetal/build/` by default**), and fill in "@" offset as **`0x0`**.
     - ⚠️ "@" is the **offset within the flash chip** (0x0=chip start), **not the link address `0xA0000000`**. Filling in 0xA0000000 will
       be intercepted and warned by the GUI. The file/offset come from **row 3**'s boxes, not row 5.
  4. **One click**: click "Update flash+flush cache+run (XIP)". The UART then shows the **new** program's output.

  > Mechanism: this core's DM has `progbufsize=0`, so OpenOCD cannot directly command the core to execute `fence.i`; therefore a stub is placed at
  > DRAM `0x80001000` (`fence.i; lui t0,0xa0000; jr t0`), and PC is pointed there before resume, letting the **CPU itself** run `fence.i` once and then jump to XIP.
  > For the one-shot script comparison, see [`tools/openocd/flash-update-icache-test.sh`](../tools/openocd/flash-update-icache-test.sh).
- **Row 6 (JTAG Copy Boot)**: `flash+ndmreset→copy to DRAM and run` — after **updating** flash, make the program **copy to DRAM** and run
  (not XIP in place). Use row 3's "File@offset" to pick the `.bin` linked at `0x80000000` → `flash write_bank qspi0` flash →
  `ndm_reset` (standard `dmcontrol.ndmreset` system soft reset) → the hardware bootloader copies 4KB from the **just-flashed** flash to DRAM
  `0x80000000` → CPU runs.
  > **ndmreset is not a doorbell**: it is a standard capability of the RISC-V Debug Spec (real-hardware DM has it, occupies no I/O, relies on no magic address),
  > replacing the old simulation doorbell (writing a magic value to `0x80FFFFF0` to make the tb assert reset — that is merely testbench code, nonexistent on real hardware).
  > ⚠️ **Prerequisite**: the simulation must be started in the top's "**JTAG Copy Boot**" mode (`boot_mode=0`), so that after reset the bootloader copies from flash;
  > in other modes (Linux/XIP/normal copy) `boot_mode=1`, and after a soft reset the bootloader does not copy flash, so the button has no effect.
  > Difference: **XIP** = the program stays in flash and runs in place (use row 5); **copy to DRAM** = the bootloader moves it into DRAM before running (use this row).

These buttons call the `dbg_*` TCL procedures wrapped in [`tools/openocd/aivado.cfg`](../tools/openocd/aivado.cfg) via telnet:4444,
going through exactly the same DMI path as the command line / GDB. For the full description, see
[`tools/openocd/README.md`](../tools/openocd/README.md). Requires `openocd` (0.12+) installed; the GDB button also needs
`gdb-multiarch`.

> Buttons/text use plain Chinese (no emoji) — WSLg's default font has no emoji glyphs and would render as boxes "□".

**After clicking Connect:** first wait for "[Ready]" to appear below (examine complete) before operating; before that the controls are grayed out. Examine is fast
(measured ~0.1 s to complete), and normally it's "[Ready]" almost instantly.

**Can't connect / commands unresponsive** — almost always **a leftover openocd holding the simulation's JTAG connection slot** (one simulation at one moment
accepts only one openocd). The log will have `Bad file descriptor`. Fix: in the terminal
```bash
pkill -9 openocd
```
clear the leftover then click "Connect OpenOCD". (The JTAG bridge already supports reconnection, but if the simulation binary is stale, you need `cd tb/tb_soc && ./build.sh` to rebuild.)

## Implementation notes
- Backend stdout = the bytes deserialized from the real UART serial line, displayed after **incremental UTF-8 decoding** (Chinese isn't split into garbage)
  + **`\r` stripping** (no tofu boxes at line ends) + **ANSI escape stripping** (`ls` color codes don't clutter the screen).
- The window title uses pure ASCII (the WSLg window manager font has no Chinese glyphs, so a Chinese title would turn into boxes).
- WSLg occasionally opens the window off-screen: `xdotool search --name Aivado windowmove 60 60` can pull it back.

> Early on there was also `biriscv_console.py` (interfacing with the deleted SystemC `tb_top`), removed along with the old tb.
