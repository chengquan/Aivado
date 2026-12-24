
# Aivado Accelerator — Running and Debugging on Linux (acc_demo)

This document is about taking the Aivado AI accelerator's operators from bare-metal co-simulation into a **booted Aivado Linux**, driving the real accelerator hardware to completion as a **genuine user process**. It covers: how to run it, how to debug it, how memory/cache are made coherent, and the kernel changes you need to add when reproducing from scratch.

> ★2026-07-06 Windowed adaptation: the accelerator now uses "one CSR window per operator" (base = `0x96000000 + win*0x40000`,
> in the library layout window 0=conv/1=convint8/2=elem/3=matrix). After this change, acc_demo's old "single-CSB global offset"
> addressing is broken (writes are dropped by window 0, reads hang). It is now fixed: the kernel driver's CSR mmap goes **4KB→2MB**
> (covering 8 windows), `acc_operator.h` provides `ACC_WIN_*` window macros, and all acc_demo operators are switched to
> `(win<<16)|local-offset` addressing.
> **After rebuilding the kernel image**, tested (2026-07-07): `elementwise` (window 2) / `softmax` (window 3) / `conv` (window 0)
> — all three windowed operators PASS. Running the new acc_demo on the old image fails at mmap (the driver still has the 4KB cap);
> you must run `make -C build-os kernel image`.
>
> ⚠ `cfg` (the CFG configuration state machine, AuxReg global idx 64~127) — its **hardware was removed from the windowed SoC along with the operator split**
> (every shell's cfg_* is tied to 0). This feature has no hardware to address currently and is expected to time out (a read outside the CSB map returns 0, and no longer hangs).
> So the usable operators = 9 (softmax/layernorm/elementwise/chpool/filter/mvm/mvmtrp/conv/convres).
> The historical "10/10 all PASS" is a conclusion from the master version (single CSB) era. (The CSR window is now configurable; the single-CSB conclusion is master-version-era.)

---

## 0. The whole picture in one glance

```
acc_demo (Linux user process)
  └─ open("/dev/aivado_operator")           ← device node created by the accelerator misc driver
       ├─ mmap CSR  @0x96000000          ← configure operator parameters, start/stop, poll done
       ├─ mmap DMA pool @0x84000000(4MB) ← holds inputs/weights/outputs, read and written by the accelerator DMA
       └─ ioctl(YACC_GET_DMA_PHYS)        ← get the DMA physical base address, write it into the accelerator DMA registers
  For each operator: build inputs + software golden → configure CSR → run HW → read back → compare → print PASS/FAIL
```

The role of each of the three layers involved:
- **User-space app**: `sdk/linux/examples/acc_demo.c` + `sdk/linux/acc_operator.h` (no operator logic, only orchestrates data + CSR)
- **Kernel driver**: `drivers/misc/aivado_operator.c` (thin driver: opens the CSR/MMIO/DMA windows + reports the DMA physical address; the source is archived at `build-os/kernel-patches/aivado_operator.c`)
- **Hardware**: `src/operator/` operator RTL + `src/soc` hangs it on PERIPH6/7 + the DMA master port shares DRAM

---

## 1. How to run (fastest path: virtual disk, no kernel rebuild)

acc_demo can already be compiled into the **virtual disk** (decompressed to `/opt` at boot); changing the program only rebuilds the disk (~a few seconds), without touching the kernel.

```bash
# 1) Build acc_demo into the virtual disk (build only it; -lm because it uses expf/sqrtf)
cd sdk/linux
./mkdisk.sh acc_demo.c          # produces tb/tb_soc/disk.hex

# 2) Start the simulation with the virtual disk + feed it a command file
cd ../../tb/tb_soc
printf ' ls -l /dev/aivado_operator\n acc_demo all\n' > /tmp/cmds.txt   # leading space on each line so the first character is not swallowed
DISK=$PWD/disk.hex INPUT=/tmp/cmds.txt INPUT_DELAY=720000000 MAX_CYCLES=2000000000 ./run.sh
```

- **`INPUT_DELAY` is a hard gate** (`tb_soc.v`: commands are fed only when `cyc >= input_delay`). On the current image the shell appears at about **cyc 400M**; set it to 720M to leave margin (before the gate opens, the shell spins idle). Full-RTL simulation of boot-to-shell ≈ **1.5–2.5 hours** (72MB DRAM, 8-thread Verilator); if you're in a hurry, use the GUI interactively instead.
- After the gate opens it automatically runs `ls -l /dev/aivado_operator` (you should see `crw------- 10,63 /dev/aivado_operator`) + `acc_demo all` (each of the 9 usable operators PASS/FAIL in turn; cfg is skipped automatically, see the top of this document).

### GUI way to run (interactive, no need to guess command cycles)

GUI (`gui/biriscv_soc_console.py`) → set **mode to Linux**, select **hvc0**, **check "virtual disk"**, click **▶ Start Linux** → wait for `~ #` → type in the "input" box:

```sh
ls /opt                              # confirm acc_demo is there
acc_demo                             # no arguments → lists operators + adjustable dimensions + defaults
acc_demo all                         # run all 9 available operators (default sizes; cfg is skipped automatically)
acc_demo softmax --token 64 --head 1 # run a single operator, sizes set on the command line
acc_demo layernorm --token 250 --chin 32
acc_demo conv --chin 16 --chout 8 --win 4 --hin 4 --kx 2 --ky 2
```

> The GUI has no dedicated "operator button" — just type `acc_demo <op> [--dim val]` directly in the input box; it is sent over the real serial line (about 15 chars/sec, echo comes back normally a second or two after Enter).

---

## 2. Command-line-tunable dimensions

`acc_demo <op> [--dim val ...]`. 8 operators have tunable dimensions; filter/cfg dimensions are locked (the internal tables / task counts are budgeted for specific values; cfg hardware is removed, only the table entries remain). The HW fixed parameters (Tout=8, Tin=16, AXI burst=32, FP16, Tb=1) are not tunable.

| Operator | Default dimensions | Tunable dimensions |
|---|---|---|
| elementwise | `--win 64 --chin 64 --mode 0` | win/chin/mode(0 add 1 sub 2 mul) |
| chpool | `--win 250 --chin 32` | win/chin |
| mvm | `--token 16 --wout 8` | token/wout |
| mvmtrp | `--token 16 --wi 8` | token/wi |
| conv | `--chin 16 --chout 8 --win 4 --hin 4 --kx 2 --ky 2 --sx 1 --sy 1 --px 0 --py 0` | all |
| convres | same as conv | all |
| softmax | `--token 64 --head 1` | token/head |
| layernorm | `--token 250 --chin 32` | token/chin |
| filter | `--num 10000 --tap 167` (locked) | default only |
| cfg | `--num 10000 --tap 167` (locked) | default only |

The 4MB DMA pool is split into four 1MB regions (R0 input A / R1 input B or weights / R2 output / R3 index or cfg). `dma_fit()` checks before each operator that it does not exceed 1MB; at default dimensions the peak usage is about 23KB (filter), far from the ceiling.

---

## 3. How memory and cache are made coherent (critical)

The accelerator DMA uses **absolute physical addresses** (no IOMMU). The DMA pool must be placed **after the kernel RAM** and be **non-cacheable to the CPU**, otherwise the input the CPU writes gets stuck in the dcache and the accelerator reads stale data from DRAM → all FAIL.

### Memory map (physical addresses)

```
0x80000000 ┬ kernel RAM (dts memory reg = 64MB)
           │   SBI+kernel+initramfs ~10.6MB
0x83000000 ┼ DTB (SBI places it here, ~1KB)
0x82000000 ┼ virtual disk 4MB (0x82000000→0x82400000; inside kernel RAM, read out by an early mmap in /init)
0x84000000 ┼ DMA pool 4MB (accelerator, = after the 64MB of kernel RAM)
0x84400000 ┴
Simulation tb DRAM (axi4_ram.v MEM_SIZE) = 72MB, covers up to 0x84800000
```

### The cache pitfall and its fix (must read)

The biRISC-V core **decides whether to cache based only on the physical address range, ignoring page-table attributes** (`biriscv_mmu.v`). The range is determined by `MEM_CACHE_ADDR_MIN/MAX`:

- **Before the fix** `MAX=0x8fffffff`: the DMA pool at 0x84000000 is inside the range → unconditionally cached → the driver's `pgprot_noncached` becomes a no-op → the input the CPU writes stays in the dcache, the accelerator reads the stale DRAM value → **all 10 operators FAIL** (master-version 10-operator era).
- **After the fix** `MAX=0x83ffffff` (this project has already changed `src/top/riscv_top.v` + `src/core/riscv_core.v`): the cache only covers the 64MB kernel RAM, the DMA pool falls outside → **non-cacheable** → CPU writes go straight to DRAM, the accelerator sees them immediately → **all 10 operators PASS** (master-version era; now with cfg removed, 9 items are usable). Not a single line of the app was changed.

> Why not just carry over bare-metal's `csrw 0x3a0` flush: that is an M-mode CSR, and executing it from Linux user space (U-mode) or kernel space (S-mode) triggers an illegal-instruction (`biriscv_csr.v`'s priv check `current_priv < 3`). Bare metal can use it because it runs in M-mode + the tb loads data directly, bypassing the cache. So on the Linux side, "make the DMA pool non-cacheable" is the correct solution.

