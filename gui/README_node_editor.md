# Aivado —— Build an AI SoC by Dragging Blocks (Node Editor GUI)

Drag **standalone AXI operator** nodes → click "**Export Project**" → generate a **self-contained, independently compilable and simulatable** SoC project
(parameterized dual-crossbar top level + CPU base + per-operator tb). This is the GUI front-end for this project's
"**standalone AXI operators + crossbar assembly**" block-ization model (as distinct from the legacy QSoC007 trim-style socgen). Window title = **Aivado**.

> **★ Terminology** (same in the paper and in the code): the array is `Tin×Tout`; in the code `base_Tin` is the
> input parallelism and `Tout` the output parallelism, with `Tout ≤ Tin ≤ 2·Tout`. This node editor is the
> front-end of the paper's SoC generator (Section IV), of the design-space exploration (Section VI) and of
> project export. See a document that is not in this release for the full paper ↔ repo map.

**Each operator is configured independently, like configuring an IP in Vivado** (double-click an operator to pop up its config dialog):
- **Array Tout** (8/16/32) —— per-operator parallelism; the external M_AXI width = 16×Tout (128/256/512).
  **★ConvInt8 also exposes `base_Tin` (8/16/32/64)**: the array is Tin×Tout (constraint `Tout≤Tin≤2·Tout`). **64×32 (Tin=64, Tout=32) = the ratio-2 architectural max, VGG16 board-verified 2026-08** (needs the export to also emit the global `TIN_T64` tier — done, since conv_buf buffer widths read the global base_Tin; see `docs/CNN-64x32-array-exploration.md` §8).
  In mixed tiers (e.g. conv=16, the rest 8), the wide operator (256) is downsized to the 128 bus via an external `axi_width_resizer`. See
  [../docs/operator-scheduling-and-array-sizing.md](../docs/operator-scheduling-and-array-sizing.md) §10/§12.
- **On-chip cache capacity** —— data cache (total capacity + number of BRAMs), weight cache capacity (**16KB … 1MB** tiers), chosen per hardware SRAM resources. See §11 of the same doc. (**★1MB weight cache** lets a 64×32 deep layer keep multiple 147KB output-group weight blocks resident — needed for cross-image batching / weight-stationary.)
  (Conv/ConvInt8 have data + weight caches; Matrix has GEMM data + weight; Elem only has a Filter weight cache —— the core has no private data cache.
   ConvInt8 Tout is board-verified at Tout16 AND Tout32 — VGG16/ResNet20 are silicon byte-exact at Tout32 32×32 (2026-08-28); the old "experimental/Tout16-unverified" note is superseded.)
- **ResAdd residual** (Conv / ConvInt8 have it; Elem / Matrix don't), **trimmable sub-functions** (see below).
- **CSR window** (all operators have one) —— the address window for the operator's control registers (base = `0x96000000 + win*0x40000`,
  windows 0..15, selected by addr[21:18]). Each register file has its own window: the operator groups matrix (gemm 3 / softmax 6 / ln 7 / chpool 8)
  and elem (elem 2 / filter 9) and the fused convdw shell (conv 1 / dw 5) have **fixed** windows (`gui/ops_builtin.json` `gen.ctrl_ports`; their drop-down is locked).
  For single-window operators, default "**auto**" = fill the smallest free window in canvas order; explicitly choosing 0..15 = **fixed base**,
  no drift when operators are added/removed (e.g. keeping convint8 at window 1 even in a 3-operator project, so the driver binary is compatible across configurations).
  Three-way consistency is guaranteed by a single allocator: GUI display (the node's "control window / CSR base" row, the address-map popup, the preview,
  "Check AXI parameters") / top-level generation (`gen_acc_top.py --win`, the operator connects to the win-th slice of the control crossbar) /
  firmware (the export writes the project's own `acc_addr_map.h`; every driver takes its window from its `ACC_WIN_<register file>` and its
  register offsets from `<op>_csr.h`, so no source file is rewritten). Two operators choosing the same window (or a window an operator group owns) → the dialog
  immediately flags red + export is force-blocked; **empty windows** are filled by the generator with an AXI-Lite stub (write discarded, returns OKAY /
  read returns 0), so an errant access won't hang. The free-form netlist (File → export netlist) adds no stub; its DRC warns about those windows.
By default everything = original macro values → the exported project is bit-for-bit identical to the unconfigured case (zero regression).

## Files
- `acc_app.py` —— node editor main program (NodeGraphQt + PySide6): the main window, toolbar, canvas operations
  (add/remove nodes, lay out an example, drill into an operator). Since 2026-11-17 the rest lives in sibling modules,
  moved out verbatim (method bodies unchanged; the window gets them back as mixins):
  `acc_win_project.py` (unsaved-changes check, save / open `.quan`) · `acc_win_layout.py` (layout, overlap resolution) ·
  `acc_win_dialogs.py` (operator / AXI config dialogs, address map, register / import operators) ·
  `acc_win_checks.py` ("Check AXI Params") · `acc_win_export.py` (Export Project, free-form netlist) ·
  `acc_dse_dialog.py` (the DSE window) · `acc_theme.py` (colours, QSS, card-style nodes, title bar) ·
  `acc_common.py` (paths, built-in example table, shared constants). Everything is still reachable as `acc_app.<name>`.
