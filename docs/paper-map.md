# Aivado ↔ paper map

**Paper**: *Aivado: A Proof-Backed Framework for Reliable AI SoC Generation and Design-Space Exploration*.
This file is for a reader who arrives from the paper: where each part of the paper lives in the repository, which
command re-runs it, and what the paper reports that this repository does not contain (§6).

## 1. The three contributions

| Contribution in the paper | Where it is here |
|---|---|
| **One shared rule table with explicit model-to-RTL verification scope.** Each reference model is proved in Lean 4 to meet its specification when its rules hold; the same table serves the DSE, RTL generation and post-elaboration checking. | Lean library `formal/AivadoFormal/` ([formal/README.md](../formal/README.md)). Rule table `formal/AivadoFormal/Premises.lean` → generated `models/premises.json` → `models/premise_check.py`, which is both the DSE candidate filter and the gate of `generate` / GUI export. |
| **Branch-and-bound DSE checked by Lean 4.** Pruning never discards the best valid design under the cost objective. | `formal/AivadoFormal/DseBnb.lean` (checker and soundness theorems), `lake exe dsebnb`; Python side `models/selection_cert.py`; `python aivado.py dse <net> --dse-mode bnb`. |
| **Selective reuse.** A saved search tree is reused on a budget or rule update and discarded when project files changed. | Theorems `warm_sound`, `warm_reset`, `why_budget_tighten`, `why_rule_add`, `why_cut_add` in `DseBnb.lean`; `lake exe dsebnb <new input> --prior <old input> <old certificate>`; the RTL hash is `rtl_hash()` in `models/selection_cert.py` (SHA-256 over `src/`). |

## 2. The five stages of the workflow (paper Fig. 3) as commands

| Stage | Command or file here |
|---|---|
| 1. Target model, budget and offline rules | `cd formal && lake build` proves the rules and builds the tools; `python scripts/check_premises.py` checks that `models/premises.json` equals what Lean prints. Layer table: `python aivado.py import-hf …` or `import-torch …` ([layer-table-and-firmware-spec.md](layer-table-and-firmware-spec.md)). Budget: `dse --board <name>` or `--lut <n>`. |
| 2. Phase 1, fast search | `python aivado.py dse <net> --brief --dse-mode bnb`; `python formal/dse/dse_bnb_e2e.py <workdir>` regenerates the single-accelerator branch-and-bound numbers. |
| 3. Phase 2, simulate and check | `python aivado.py generate <net> <dir>`, then `bash run_sim.sh` inside the project; bitstream `python aivado.py build <model>`; recorded timing failures that the next search excludes: `models/dse_timing_failures.json`. |
| 4. SoC generator and checked export | `python aivado.py generate <net> <dir> --strict-assurance[=trusted-cost]`: the compiled Lean checker (`lake exe dsecert`) re-enumerates the candidates and redoes the selection before any file is written; the compiled rule evaluator (`premeval`) re-checks the rule table at export when it is built. The project carries `assurance_contract.md` and `selection_certificate.json`. |
| 5. Selective result reuse | `cd formal && lake exe dsebnb <new input> --prior <old input> <old certificate> [--verify-prior]`; driver `formal/dse/dse_bnb_e2e.py`. |

`python aivado.py --help` lists the commands. `build <model>` builds a shipped model's bitstream from the recipes
in `fpga/zcu102_psddr/` and does not read a `generate` output; an exported project has its own
`fpga/zcu102/scripts/run_stage2.sh`.

## 3. Sections IV to VI

| Paper item | Here | Re-run |
|---|---|---|
| Operators (convolution, depthwise, matrix / GEMM, MX, elementwise, pooling, Softmax, LayerNorm) | `src/operator/ops/<op>/`, shared parts `src/operator/common/`; manuals `docs/operator-<op>.md` | `bash tb/regress_all.sh` |
| Interface IP: crossbar, width converter, DMA | `src/operator/common/axi/axi_xbar_Nto1.v`, `axi_width_resizer.v`, `src/operator/common/dma/`, `src/operator/common/mcif/` | — |
| Host CPU, caches, peripherals | `src/core/`, `src/soc/`; generated tops in `src/operator/top/` | `bash tb/tb_soc/run.sh` |
| `Tin × Tout` array | `base_Tin`, `Tout` in code and CLI; `64×32` means Tin 64, Tout 32 | — |
| Number formats (INT8, INT4, FP16, MXINT8, MXFP4 / NVFP4 / MXFP6) | RTL `src/operator/common/fmt/`, definitions `models/precision_formats.json`, Lean `formal/AivadoFormal/FmtLib.lean`, `Mx*.lean`, `Int4*.lean` | — |
| Rule table: 16 static rules and 4 runtime rules | `formal/AivadoFormal/Premises.lean`, `PremiseCover.lean`, `PremiseSound.lean`; generated `models/premises.json` | `python scripts/check_premises.py`; `python models/test_premise_check.py` |
| Layer 1: static rule checks | `models/premise_check.py`, `models/check_config.py`, `scripts/check_axi_param_consistency.py`, `scripts/check_tier_params.py`, `scripts/check_extract_diff.py` | `python models/premise_check.py models/nets/vgg16.json` |
| Layer 2: bit-exact RTL simulation against the Lean reference | `formal/cosim/run_*.sh`, reference executable `i8ref` (`formal/Main.lean`), driver `scripts/frozen_regress.py`; negative controls `formal/cosim/run_*_neg.sh` | `python3 scripts/frozen_regress.py --list`, then `-j 6 --csv out.csv` |
| Layer 3: formal RTL proofs | width converter: `formal/rtl/sby_resizer/` (45 parameter instances, SymbiYosys); 4-KB splitter and integer MAC: `formal/rtl/` (yosys → BTOR2 → Lean), `formal/AivadoFormal/Rtl/` | `python scripts/check_rtl_lean_equiv.py`; `formal/rtl/sby_resizer/run_sby_resizer.py` |
| Runtime checks: RTL start-checks, C driver checks, bus monitors | the guards each rule names in the table (`start_check`, `firmware`, `fsm_monitor`); monitors `formal/cosim/lean_*monitor*.v`; `formal/AivadoFormal/RuntimeGuardBridge.lean`, `formal/rtl/guard_bridge/` | attached by the `run_*.sh` runners |
| Cross-layer statement (Theorem 3) | `formal/AivadoFormal/EndToEndContract.lean` | `lake build` |
| Analytical cost and latency models | `models/dse.py` (`C_LUTeq` is the equivalent-LUT score) | `python aivado.py dse <net>`; `python models/verify_calib.py`; `python models/verify_hwcost.py` |
| Selection certificate, assurance levels | `formal/AivadoFormal/DseCert.lean`, `models/selection_cert.py` (`cost-checked`: Lean recomputes the layer costs; `trusted-cost`: Lean checks rules and selection over given layer costs) | `python scripts/check_strict_assurance.py` |
| MXINT8 cost cross-check | `formal/AivadoFormal/DseMxCost.lean`, `lake exe dsemx` | `lake build dsemx` |
| Error-margin filter | `formal/AivadoFormal/IntervalRegretCert.lean`, `lake exe intervalbnb` | `lake build intervalbnb` |
| Multi-accelerator design spaces | `formal/AivadoFormal/RegionBnb.lean`, `lake exe regionbnb`, instances `formal/dse/region/` (cost-model benchmark, no RTL) | `scripts/paper_exp/handoff_1221/region_bnb_gen/` |