Bare-metal co-simulation (`tb/tb_soc_<op>/`) is not affected by this: the tb uses `$readmem` to load data directly into RAM (bypassing cache) + each `_hs.c` explicitly calls `dcache_flush()`, so bare metal always PASSes.

---

## 4. Debugging (JTAG / OpenOCD)

Check "JTAG debug" in the GUI, start the simulation → click "Connect OpenOCD" below, and after examine passes:

- **Inspect DMA pool memory**: fill the memory box with `0x84000000` (R0 input) / `0x84200000` (R2 output) → click "Read" (via SBA, without pausing the core). You can compare before and after acc_demo runs an operator, to verify that the input the CPU wrote really made it into DRAM and the output the HW wrote is in DRAM.
- **Inspect CSR**: fill the memory box with `0x96000000` to read the accelerator control/status registers segment by segment.
- **Breakpoint/single-step**: set a breakpoint at an acc_demo user-space address, single-step through the data-preparation / comparison logic.
- See the JTAG section of [[user-guide.md]] and [[../tools/openocd/README.md]] for details.

> Note on cache: the DMA pool is now non-cacheable, so SBA reading DRAM directly over AXI is consistent with what the CPU sees; if you read kernel RAM (0x80000000~0x83ffffff, the cached region) it may be out of sync with the dcache.