- `acc_nodes.py` —— node definitions: 5 built-in operators (Conv / ConvInt8 / Elem / Matrix / Pool, uniformly built from
  `ops_builtin.json` via the `_make_custom_node` factory, no more hand-written node classes) + the full set of AXI interface nodes
  (control/data crossbar, per-op resizer `AxiResizerNode`, wrapper resizer `WrapperResizerNode`,
  `SocArbNode`) + DRAM + RISC-V base; each operator's trimmable sub-functions (`subfuncs`) +
  internal-architecture subgraph (`OP_INTERNALS`). Every AXI node has `port_dw(port)` reporting the bit width (for connection-constraint checking),
  xbar has `is_data_xbar`/`is_ctrl_xbar` markers (fan-in/fan-out limit = number of operators, dynamic).
- `export_project.py` —— the "Export Project" backend: export the current configuration into a self-contained project.
- `ops_builtin.json` —— **the single source of truth for the five built-in operators** (node/gen/export three sections; GUI node/generator/export all share this source).
- `custom_ops.py` / `custom_ops.json` —— the registry for "Register New Operator" (handles only newly added custom operators). Since 2026-11-24 `custom_ops.json` is a local, git-ignored file.
- `custom_ops.example.json` —— the params template mirroring the built-in conv / convint8 operators (for copy-and-modify only, **not loaded by the program**).
- `.venv/` —— self-contained virtual environment (NodeGraphQt 0.6.44 + PySide6), **does not depend on any external project**.
  If lost, rebuild with `python3 -m venv gui/.venv && gui/.venv/bin/pip install nodegraphqt PySide6`.

## Running
```bash
cd <repo-root>            # ★do not copy an absolute path: this used to hard-code one machine's home directory + the old repository name
# ⚠ 2026-09-18: the WSL/WSLg method below is OBSOLETE -- this GUI does not run on WSLg.
#   Current method = native Windows Python (see the dependencies section of ../REPRODUCE.md):
#     winget install Python.Python.3.12
#     pip install PySide6-Essentials NodeGraphQt "setuptools<81"
#     python aivado.py gui
#   Verified on native Windows on 2026-09-18: all modules import OK, MainWindow starts, the example canvas has 19 nodes.
gui/.venv/bin/python gui/acc_app.py        # (obsolete) the former WSLg method, DISPLAY=:0
```
By default it opens the **4-operator example** (conv + convint8 + elem + matrix; 5 built-in operators total, with pool added from "Add IP"). Smoke test in a headless environment (no window pops up):
```bash
QT_QPA_PLATFORM=offscreen gui/.venv/bin/python -c "
import sys; from PySide6 import QtWidgets
QtWidgets.QApplication.instance() or QtWidgets.QApplication([])
sys.path.insert(0,'gui'); import acc_app
w=acc_app.MainWindow(); w._load_example(['conv','convint8','elem','matrix'])
print('nodes:', [type(n).__name__ for n in w.graph.all_nodes()])"
```

## Model Correspondence (node ↔ RTL) —— the canvas faithfully reflects the real datapath
The GUI draws the **complete AXI datapath** (without omitting the bit-width conversion chain), and each node corresponds to a real RTL module:

> **★2026-08 update — the GUI top = the FPGA project's *second-level* top `biriscv_soc`** (CPU + operators + AXI interconnect + on-chip peripherals). The **board-level top** `zcu102_top_psonly` (Zynq PS block port / MMCM / physical pins) sits *outside* the GUI and is not drawn. Consequently: **DRAM is a boundary *port*** (the `mem_*` AXI-master bus of `biriscv_soc`, routed to the PS DDR4 through `S_AXI_HP0`), **not** an internal IP card; **UART/SPI/GPIO are integrated pins *on* the RiscvSoc node** (Vivado-MPSoC/PS-block style): UART is always exposed, SPI/GPIO follow the node's "Keep" checkboxes (unchecked = `+DISABLE_SPI/DISABLE_GPIO`).

