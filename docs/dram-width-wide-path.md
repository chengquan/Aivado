# Configurable DRAM Data Width, Four Tiers (32/64/128/256) — Accelerator's Own Wide Path (Unified)

> Goal: make the off-chip DRAM data width **configurable as 32 / 64 / 128 / 256**, with GUI and RTL in full correspondence.
> Constraint (nailed down by the user): **do not contaminate the RISC-V core side** (fetch/load-store/jtag toward the outside stays 32-bit);
> **the accelerator takes its own separate wide path, connecting directly and widely to DRAM**.
>
> ## ★2026-07-01 Architecture Unification (important, this document has been rewritten to reflect the unified design)
> The user made the call: **"No matter what DRAM_DW is, do it my way — physically delete the old 32-tier path entirely."**
> Before this it was a **dual path**: when DRAM_DW==32 it went through the old `u_dma_downsizer` (128→32) into the 32-bit `axi4_arb` (a zero-regression path);
> only when DRAM_DW>32 did it take the accelerator's own wide path. Now **the DRAM_DW==32 old path is deleted, and all DRAM_DW values (including 32) go uniformly through the wide path**.
> - Deleted RTL generate branches: `g_dma32` in the accelerator top (at the time `yokatta_acc_wrapper.v`, now flattened into `aivado_acc_flat.v`), `g_acc_on_arb` in `soc.v`,
>   `g_dram32` in `biriscv_soc.v`; the module `u_dma_downsizer` **no longer exists at all**.
> - `axi4_arb` goes from 4→1 down to logically **3→1** (jtag debug / cpu_d / cpu_i; the accelerator is bypassed and no longer enters the arb).
> - The generic AXI IP is now centralized in `src/operator/common/axi/` (`axi_width_resizer.v` etc.).

---

## 1. Top-Level Parameters and Datapath (Unified Wide Path)

The single top-level parameter: `biriscv_soc #(.DRAM_DW = 32)`. It propagates all the way down:
```
biriscv_soc #(.DRAM_DW) → soc #(.DRAM_DW) → aivado_acc_flat #(.DMA_DW(DRAM_DW))   // flattened top level
```

**All DRAM_DW values (32/64/128/256) take the same structure**:
```
jtag debug   ┐
I$ fetch     ┼→ axi4_arb(32, 3→1) ─32─→ [CPU upsizer 32→DRAM_DW] ─┐ in0
D$ load-store┘   (u_cpu_upsizer = axi_width_resizer S_DW32→M_DW DRAM_DW)│
boot ───────────────────(orig mux into arb)──────────────────────────│ DRAM_DW
                                                    [wide 2→1 arb] ─┤→ mem_*(DRAM_DW)
accelerator: op 128/256→per-op resizer→128                          │      ↓
   → [final resizer 128→DRAM_DW] (u_dma_wide, inside flattened top)─DRAM_DW─wide path─┘  axi4_ram_wide
                                              (bypass 32-bit arb)        (DATA_WIDTH=DRAM_DW)
```
- **The three CPU-side streams (jtag+I$+D$) plus boot** merge in the 32-bit `axi4_arb` (now 3→1) → one 32-bit stream; **not a single wire of the core is touched**.
- That 32-bit stream flows through the **CPU upsizer** `u_cpu_upsizer` (`axi_width_resizer` S_DW=32→M_DW=DRAM_DW) → wide arb in0.
- The **accelerator's** final-stage `u_dma_wide` (`axi_width_resizer` 128→DRAM_DW), a wide DMA port, pierces out through the three SoC layers → **`u_acc_rd_split`** (read-burst 4KB-boundary splitter, `g_dramwide`) → wide arb in1.
> **★2026-08 update**: the accelerator DMA **read** path now inserts `u_acc_rd_split` before the wide arb (splits reads that cross a 4KB page — AXI-illegal on real MIG). Also, in the GUI **DRAM is now a boundary *port*** (`mem_*` AXI master → board DDR4), not an internal card. Full updated node list: [`../gui/README_node_editor.md`](../gui/README_node_editor.md).
- The two paths merge in **`axi_arb_wide`** (`u_dram_arb`, DATA_WIDTH=DRAM_DW, 2→1) → wide DRAM.
- **DRAM_DW=32 special case**: the upsizer/downsizer are all 32↔32 (passthrough, 0 overhead), and `axi4_ram_wide` at DATA_WIDTH=32 (RATIO=1) behaves = the original `axi4_ram`. Structurally it still goes through the wide arb (2→1), with no more u_dma_downsizer.

