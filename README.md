# Aivado — A Proof-Backed Framework for Reliable AI SoC Generation and Design-Space Exploration

**Aivado** is an open-source framework built on the Lean 4 theorem prover in which verification, design-space
exploration (DSE), RTL generation and selective reuse share **one table of hardware rules**. It comes with a
parameterized AI SoC generator as its test vehicle: AI operators, an automatically generated AXI interconnect and
a RISC-V host are assembled into a complete project (RTL, testbench, C driver, build scripts) for FPGA (ZCU102)
and as ASIC-ready RTL.

This repository accompanies the paper *Aivado: A Proof-Backed Framework for Reliable AI SoC Generation and
Design-Space Exploration*. [docs/paper-map.md](docs/paper-map.md) maps the paper's
contributions, workflow stages, sections and experiments to the files and commands here.

## What is here

| Part of the paper | In this repository |
|---|---|
| Lean 4 models, the proved hardware rules and the shared rule table | `formal/AivadoFormal/` ([formal/README.md](formal/README.md)); the exported table `models/premises.json`, used by the DSE filter and the export gate (`models/premise_check.py`) |
| Three-layer verification: static rule checks, bit-exact RTL simulation against the Lean reference, formal RTL proofs | `scripts/check_all.py`, `formal/cosim/`, `formal/rtl/` |
| Branch-and-bound DSE checked by Lean 4, selective reuse of saved search trees | `models/dse.py`, `formal/AivadoFormal/DseBnb.lean`, `formal/dse/`; `python aivado.py dse <net> --dse-mode bnb` |
| RTL IP library: AI operators, AXI crossbar, width converter, DMA | `src/operator/` |
| SoC generator: RTL, runtime checks, C driver, testbench, build scripts | `python aivado.py generate <net> <dir>` (`gui/export_project.py`, `models/dse_to_build.py`) |
| RISC-V host SoC, firmware and Linux support | `src/core/`, `src/soc/`, `sdk/`, `bootloader/`, `build-os/`, `image/` |
| ZCU102 bitstream recipes and board scripts | `fpga/zcu102_psddr/`, `python aivado.py build / prepare / deploy` |
| Experiment drivers that depend on this repository only | `scripts/paper_exp/`, `formal/dse/dse_bnb_e2e.py`, `formal/secondgen/` (portability to other generators) |

Workloads with a deployment manifest in `models/deploy/`: ResNet-20, VGG-16, ResNet-50, ViT-Small, DeiT-Small,
GPT-2 Small, Qwen2.5-0.5B, MobileNetV2 and Gemma-3-270M. The measured results are reported in the paper.

## Requirements

| To do this | You need |
|---|---|
| DSE, project generation, the offline self-checks | Python 3.10 or newer |
| RTL simulation | Verilator 5.0 or newer (the 4.x of Ubuntu 22.04 `apt` is too old) |
| Lean proofs and the compiled Lean checkers | `elan`; the toolchain is pinned in `formal/lean-toolchain` (Lean 4.36, no Mathlib) |
| Bare-metal firmware | a RISC-V GNU toolchain (`rv32ima`) |
| Bitstreams and the board | Vivado (the recipes were run with 2025.2) and a ZCU102 |

`python aivado.py doctor` reports which of these the machine has. [REPRODUCE.md](REPRODUCE.md) gives the
installation steps and the end-to-end guide. On Windows the Lean and Verilator steps run in WSL.
The tools print English by default in this repository (`.aivado_lang`); `--lang zh` switches to Chinese.

## Quickstart

```bash
python aivado.py doctor          # what this machine can do (a few seconds)
python aivado.py quickstart      # DSE -> generate a full SoC project -> RTL simulation against golden, 1-2 minutes
```

`quickstart` prints what each step chose and what it does not prove. With your own model:

```bash
mkdir -p work
python aivado.py import-hf path/to/hf_model -o work/mymodel.json    # HuggingFace config.json -> layer table
python aivado.py dse work/mymodel.json                              # hardware choice, per-layer latency, bottleneck
python aivado.py dse work/mymodel.json --brief --dse-mode bnb       # the same with the branch-and-bound section
python aivado.py generate work/mymodel.json work/mymodel_soc        # complete SoC project
(cd work/mymodel_soc && bash run_sim.sh)                            # simulate the generated project
```