| Node | RTL | Bit width / how many in, how many out |
|------|-----|------|
| biRISC-V SoC (base) | CPU + peripherals + boot + memory arbiter. Outgoing: config stream (→ control xbar), fetch cpu_i, load/store cpu_d, JTAG dbg, **accelerator-SRAM MMIO** (→ acc_sram). **Integrated MPSoC-style pins**: UART (always) + SPI/GPIO (per "Keep" checkbox). | all 32b |
| Control crossbar | `common_axi_lite_xbar_1ton` (addr[21:18] dispatches CPU → one CSR window per register file) | **1→N** (N_SLV = highest window + 1, at most 16), 32b |
| Conv / Elem / Matrix operators | `conv_shell` / `elem_group` / `matrix_group` (one S_AXI per CSR window + one M_AXI data) | M_AXI = 16×Tout (128/256) |
| **ConvInt8 operator** | `conv_shell` (true INT8, tight activation bandwidth) | M_AXI = **8×Tout** (Tout8→64/16→128/32→256) |
| **Width converter (unified)** | `axi_width_resizer` (same IP, distinguished by role: per-op u_rsz_k before arbitration / u_rsz_out after arbitration / dma final stage; all inside the flattened top level `aivado_acc_flat`) | S_DW → M_DW, all hand-tuned; mismatches caught by "Check AXI" as a backstop |
| Data crossbar | `axi_xbar_Nto1` (each operator → fixed-priority arbitration → 1 path) | **N→1** (N = number of operators), data width = **ACC_DW** (follows the Tout tier; the DATA_WIDTH drop-down only labels the canvas — the flat-top generator does not read it, checked 2026-11-24) |
| ~~**AXI downsizer BUS_DW→32** (only DRAM_DW=32, `u_dma_downsizer`/`g_dma32`)~~ | **removed** (after unifying to the wide path, all DRAM_DW go through the wide final stage below) | —— |
| **Accelerator wide final stage** | `axi_width_resizer u_dma_wide` (`g_dmawide` inside the flattened top level `aivado_acc_flat`, .S_DW(128).M_DW(DMA_DW)) | 128 → DRAM_DW |
| **SoC arbiter** | `axi4_arb` (in soc.v): CPU fetch/load-store + JTAG debug arbitration | **4→1**, 32b (inport: 0=JTAG dbg 1=cpu_d 2=cpu_i) |
| **CPU upsizer** | `axi_width_resizer u_cpu_upsizer` (`biriscv_soc.v` g_dramwide, .S_DW(32).M_DW(DRAM_DW)) | 32 → DRAM_DW |
| **Read 4KB splitter** | `axi_rd_4kb_split u_acc_rd_split` (`biriscv_soc.v` g_dramwide) — splits the accelerator's wide-DMA **read** bursts that cross a 4KB page boundary (AXI-illegal on real MIG) into aligned sub-bursts, stitches the R stream | 1→1, DRAM_DW (accelerator DMA read path) |
| **Wide arbiter** | `axi_arb_wide u_dram_arb` (`biriscv_soc.v` g_dramwide, .DATA_WIDTH(DRAM_DW)) | **2→1**, DRAM_DW (in0=CPU upsized, in1=accelerator wide DMA via rd-split) |
| **Accelerator on-chip SRAM** | `acc_sram256_mmio_ctrl_8mem u_acc_mmio` — 8-bank scratchpad for operator activations; CPU accesses via MMIO (tap output7), operators via the mem0..7 bank ports | MMIO 32b (AXI-Lite) / bank data 256b |
| Off-chip DRAM (**boundary port**) | `mem_*` AXI master of `biriscv_soc` → PS DDR4 via `S_AXI_HP0` (in `zcu102_top_psonly`, outside the GUI) | **DRAM_DW** (configurable 32/64/128/256) |

**Complete data flow**: `operator M_AXI → per-op resizer → data crossbar (N→1) → u_rsz_out resizer (→128) → u_dma_wide (128→DRAM_DW) → u_acc_rd_split (read 4KB split) → wide arb in1 → DRAM port`
(the above per-op resizer / u_rsz_out / u_dma_wide are all inside the flattened top level `aivado_acc_flat`);
CPU fetch/load-store merge through the 32b `axi4_arb`, then upsize to DRAM_DW, and then merge with the accelerator wide DMA at the wide arb. In **mixed tiers** (e.g. conv=16), only conv's per-op resizer is a 256→128 downsizer, the rest pass through.
After unifying to the wide path, **all DRAM_DW (including 32) share the same structure**; see the "DRAM width configurable" section below.

