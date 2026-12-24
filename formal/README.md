# formal/ — the Lean 4 core of Aivado

This directory holds the Lean 4 side of the paper: the bit-accurate reference models of the operators and the
interconnect, the hardware rules with their proofs, the shared rule table, the checked branch-and-bound DSE, and
the flows that tie the Lean models to the RTL.

## Layout

| Path | Contents |
|---|---|
| `AivadoFormal/` | the Lean library (no Mathlib). Operator models and theorems: `Int8Mac`, `Requant`, `ConvFp`, `Depthwise`, `Mvm`, `Softmax`, `LayerNorm`, `Filter`, `Elementwise`, `Pool`, `ChPool`, `Gelu`, the floating-point library `Fp*`, the number formats `Int4*`, `Mx*`, `FmtLib`. Interconnect and control: `Split4k`, `Resizer`, `Xbar`, `Arb`, `Mcif`, `DmaNest`, `Credit`, `CsrBerr`. Rule table: `Premises`, `PremiseSound`, `PremiseCover`. DSE: `Dse`, `DseRd`, `DseBnb`, `DseCert`, `DseMxCost`, `RegionBnb`, `IntervalRegretCert`. Cross-layer statements: `RuntimeGuardBridge`, `EndToEndContract`. `Rtl/` holds the generated RTL-equivalence theorems, `SecondGen/` the rules of the other generators. |
| `*Main.lean` | entry points of the compiled tools (see the table below) |
| `cosim/` | bit-exact RTL simulation against the Lean reference: test benches, `run_*.sh` drivers, handshake monitors (`lean_*monitor*.v`), counterexample search (`cex_search.py`) |
| `rtl/` | formal RTL proofs: RTL → BTOR2 → Lean equivalence (`btor2lean.py`, `mac_proof.py`), SymbiYosys proofs of the AXI width converter (`sby_resizer/`), start-check extraction (`guard_bridge/`) |
| `dse/` | Python-vs-Lean cross-checks of the DSE (`run_dse_check.sh`), the branch-and-bound experiment driver (`dse_bnb_e2e.py`), benchmark instances of the multi-accelerator search (`region/`) |
| `secondgen/` | the rule-checking core applied to FlexiGen, hls4ml and FINN |

## Build

Lean is installed with `elan`; the version is pinned in `lean-toolchain`.

```bash
cd formal && lake build        # checks every proof and builds the tools; no "error" line means all proofs pass
```

| Tool (`lake exe <name>`) | What it does |
|---|---|
| `i8ref` | reference vectors for the RTL co-simulation |
| `premises` | prints the rule table; `models/premises.json` must equal its output (`python scripts/check_premises.py`) |
| `premeval` | evaluates the rule table on a configuration; the export gate calls it when it is built |
| `dseselect`, `dsecert` | redo the DSE selection and check a selection certificate (`generate --strict-assurance`) |
| `dsebnb` | branch-and-bound search and its checker; `--prior <old input> <old certificate>` reuses a saved search tree |
| `regionbnb`, `regionbnb_stress` | region-level branch and bound for multi-accelerator configurations |
| `dsemx`, `intervalbnb` | cross-check of the MX cost model; the error-margin filter |
| `hls4mlprem`, `flexigenprem`, `finnprem` | rule tables of the other generators |

## Checks that use this directory

```bash
python aivado.py check -g nums          # the group with the Python-vs-Lean checks of the DSE, the rule table, the certificates
python scripts/check_rtl_lean_equiv.py  # RTL-to-Lean equivalence proofs (4-KB read splitter, INT8 / INT4 MAC); needs yosys
bash formal/cosim/run_conv.sh           # bit-exact co-simulation of one operator; verdict line "LEAN-COSIM conv: PASS"
bash formal/cosim/run_mvm.sh            # matrix multiply at accelerator level; "LEAN-COSIM mvm: PASS" and "LEAN-MON mvm: PASS"
SBY=<path>/sby python3 formal/rtl/sby_resizer/run_sby_resizer.py full <out.json>   # 45 proofs of the width converter
```

Every `formal/cosim/run_*.sh` prints a `LEAN-COSIM <name>: PASS` line on success and exits non-zero otherwise.
The co-simulation needs Verilator 5 or newer. The exported rule table is `models/premises.json`.

## What the proofs cover and what they do not

The theorems are about the Lean models and hold for all parameter values in the stated ranges. The RTL is tied
to the models in three ways: static checks of the generated parameters against the rule table, bit-exact
simulation of the RTL against the Lean reference at every array size, and formal proofs on selected RTL blocks
(the width converter, the 4-KB splitter, the integer MAC). The remaining RTL is covered by simulation, not by
proof. The trusted base is the Lean kernel, the Lean compiler for the compiled tools, the Verilog simulator and
the synthesis tools.