`generate --strict-assurance` makes the compiled Lean checker re-enumerate the candidates and redo the selection
before any file is written; it needs the Lean build below.

## Reproducing the verification

```bash
cd formal && lake build && cd ..    # checks every proof and builds the Lean checkers (about a minute on a 28-core machine)
python aivado.py check              # the offline self-checks; an item whose tool is missing is shown as SKIP
bash tb/regress_all.sh              # full-SoC operator co-simulation benches (Verilator), 30-60 minutes
bash formal/cosim/run_conv.sh       # one of the bit-exact RTL-vs-Lean runs; the others are listed in formal/README.md
```

`python aivado.py check --list` shows every item and what it is the evidence for; [scripts/README.md](scripts/README.md)
gives each item's criterion and its negative control. The formal RTL proofs of the AXI width converter
(`formal/rtl/sby_resizer/`) need SymbiYosys and are run by hand.

## Bitstream and board

```bash
python aivado.py build gpt2_small --for-deploy --dry-run    # prints what it would run; drop --dry-run to start Vivado
python aivado.py prepare gpt2_small                          # what is still missing: bitstream / firmware / weights
python models/fetch_originals.py gpt2_small                  # fetch the public model the weight script reads (--all: every model)
python aivado.py deploy gpt2_small --check                   # checks the files against the manifest; drop --check to run
```

Model weights and bitstreams are not stored in this repository: they are rebuilt with the commands that `prepare`
prints. The weight scripts convert public model files; `models/fetch_originals.py` fetches them and checks their
SHA-256 ([docs/original-models.md](docs/original-models.md)). The documents are indexed in to bring your own model, start with
[docs/bring-your-own-model.md](docs/bring-your-own-model.md).

## Scope

- The GF22 ASIC flow of the paper is not included: the foundry libraries cannot be published. The RTL is the same.
- Experiment data of the paper (logs, reports, result files) is not stored here. The map lists the experiments that
  can be re-run from this repository alone; the others start from bitstreams and board measurements.
- A `generate` output is a self-contained project with operator-level tests. Bitstreams of the shipped workloads
  are built by `build <model>` from the recipes under `fpga/zcu102_psddr/`.

## Directory structure

```
Aivado/
├── formal/      Lean 4 library, compiled checkers, RTL-vs-Lean co-simulation, formal RTL proofs, portability study
├── models/      DSE, rule table, layer tables, deployment manifests, firmware generators
├── src/         RTL: AI operators and interconnect (operator/), biRISC-V core, SoC peripherals
├── gui/         operator canvas and project export
├── scripts/     self-checks, CSR generator, experiment drivers (paper_exp/)
├── tb/          testbenches: full SoC and per-operator co-simulation
├── sdk/         bare-metal and Linux software
├── fpga/        bitstream recipes and board scripts (ZCU102; Genesys2 demo)
├── bootloader/ build-os/ image/ tools/    boot, OS rebuild, prebuilt image, JTAG configuration
└── docs/        guides, operator and register manuals, design notes
```

## Citation

If you use Aivado, please cite the paper:

```
Q. Cheng, R. Qi, J. Luo, H. Wu, X. Jiang, and M. Saligane, "Aivado: A Proof-Backed Framework for Reliable
AI SoC Generation and Design-Space Exploration."
```

## License and upstream

Aivado is released under the Apache License 2.0 ([LICENSE.Aivado-Apache-2.0](LICENSE.Aivado-Apache-2.0)).
It builds on these projects, whose names and licenses are kept:

- CPU core RTL: [ultraembedded/biriscv](https://github.com/ultraembedded/biriscv)
- SoC peripheral and interconnect RTL: [ultraembedded/riscv_soc](https://github.com/ultraembedded/riscv_soc)
- SBI bootloader: [ultraembedded/riscv-linux-boot](https://github.com/ultraembedded/riscv-linux-boot)
- Linux 5.4, BusyBox 1.37.0, RISC-V GNU toolchain