---

## 2. RTL Files Involved

| File | Role (after unification) |
|---|---|
| `src/operator/common/axi/axi_width_resizer.v` | A single component covering **equal-width passthrough / downsize g_down / upsize g_up** (g_up was implemented long ago; the old "not implemented" comment is stale). It serves both as the accelerator downsizer (128→DRAM_DW) and the CPU upsizer (32→DRAM_DW). |
| `src/soc/axi_arb_wide.v` | A DATA_WIDTH-parameterized wide 2→1 arbiter (single outstanding + read-burst lock, preventing the R beats of the two masters from interleaving). **All DRAM_DW values use it**. |
| `tb/common/axi4_ram_wide.v` | A DATA_WIDTH-parameterized wide DRAM model. Internally it is still a 32-bit word array mem[] (backdoor golden unchanged); each wide beat = RATIO 32-bit words. |
| `src/operator/top/aivado_acc_flat.v` (flattened top level, original wrapper logic merged in) | The `DMA_DW` parameter; the final stage now has **only** `g_dmawide` (u_dma_wide, 128→DMA_DW). `g_dma32`/u_dma_downsizer **already deleted**. |
| `src/soc/soc.v` | The `DRAM_DW` parameter; the accelerator's wide DMA port pierces out **unconditionally** (`g_acc_wide`). The old `g_acc_on_arb` (into arb inport3) is **already deleted**, and arb inport3 is tied off. |
| `src/soc/biriscv_soc.v` | The `DRAM_DW` parameter; **unconditional** CPU upsizer + wide arb (`g_dramwide`). The old `g_dram32` (cpumem directly connected to mem) is **already deleted**. |

---

## 3. ⚠️ Side Effect of Deleting the Old Path: Scripts Must Keep `+define+DRAM_WIDE` Always On (the most important section here, stepped on many times)

After deleting `u_dma_downsizer`, **the old full-SoC tbs (`tb/tb_soc_*/tb_soc_*.v`) still contain debug probes that reference it**. These probes are gated by
`` `ifndef DRAM_WIDE `` — meaning **the whole point of `+define+DRAM_WIDE` is to "skip these old probes that reference the now-deleted u_dma_downsizer"**.
After unifying to the wide path, u_dma_downsizer does not exist in any tier, so:

### Rule: any script that **compiles the full SoC tb** must keep `+define+DRAM_WIDE` **always on**
Do not add it only when `DRAM_DW!=32` — otherwise **the default 32 tier will also hit the deleted u_dma_downsizer → compile error**
(`%Error: Can't find definition of 'u_dma_downsizer'`). Affected and already fixed:
- Repo `tb/tb_soc_*/build.sh`: `DRAM_DEF="+define+DRAM_WIDE"` (always on); when passing `DRAM_DW=N`, also add `+define+DRAM_DW=N`.
- Exported `run_sim.sh` (export template): `DRAM_DEF="+define+DRAM_WIDE"` always carried.
- Exported `run_mnist.sh` (export template): likewise always carried + `DRAM_DW="${DRAM_DW:-<GUI-chosen tier>}"` (the value chosen in the GUI DramNode as default).

### Exception: self-contained tb scripts **do not need** DRAM_WIDE
`run_convint8.sh` compiles the self-contained `tb_convint8` + `dram128` (fixed 128-bit, `DW=\`I8_AXI_DAT_WIDTH`),
**0 u_dma_downsizer probes, fully decoupled from the SoC's DRAM_DW** → it should not and does not need DRAM_DEF.