The **order** of operators on the canvas determines the control window number (the 0th → window 0/0x96000000, …), and the crossbar's `N_SLV`/`N_MST`
**auto-expand with the number of operators** (= number of operators, sharing the same source as the generator's `N=len(ops)`: 3 operators → 3to1, 5 operators → 5to1).
> **★Physical port expansion (2026-06-28)**: the crossbar no longer uses "one multi-port stacking N wires", but rather **actually draws N independent ports** per operator count N ——
> the control xbar outputs `S_AXI[0..N-1]` (each port labeled →winN), the data xbar inputs `M_AXI[0..N-1]` (each port labeled
> ←winN), **each operator connects to its own dedicated port, one port one wire**, corresponding one-to-one with the N master/slave physical interfaces of the crossbar in RTL.
> When adding/removing operators, the port count increases/decreases accordingly (adding an operator adds an empty port, removing an operator retracts the corresponding port). This way a 3→1 canvas is truly 3 in, 1 out.
Private on-chip SRAM: conv=mem0/1, convint8=mem6/7, elem=none, matrix=mem2/3/4/5 (via `sysmemctrl` 8-port MMIO).

### 🔒 Connection constraints + double-click to configure + compile-style checking
- **Wiring is constrained**: a bit-width mismatch (e.g. an operator's 256 directly connected to a bus's 128 port) keeps the link and warns (Check AXI reports it); exceeding the crossbar fan-in/fan-out limit (>N), or a second link on one crossbar port, → **connection refused + prompt**.
  This guarantees the canvas is always physically legal to wire and consistent with the generated RTL.
- **Double-click an AXI interface node** (resizer/crossbar/arb) → pop up a **config dialog**: the resizer's S_DW is selectable (64/128/256/512, only legal values listed);
  structural items such as the crossbar's N and the arb's 4 inports are shown read-only (automatic per operator count, not arbitrarily configurable). **Configurable but constrained** → GUI is always ≡ code.
- **Toolbar "🔧 Check AXI parameters"** (compile-style): one click traverses the whole canvas, verifying ① every wire's bit widths are equal ② crossbar fan-in/fan-out ≤ N
  ③ no dangling ports ④ resizer bit widths are legal. All pass = exportable; any problems = lists every error.

## 🧬 DRAM Width Configurable (DRAM_DW 32/64/128/256)
The top-level parameter **`DRAM_DW`** determines the AXI data width of the external DRAM, chosen in the GUI via a dropdown on the **off-chip DRAM node** (double-click the DRAM node to pop up its
config dialog, or edit inline in the properties panel). It **runs through**: `biriscv_soc #(.DRAM_DW)` → `soc #(.DRAM_DW)` →
`aivado_acc_flat #(.DMA_DW(DRAM_DW))` (flattened top level, instantiated directly in soc.v). **All DRAM_DW share the same wide tail chain**; at DRAM_DW=32 each resizer is pass-through / downsizing, bit-for-bit equivalent.
RTL is already implemented and simulation-verified; the GUI faithfully reflects the path:

- **`DRAM_DW=32` (default, zero-regression baseline)** —— **bit-for-bit equivalent** to the historical structure, now as a **special case of the unified wide path** (the standalone
  `u_dma_downsizer` → `axi4_arb` inport3 → `g_dram32` path has been removed). The accelerator still takes the wide bypass (per-op resizer → `u_rsz_out` → wide final stage),
  where at DRAM_DW=32 the final stage is a 128→32 downsizer and the CPU upsizer is 32→32 pass-through; the streams merge at the wide arbiter → 32b DRAM.
- **`DRAM_DW>32` (64/128/256, scheme ② accelerator wide path)** —— the accelerator takes a **wide bypass** around the 32b `axi4_arb`:
  - operator (128/256 native) → per-op resizer → 128 → `u_rsz_out` resizer (inside the flattened top level, →128) →
    **accelerator wide final stage** `axi_width_resizer` (`u_dma_wide`, `g_dmawide` inside the flattened top level `aivado_acc_flat`,
    .S_DW(128).M_DW(DMA_DW)) → DRAM_DW-wide accelerator DMA master, brought out of the SoC.
  - CPU side (jtag + I/D-cache all 32b) + boot are still merged into 1 path of 32b at the **original** 32b `axi4_arb`, then upsized to DRAM_DW via the
    **CPU upsizer** `axi_width_resizer` (`u_cpu_upsizer`, .S_DW(32).M_DW(DRAM_DW)).
  - the upsized CPU stream (DRAM_DW) and the accelerator wide DMA (DRAM_DW) merge at the **wide arbiter** `axi_arb_wide`
    (`u_dram_arb`, 2 inports: in0=CPU upsized, in1=accelerator wide DMA, .DATA_WIDTH(DRAM_DW)) → DRAM_DW-wide DRAM.
  - corresponds to `biriscv_soc.v`'s `generate ... else : g_dramwide` branch; the tb uses
    **`tb/common/axi4_ram_wide.v`** (`parameter DATA_WIDTH`, internally still a 32-bit word array, each wide beat = RATIO consecutive words).

**GUI nodes** (`acc_nodes.py`): after unifying to the wide path, `SocArbNode` / `DmaWideNode` (`u_dma_wide`) / `CpuUpsizerNode` (`u_cpu_upsizer`) /
`WideArbNode` (`axi_arb_wide`) appear in **all DRAM_DW tiers (including 32)**; at DRAM_DW=32 the upsizer / final stage are pass-through / downsizing, bit-for-bit equivalent to the legacy path.
**🔧 Check AXI parameters** verifies, per DRAM_DW, that the path components are complete + the three wide-path bit widths (WideArb/CpuUpsizer/DmaWide) are consistent with DRAM_DW.
"Open Example" includes a **★wide-path DRAM_DW=256 (scheme ②)** example that can be loaded directly.

> **Export note**: the export backend (`export_project.py`) has fully threaded DRAM_DW through —— the new IPs (`axi_arb_wide.v`/`axi4_ram_wide.v`)
> are copied out with the project, and the generated `run_sim.sh` supports `DRAM_DW=128 bash run_sim.sh <operator>` (default 32 takes the zero-regression path).
> Verified: all 4-operator exported projects @ DRAM_DW=128 run end-to-end (elementwise 0 large error).
> The RTL top-level `DRAM_DW` is injected by `run_sim.sh`'s `+define+DRAM_DW=N` (>32 adds `+define+DRAM_WIDE`), with each tier having its own `build_vl_dw<N>/`.

## 🧩 In-Block Sub-Function Trimming (second-level assembly, GUI checkbox-driven)
Some operators bundle **multiple sub-functions in one block**, which can be **checked to keep / unchecked to trim away** on the node:
- **Matrix**: `keep CHPool` / `keep LayerNorm` / `keep MVM/Trans` (Softmax is kept always-on for now, entangled with Conv's Argmax).
- **Elem**: `keep Filter` (the Elementwise core itself is mandatory).

By default all are checked (= current state, no trimming). **Unchecking one → that sub-function is not instantiated when exporting the project** (saves area), and **when double-clicking into the operator's internal
architecture subgraph, that block is not drawn either**. The mechanism = adding `+define+DISABLE_CHPOOL` etc. to verilator at export time
(the RTL in `matrix_group.v`/`elem_group.v` gates each member with `` `ifndef DISABLE_* `` and puts a `common_axi_lite_stub` on its window). See
a document that is not in this release.

> **Interaction overview**:
> - **Toolbar layout (2026-11-17)**: only what you click every time stays on the bar — `File ▾ · Add IP ▾ · View ▾ | Check AXI Params · Address Map · Export Project | Design Space Exploration | Fit View · Drill Into Op · Back to Top | language`. Everything else moved into the three menus, so the bar fits the default 1280 px window in both languages (it used to need 1772 px in English and silently folded the overflow, DSE and the language switch included, behind the chevron).
> - **"File ▾"** = New (Ctrl+N) / Open (Ctrl+O) / Open Example ▸ / Save (Ctrl+S) / Save As (Ctrl+Shift+S) / Export Project (Ctrl+E) / Export free-form netlist. The canvas project is a `.quan` file (like a Vivado `.xpr`, compatible with the old `.aivproj`); it is orthogonal to "Export Project" (which generates synthesizable RTL/tb). Save writes back to the file you opened or last saved to; the title bar shows its name.
> - **Unsaved changes are never dropped silently**: closing the window, New, Open, Open Example and DSE "Generate → Canvas" ask first (Save / Don't Save / Cancel). Switching the language rebuilds the window but carries the canvas over. "Unsaved" is judged from the canvas content (node types, positions, parameters, links), so a freshly opened canvas does not prompt.
> - **"Add IP ▾"** = place operator/interface nodes (renamed from the old "Add Operator", echoing the IP-ization direction); its last entry "Import Ops from JSON…" registers new IPs, which then show up in this same menu.
> - **"View ▾"** = Tidy Layout / Preview Config.
> - **Node parameters are like a Vivado IP block**: parameters are **not adjusted directly on the node** (registered as hidden properties) → they are changed only after **double-clicking the operator to pop up the config dialog**;
>   the node only read-only displays the **current config summary** + **interface summary** (`_io_summary` = `N in · M out · data width`, generated by `refresh_io_summary`).
> - **Double-click an operator** = pop up the operator config dialog (array Tout / data cache / weight cache / ResAdd / trimmable sub-functions).
> - **Double-click an AXI interface node** (resizer/crossbar/arb) = pop up the AXI config dialog (adjust bit width, constrained).
> - **View an operator's internal architecture subgraph**: select the operator → press **X** (or toolbar "🔍 Drill into operator (X)") to enter, press **Z** (or "⬆ Return to body (Z)") to exit.
> - **F key** (or toolbar "Fit view (F)") = all nodes shown just fully (with nodes selected: fit just those). A canvas is fitted automatically whenever it is loaded.
> - **🔧 Check AXI parameters** = compile-style check of the whole canvas's AXI parameters; **📦 Export Project** = generate a self-contained project.
> - Residual (ResAdd): Conv / ConvInt8 have it, Elem / Matrix don't.

## 📦 Export Project (full copy + categorized by function)
Toolbar "**Export Project**" → choose directory → calls `export_project.py`, exporting a **self-contained, independently compilable** folder:
```
export_<keys>/
├── README.md  run_sim.sh  rtl.f
├── rtl/interconnect/   flattened top level aivado_acc_flat (incl. dual crossbar + per-op/wrapper/dma resizer) + sysmemctrl
├── rtl/op_conv|op_convint8|op_elem|op_matrix/   one folder per operator (top-level shell + core/ + mcif/)
├── rtl/cpu_soc/   CPU + cache + SoC bus/peripherals (the CPU is RTL too)
├── rtl/shared_fp/  shared_misc/  defines/
├── mcu_sw/sdk/   baremetal driver + soc.h + scripts/make_hex.py
└── sim/   all tb simulation environments (tb_soc_<op>/ + self-contained tb_convint8/)
```
All acc RTL is **fully copied** (rtl.f collects everything), cross-operator dependencies (e.g. Matrix/Softmax using Conv's Argmax)
are naturally satisfied; the categorization is only physical placement. Command-line standalone use:
```bash
python3 gui/export_project.py --keys conv,convint8,elem,matrix --dest <dir>
```
After export, in the project: `bash run_sim.sh <function>` (see the README shipped with the exported project).

### ✅ The exported project can independently verify all operators (already tested)
In the 4-operator exported project all 11 functions PASS end-to-end (0 large error):
`conv` `convres` `convint8` `elementwise` `filter` `softmax` `chpool` `layernorm` `mvm` `mvmtrp`.
- They go through full SoC + bare-metal driver co-verification (CPU configures CSR → hardware computes → tb compares against golden); convint8 goes through a self-contained tb.
- **Export INCS fix (must read)**: the exported `run_sim.sh`'s verilator `-I` paths now **auto-`find`** all directories containing
  header files (operator defines are `*.vh`, CPU defines are `*_defs.v`). Early versions hardcoded and missed
  `op_convint8/core/` → when compiling the SoC function, `` `I8_DAT_DW `` was undefined and failed; now fixed at the root. If you use an old exported project,
  replace the `INCS=...` line in its `run_sim.sh` with the `find` version (see the latest template generated by `export_project.py`).

## 🧱 GUI↔RTL Hierarchy Correspondence (`gui_hier`, pure Python, **no yosys**)
The GUI canvas is the *authority* on hierarchy; the generated RTL is made to match it **1:1** (every top-level RTL instance ↔ exactly one GUI node). This is **hierarchy correspondence, not "flattening"**, and it is done by our own Python inliner/extractor — **yosys is never used**.

- **`gui/flatten/inline_soc.py`** — structurally inlines `biriscv_soc ← soc ← aivado_acc_flat` into a single flat `biriscv_soc` (resolves `ifdef` per the build defines; hoists declarations to kill Vivado's use-before-declare bus truncation).
- **`gui/flatten/extract_soc.py`** — the inverse: pulls the CPU base back out into one `RiscvSoc` sub-module (CPU core + debug + on-chip peripherals uart/spi/gpio/timer/qspi/intc + CSR fan-out tap/retime + boot qe/boot/xip), auto-computing the port boundary and directions.
- **`gui/flatten/gen_gui_hier.py`** — one call → two files: `biriscv_soc.v` (the second-level top; every instance ↔ a GUI node; DRAM is a boundary port) + `RiscvSoc.v` (= the GUI's RiscvSoc node). Drop-in replacement for the nested `biriscv_soc.v`+`soc.v`+`aivado_acc_flat*.v`.
- **Verified**: Vivado synthesis matches the nested design instance-for-instance (CNN: **DSP=1165 exact**, LUT diff <0.1%; `nested == gui_hier` equivalence holds).
- **Wired into export**: `export_project.py` emits `dest/gui_hier/` (the two files + README + a build tcl) so every generated project carries the GUI-matching hierarchy alongside the nested source.

## ⚡ Free-form Schematic Capture GUI→RTL (`⚡ Export Free-form Netlist`, **no yosys**)
Beyond RTL→GUI correspondence, the toolbar **`⚡ Export Free-form Netlist (GUI→RTL)`** does the *reverse*: the canvas **topology itself** (nodes + wires) drives RTL generation — *what you connect is what gets generated* (as opposed to "pick operators + fill a fixed template").

- **`gui/flatten/axi_iface.py`** — auto-infers AXI/AXI-Lite interfaces from any module's ports (groups by prefix + AXI-channel signal recognition), cracking the naming zoo (`s_/m_`, `in0_/out_`, `inport_/outport_`, vectored uppercase `S_/M_`): master/slave role, axi4/lite, data width, vectored bundle.
- **`gui/flatten/netlist_emit.py`** — graph description → structural Verilog: every edge expands into a bundle of AXI signals (canonical widths); a vectored crossbar port is a bundle wire whose slices connect per edge; side-band is auto-connected (clk/csb_clk→clk, rst_n→~rst, unconnected inputs tied to `'0`, unconnected outputs left open); boundary nodes → top-level ports.
- **`gui/flatten/node_rtl_bind.py`** — node↔module binding + reads the NodeGraphQt graph → design description; covers the whole accelerator datapath (operators, vectored crossbars with auto N and slice index, resizers, DRAM tail) + a DRC. The **RiscvSoc CPU base is treated as a fixed boundary** (like Vivado's PS block — you don't rewire its internals, because its memory subsystem has a boot/xip loop): the datapath's CPU-facing slave interfaces are emitted as clean **boundary input ports** (`cfg_/cpui_/cpud_/dbg_/srammmio_`) + the `mem_` DRAM master.
- **Verified in Vivado**: the DRAM-tail (4 real IPs) and the vectored data-crossbar both elaborate+synthesize from a graph; the full CNN datapath (13 instances) emits from the real canvas as ~1.2k lines of structural RTL with 0 escaped names, DRC clean except the genuinely-unused arb.inport3.
- **Honest scope**: this emits a clean *structural* netlist from topology; it does not reproduce `gen_acc_top`'s hand-tuned side-band glue (done-aggregation / model_sw / IRQ / CSR-intercept) bit-for-bit — the production path stays `gen_acc_top`. Elaborating with the *real* heavy operators needs their full source trees + defines (a build-harness matter, not the netlister).

## 🔬 DSE — Design Space Exploration (toolbar "📊 Design Space Exploration")
Given an NN model (JSON), the DSE panel finds the accelerator config that **minimizes latency subject to fitting the ZCU102 resource budget**, and identifies bottlenecks. It is the GUI front-end of `models/dse.py`.

- **Search space** (left panel): PE array `Tout` (8/16/32) × `base_Tin` (16/32/**64**) × on-chip buffer (64/128/256/**512KB/1MB**) × `DRAM_DW` (32/64/128/256) × reuse scheme (no-reuse / weight- / input- / both-stationary). **★2026-08: 64×32 (Tin=64, ratio-2 array max) + 512KB/1MB cache added — VGG16 board-verified. The weight-stationary reuse scheme is implemented as cross-image batching (VGG16 1.88×, byte-exact 8/8) — see `docs/CNN-64x32-array-exploration.md` §7/§8.**
- **▶ Run DSE** → per-layer optimum + unified-hardware best + **bottleneck** (which layer, and **dma-bound vs compute-bound**). Cost model = roofline `latency = max(compute_floor, dma_cycles)`, structurally derived from the RTL FSMs. The **hard constraint** `fits_zcu102` (LUT ≤ 85%×274K, array cost ∝ Tout²) is exactly why *32×32 INT8 fits (CNN) but 32×32 FP16 doesn't → transformers cap at 16×16*.
- **SoC clock — adjustable**: a MHz spinbox (default **100 MHz** = the real board clock) scales cyc→µs live; **not hardwired** (was 25 MHz).
- **MEASURED · board golden tile**: for the 6 board-verified models (VGG16/ResNet20/DeiT-S/ViT-S/GPT2/Qwen) the panel shows the **real measured latency** (authoritative, board golden, per the internal development records). ⚠ The analytic absolute µs is a rough estimate (**0.5×–3.7× off across models**, from unmodeled GELU/softmax/LN/CPU-glue and conv DMA pessimism) — use it for **relative comparison + bottleneck ID**, *not* absolute latency. Unknown models show analytic only. (We deliberately do **not** fudge a scale factor — there is no single factor that fits all models.)
  **★2026-08-31 correction — VGG16 measured is 8.23 ms/img (64×32 + 1MB cache, DBGCFG off), not the old 21.9 ms**: the old figure was inflated ~2.5× by a debug `[DBGCFG]` UART print that sat inside the accelerator-timed region (13 lines/img). Cross-image batching drops it further to 4.39 ms (1.88×). The other 5 models were audited and are clean. See `vgg-batching-latency-fix` / `docs/CNN-64x32-array-exploration.md` §7/§8.
- **⚙ Generate → Canvas**: builds the DSE-picked SoC (operators + interconnect + CPU) on the main canvas, then **offers to save it as a `.quan` canvas project** (optional — "Later" lets you inspect the canvas first, then `File ▾ → Save`). From there → "Export Project" for a buildable RTL/C project.

Closed loop: `model JSON → DSE → config → canvas (→ .quan) → Export Project → build → bit`. Headless one-liner: `python models/dse_to_build.py models/nets/<model>.json --generate <dest>`.

## ➕ Register New Operator (JSON registration, does not generate RTL) —— the recommended channel for batch-adding operators
Toolbar "**➕ Register New Operator**" (or directly hand-edit `gui/custom_ops.json`, faster for batches) → three places merge it at startup:
`gen_acc_top.py` (`--keys` recognizes the new operator), `acc_nodes.load_custom_nodes()` (dynamic node class),
`export_project` (export categorization). **Registers only, does not generate RTL** —— the operator core + `<Op>_acc` shell must already exist and satisfy the port
contract (standard S_AXI + M_AXI); copy the shell from `pool_shell.v`.

**A minimal registration (default tier, one per minute)**:
```json
"myop": { "mod": "myop_shell", "inst": "u_myop", "src_dir": "ops/myop" }
```
(`shell`/`out`/`mems` can be omitted and go through default inference: shell = `<src_dir>/<mod>.v` (file name = shell module name, `<key>_shell` by convention),
out = `op_<key>`, mems = []; explicit values take priority if written.)

**Two ways to add an operator** (both written into the same `gui/custom_ops.json`, register once and it takes effect permanently,
appearing automatically under "Add IP" next time the GUI is opened; the generator/export also recognize it automatically):
- **Hand-edit JSON + "📂 Import from JSON"**: write a JSON in custom_ops format (can contain multiple operators),
  click "Add IP ▾ → 📂 Import Ops from JSON…" and select it → validate + merge + register in one shot. **Recommended for batch-adding operators**, no need to fill out forms one by one.
- **"➕ Register New Operator" form**: fill in one operator field by field (suitable for a single, casual add).
The two are equivalent, both ultimately landing in `custom_ops.json`.

**★2026-07: JSON can also declare "GUI-tunable knobs"** (no longer only the default tier) —— if knobs are filled in, double-clicking a custom operator
pops up a config dialog, the same style as built-in operators (conv etc.). **Recommended params-style: list out all the real Verilog
module parameters of the operator's top**, each labeled with `role` (which kind of knob) + `tunable` (`true`=tunable with a dropdown / `"no"`=fixed):

```json
"myconv": {
  "mod": "myconv_shell", "inst": "u_myconv", "mems": [{"idx":6,"aw":12,"dw":128}],
  "src_dir": "ops/myconv", "shell": "ops/myconv/myconv_shell.v",
  "params": {
    "M_AXI_ID_WIDTH":        {"role":"fixed",     "tunable":"no", "default":4},
    "MYCONV_TOUT":           {"role":"tout",      "tunable":true, "choices":[8,16,32], "default":8},
    "MYCONV_TIN":            {"role":"tin",       "tunable":true, "choices":[8,16,32], "default":16},
    "M_AXI_DATA_WIDTH":      {"role":"axi_width", "tunable":"no", "default":128},
    "MYCONV_DAT_BUF_LOG2BITS":{"role":"dat_buf",  "tunable":true, "choices":[18,19,20,21,22], "default":20}
  }
}
```
`role` values: `tout`/`tin` (→ array Tout / base_Tin dropdown), `dat_buf`/`wt_buf` (→ cache capacity dropdown),
`dat_bram` (→ number of BRAMs), `wt_max_num` (→ Filter weight count), `axi_width` (M_AXI width, derived, not filled by hand),
`fixed` (architectural constant, recorded only, no knob). **The complete params mirror of the built-in conv / convint8 operators is in `gui/custom_ops.example.json`**
(copy and modify). There are also operator-level switches: `int8`/`res_add`/`has_done`/`subfuncs` (see the header comments of `custom_ops.py`).
The CSR window knob is automatically present for all operators (node base class).

> The old "flat field" style is also compatible (`tout_param`/`cache_spec`/… written directly, not wrapped in a params block); the two can be mixed,
> with explicit flat fields taking priority. The benefit of params-style is that **you can see at a glance which parameters the operator top has and which can be tuned**.

**How to bring along dependency files**: export uses `os.walk(src_dir)` to sweep the **entire** operator core directory (all `.v/.vh/.sv`),
no need to list files one by one; the shared directories under common/ (fp float library / mcif common memory access / misc / axi / 04_Perip) these **built-in shared directories are brought along automatically**. The only thing you need to worry about:
if the operator depends on a module **outside src_dir and not one of the above shared directories** (e.g. a utils directory of your own), `os.walk`
won't sweep it and will miss it → compile `can't find module`. In that case fill in **`common`** in the JSON listing those directories/files (relative paths under operator),
and export copies them into the operator's `core/common/`:
```json
"common": ["ops/myhelp", "common/misc/adder.v"]
```
(Verified: brand-new operator + cross-directory dependency, after filling in common the export gives verilator zero errors; without it, reports can't find module.)

**Boundaries of the registration channel**: private SRAM is limited to mem0~5 (or reused via conflict_keys; 6/7 belong to convint8);
operators that need a new mem port / verify=soc (requiring tb_soc_<op> + a bare-metal handshake driver) / an internal architecture subgraph (OP_INTERNALS)
exceed the registration channel's scope, and take the manual path below.

## Manually Add an Operator (complete path)
1. First make the operator a standalone AXI top level (standard S_AXI + M_AXI).
2. Register an entry in `gen_acc_top.py`'s `OP_LIBRARY` (mod/inst/mems).
3. Add a `_OpNodeBase` subclass in `acc_nodes.py` (op_key consistent with the library), add it to `BUILTIN_NODES`;
   add `subfuncs` if you want trimmable sub-functions, add an `OP_INTERNALS` entry if you want an internal architecture subgraph.
4. Register the operator source RTL directory in `export_project.py`'s `OP_DIRS` (used for export categorization).
5. Then you can drag it in the GUI; the two crossbar RTLs need not change a single line.
