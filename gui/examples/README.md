# Custom Operator Import Example (dummy)

> _Part of **Aivado** — an open-source framework for rapid AI SoC generation & deployment. Repo ↔ paper map (sections, terms, numbers): a document that is not in this release._

Demonstrates how to use "Import Ops from JSON": registering an operator **whose RTL is already written** into the GUI.

## Files
- `dummy_op.json` — the operator registration description (import this file). See the header comment of `../custom_ops.py` for the field specification.
- `dummy_rtl/00_TOP/dummy_shell.v` — the AXI shell (dummy_shell): the complete AXI contract + tied-off core logic.
- `dummy_rtl/09_Dummy/dummy_core.v` — the operator-core placeholder (write your real datapath here).

## Usage
1. In the GUI toolbar click **Import Ops from JSON** → select `dummy_op.json`;
2. `dummy` appears in the **Add IP** menu, and can be dragged onto the canvas, wired up, and exported.

`dummy_op.json` sets `"rtl_root": "dummy_rtl"`, so `src_dir` / `shell` are found next to the JSON file — the RTL
does not have to be copied into `src/operator/`. Import refuses an operator whose `src_dir` / `shell` do not exist.
The example has no testbench yet (`"verify": "none"`), so the exported project has no `run_dummy.sh`.
Imported operators are recorded in `gui/custom_ops.json`, which is a local file (git-ignored), not part of the repository.

## Writing Your Own Operator
1. Follow the AXI port contract of `dummy_shell` to write your shell (the port names/timing must be identical, so that it can plug into the dual crossbar);
2. Replace the tie-off with a real datapath (instantiate your core, connect the M_AXI read/write + CSR);
3. Copy `dummy_op.json` and change the fields (mod/inst/src_dir/shell/mems…);
4. Import into the GUI.