---

## 5. Kernel change points to add when reproducing from scratch (source not checked in, only the changes)

The entire Linux 5.4 / busybox source **is not put into the project** (too large); only the **project-specific change points** are archived. The key Linux-accelerator-related changes:

| Change | Where | Nature |
|---|---|---|
| **Accelerator driver `aivado_operator.c`** | `build-os/kernel-patches/aivado_operator.c` (archived) | New misc driver. `_kernel54.sh` automatically `cp`s it into `drivers/misc/` + appends `obj-y += aivado_operator.o` (idempotent) |
| **init mounts devtmpfs** | the init here-doc in `build-os/_kernel54.sh` | `mount -t devtmpfs none /dev` → the `/dev/aivado_operator` node appears automatically (otherwise open fails) |
| **Kernel cache boundary** | `src/top/riscv_top.v` + `src/core/riscv_core.v` | `MEM_CACHE_ADDR_MAX = 0x83ffffff` (DMA pool non-cacheable) |
| **DEVTMPFS config** | `scripts/config` in `_kernel54.sh` | `--enable CONFIG_DEVTMPFS + CONFIG_DEVTMPFS_MOUNT` (double insurance) |
| **dts kernel RAM = 64MB** | `build-os/dts/config32_hvc0.dts` | `memory reg = <0x80000000 0x4000000>`, so the DMA pool can be after 0x84000000 |

To reproduce, just run the `build-os` flow following [[../REPRODUCE.md]]; the above changes are **applied fully automatically** (the driver is cp'd + compiled in by the script). The Linux/busybox trees in the source area (`~/rvlinux`) are clean upstream + these changes, not checked in.

---

## 6. Related files

| File | Purpose |
|---|---|
| `sdk/linux/examples/acc_demo.c` | Unified app, operator table of 10 items (cfg removed, 9 usable), command-line-tunable dimensions |
| `sdk/linux/acc_operator.h` | yacc_open (mmap 4MB CSR = 16 windows) + points the `<OP>_WR` / `_RD` / `_START` / `_DONE` of `acc_csr.h` at the mmap + dma_virt + float↔half |
| `build-os/kernel-patches/aivado_operator.c` | Accelerator kernel driver (archived source) |
| `tb/tb_soc_<op>/` | Per-operator bare-metal co-simulation (seconds-scale, all PASS) |
| `docs/operator-<op>.md` | Detailed CSR configuration for each operator |
| `sdk/linux/mkdisk.sh` | Compile the app into the virtual disk |
