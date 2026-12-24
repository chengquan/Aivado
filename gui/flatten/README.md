# `gui/flatten/` — GUI↔RTL Correspondence & Free-form Netlisting (pure Python, **no yosys**)

> _Part of **Aivado** — an open-source framework for rapid AI SoC generation & deployment. Repo ↔ paper map (sections, terms, numbers): a document that is not in this release._

Two directions, one goal: the GUI canvas and the generated RTL hierarchy are made to correspond. **yosys is never used** — everything here is our own source-level Verilog inlining / extraction / net-listing.

## RTL → GUI: hierarchy correspondence (`gui_hier`)
Make the generated RTL hierarchy match the canvas **1:1** (every top-level instance ↔ one GUI node).

| Module | Role |
|---|---|
| `inline_soc.py` | Structurally inline `biriscv_soc ← soc ← aivado_acc_flat` into one flat `biriscv_soc` (resolve `ifdef` per build defines; hoist declarations to kill Vivado use-before-declare bus truncation). |
| `extract_soc.py` | Inverse: extract the CPU base into one `RiscvSoc` sub-module (CPU core + debug + peripherals + CSR tap + boot), auto-computing port boundary & directions. |
| `gen_gui_hier.py` | One call → `biriscv_soc.v` (second-level top; DRAM = boundary port) + `RiscvSoc.v`. Drop-in for the nested `biriscv_soc.v`+`soc.v`+`aivado_acc_flat*.v`. |

**Verified**: Vivado synth matches the nested design instance-for-instance (CNN DSP=1165 exact; `nested == gui_hier`). `export_project.py` emits `dest/gui_hier/` for every generated project.

## GUI → RTL: free-form schematic capture
The canvas **topology** drives RTL — *what you connect is what gets generated*. Toolbar: **`⚡ Export Free-form Netlist (GUI→RTL)`**.

| Module | Role |
|---|---|
| `axi_iface.py` | Auto-infer AXI/AXI-Lite interfaces from any module's ports (prefix grouping + AXI-channel recognition): master/slave, axi4/lite, data width, vectored bundle. Cracks the naming zoo (`s_/m_`, `in0_/out_`, `inport_`, vectored `S_/M_`). |
| `netlist_emit.py` | Graph description → structural Verilog: each edge → a bundle of AXI signals; vectored crossbar ports → bundle wire + per-edge bit-slices; auto clk/rst + tie-off; boundary nodes → top ports. |
| `node_rtl_bind.py` | Node↔module binding + reads the NodeGraphQt graph → design description (operators, vectored crossbars, resizers, DRAM tail) + DRC. RiscvSoc = fixed boundary → CPU-facing slaves emitted as boundary input ports (`cfg_/cpui_/cpud_/dbg_/srammmio_`). |

**Verified in Vivado**: DRAM-tail + vectored data-crossbar elaborate+synth from a graph; the full CNN datapath (13 instances) emits from the real canvas.

## Self-tests
```bash
python gui/flatten/axi_iface.py            # interface inference on key IPs
python gui/flatten/netlist_emit.py         # demo: DRAM-tail free-form emit
python gui/flatten/gen_gui_hier.py <root> <dest> --defines CI8_NARROW_ACC,DISABLE_CONV,...
```

Full write-up: [`../README_node_editor.md`](../README_node_editor.md) → sections "GUI↔RTL Hierarchy Correspondence" and "Free-form Schematic Capture".