## 4. Section VII: experiments and the scripts that re-run them

Experiment data (logs, reports, result files) is not stored in this repository. The scripts below depend on this
repository only and write their results to a working directory on your machine; timing numbers depend on the machine.

| Experiment | Script |
|---|---|
| Bit-exact simulation and regression coverage | `scripts/frozen_regress.py`; `bash tb/regress_all.sh`, `bash tb/regress_more.sh` |
| Branch-and-bound work, single accelerator | `formal/dse/dse_bnb_e2e.py` |
| Multi-accelerator scaling and stress tests | `scripts/paper_exp/handoff_1221/region_bnb_gen/` ([README](../scripts/paper_exp/handoff_1221/README.md)) |
| Latency-model error, black-box search baselines | `scripts/paper_exp/nb_*.py` (a document that is not in this release) |
| Portability to FlexiGen, hls4ml and FINN | `formal/AivadoFormal/SecondGen/`, `formal/secondgen/`, `scripts/paper_exp/hls4ml_csim/`; `python scripts/check_second_gen.py` |

The other experiments of Section VII (injected RTL faults, cross-file rule mismatches, reuse strategies across
design updates, area-budget tests on the board) start from the post-route results of the 30 bitstreams and from
board measurements. Re-running them means rebuilding the bitstreams with the recipes of §5 and measuring on a board.

## 5. The FPGA workloads and their deployment manifests

`python aivado.py deploy <manifest>` loads the weights and the firmware, captures the UART and compares with the
golden output; the bitstream, firmware MD5 and golden are named in `models/deploy/<manifest>.json`.

| Workload (array `Tin×Tout`, format) | Manifest | Bitstream recipe in `fpga/zcu102_psddr/` |
|---|---|---|
| ResNet-20, INT8, 32×32 | `resnet20_pc` (per-channel), `resnet20` (per-tensor) | `build_cnn_pso_p32.tcl`, `build_cnn_pso_p32fb64rd512.tcl` |
| VGG-16, INT4, 64×32 | `vgg16` | `build_cnn_pso_p64w4rd512.tcl` |
| ResNet-50, INT4, 64×32 | `resnet50` | `build_cnn_pso_p64w4rd512.tcl` |
| ViT-Small, FP16, 16×16 | `vit_small` | `build_deit_pso.tcl` |
| DeiT-Small, FP16, 16×16 | `deit_small` | `build_deit_pso.tcl` |
| GPT-2 Small, FP16, 16×16 | `gpt2_small` | `build_gpt2_pso.tcl` |
| Qwen2.5-0.5B, MXINT8, 16×16 | `qwen05b_mx` | `build_llm_mx_pso.tcl` |

A DSE latency is an estimate; a board measurement is authoritative. Guides: [bring-your-own-model.md](bring-your-own-model.md).

## 6. Scope: what this repository does not contain

| Paper item | State in this repository |
|---|---|
| GF22 ASIC studies | Not here: no ASIC script, area model or report. The foundry libraries cannot be published. |
| Experiment data: logs, reports, result files | Not stored. §4 lists what can be re-run from this repository alone. |
| Bitstreams and model weights | Not stored (build products); the recipes and the commands printed by `prepare` rebuild them. |
| Rules compiled into C driver guards and RTL monitors | The DSE filter and the export gate are generated from the rule table. Driver guards and Verilog monitors are hand-written and named by the table. |
| Branch-and-bound certificate written during generation | `generate` writes the exhaustive selection certificate; the branch-and-bound certificate is written by `lake exe dsebnb --out <file>`. |
| Selective reuse as a user command | The proofs and the engine (`dsebnb --prior`) are here; `aivado.py dse --dse-mode bnb` always runs cold. The build cache of the evaluation is part of the experiment scripts only. |