> **Criterion (judge any newly added export/sim script by this from now on)**:
> **Only scripts that "compile the full SoC RTL (biriscv_soc/soc + all peripherals)" need `+define+DRAM_WIDE` always on;**
> **self-contained tbs (instantiating the operator core + dram128 directly) do not.**

---

## 4. Verification Results (all run for real on Verilator, after the 2026-07-01 wide-path unification)

| Scenario | Result |
|---|---|
| Export a convint8+pool project, **default DRAM_DW=32** | pool + convint8 all **bit-exact PASS**; `DATA_WIDTH=32` confirmed |
| Export a convint8+pool project, **DRAM_DW=64** | pool + convint8 all **bit-exact PASS**; `DATA_WIDTH=64` confirmed (GUI-chosen 64 truly takes effect) |
| Project with matrix, **default 32**, run mvm (goes through the full SoC tb, which has dead probes) | **PASS** (0 large error) → proves that with DRAM_WIDE always on, the dead probes are skipped and it compiles and runs |
| **Prj project DRAM_DW=64 running MNIST (all-hardware convint8+POOL) N=3** | **7/2/1 all correct (3/3)**; `DATA_WIDTH=64` |
| (history) softmax four tiers / all 10 operators all tiers | all bit-exact (see the internal development records) |

---

## 5. Reproduction Commands

### Repo tb (default 32 / wide tiers)
```bash
cd tb/tb_soc_<op>
./build.sh verilator            # default DRAM_DW=32 (DRAM_WIDE always on) → build_vl/
./build_run_<op>.sh             # look for "result small error" / "PASS" and 0 large error
DRAM_DW=128 ./build.sh verilator && DRAM_DW=128 ./build_run_<op>.sh   # wide tier → build_vl_dw128/
```

### Exported project (GUI Prj)
```bash
cd Prj/<exported-project>
./run_sim.sh <op>               # default tier = the DRAM_DW chosen in the GUI
DRAM_DW=128 ./run_sim.sh <op>   # command-line override
./run_mnist.sh                  # convint8+pool project: all-hardware MNIST (default = the tier chosen in the GUI)
N=3 ./run_mnist.sh              # run only 3 images (fast)
./run_convint8.sh              # self-contained convint8 (unaffected by DRAM_DW)
```

---

## 6. ⚠️ Stale Binary Trap (be sure to remember)

After changing RTL, **you must `rm` the old `build_vl*/<bin>` and rebuild**, otherwise you may run the stale pre-change binary and falsely judge it as "passing".
Historically the first softmax @32 "PASS" was exactly a stale-binary misjudgment — the compile had actually failed at the time. Use an independent Mdir per DRAM_DW tier
(`build_vl_dw<N>`) to avoid overwriting each other. See the debug-traps section of `QSoC AXI crossbar status`.

---

## 7. Correspondence with the GUI (after unification)

GUI nodes (see `gui/README_node_editor.md`):
- **DRAM node**: a 32/64/128/256 dropdown (`dram_dw`) = this project's default tier, injected into each run script via `export()`'s `dram_dw`.
- **CPU upsizer node** `u_cpu_upsizer` (32→DRAM_DW), **accelerator wide DMA** `u_dma_wide` (128→DRAM_DW),
  **wide arbiter** `axi_arb_wide` (2→1, DRAM_DW): **present in all DRAM_DW tiers** (unified wide path).
  ★The width dropdown in these three nodes' dialogs **must include 32** (after unification the 32 tier also goes through the wide path); otherwise "the node shows 32 but a double-click lands on 128".
- **SoC arbiter node**: 3→1 (jtag debug / cpu_d / cpu_i), **accelerator inport already deleted** (accelerator bypasses the arb).
- **Check AXI (compile-check) button**: verifies that the wide-path nodes are complete, that DRAM_DW is consistent everywhere, plus an export-reachability self-check.
