# docs/ — index

Guides, operator and register manuals, and design notes of Aivado. Start with the
[front page](../README.md), [REPRODUCE.md](../REPRODUCE.md) and the paper map (first entry below).

## Start here

- [user-guide.md](user-guide.md) — Aivado User Guide — Simulation / Verification Layer
- [bring-your-own-model.md](bring-your-own-model.md) — From your own model to the board
- [layer-table-and-firmware-spec.md](layer-table-and-firmware-spec.md) — Layer tables and firmware specs: the two model JSON formats
- [original-models.md](original-models.md) — Original models and datasets

## Flow and method

- [verification-flow-and-golden.md](verification-flow-and-golden.md) — Verification Flow and Golden Data Generation
- [firmware-codegen.md](firmware-codegen.md) — Firmware Codegen — generate the inference `.c` from a model JSON
- [accelerator-on-linux.md](accelerator-on-linux.md) — Aivado Accelerator — Running and Debugging on Linux (acc_demo)
- [QSPI-flash.md](QSPI-flash.md) — Aivado QSPI Flash Subsystem

## Operators and registers

- [operator-conv.md](operator-conv.md) — Aivado Accelerator — Conv / Conv_Res (Convolution) Operator Operation & Configuration Guide
- [operator-mvm.md](operator-mvm.md) — Aivado Accelerator — MVM (Matrix-Vector Multiply) Operator Operation and Configuration Guide
- [operator-pool.md](operator-pool.md) — Aivado Accelerator — Pool (Spatial Pooling) Operator Operation and Configuration Guide
- [operator-chpool.md](operator-chpool.md) — Aivado Accelerator — CHpool (Channel Pooling) Operator: Operation & Configuration Guide
- [operator-elementwise.md](operator-elementwise.md) — Aivado Accelerator — ElementWise Operator: Operation & Configuration Guide
- [operator-filter.md](operator-filter.md) — Aivado Accelerator — Filter (CONV1D + Peak Detection) Operator Operation and Configuration Guide
- [operator-layernorm.md](operator-layernorm.md) — Aivado Accelerator — LayerNorm Operator Operation and Configuration Guide
- [operator-softmax.md](operator-softmax.md) — Aivado Accelerator — Softmax Operator Operation & Configuration Guide
- [operator-scheduling-and-array-sizing.md](operator-scheduling-and-array-sizing.md) — Aivado Accelerator Operators — Scheduling Timing & Array Configurability Analysis
- [mvm_dataflow.png](mvm_dataflow.png)

## RTL design notes

- [dram-width-wide-path.md](dram-width-wide-path.md) — Configurable DRAM Data Width, Four Tiers (32/64/128/256) — Accelerator's Own Wide Path (Unified)
- [reg14-chout-split-design.md](reg14-chout-split-design.md) — reg14 Semi-Automatic Hardware CHout Split —— Design Document
- [reg14-chout-split-rtl-spec.md](reg14-chout-split-rtl-spec.md) — reg14 Hardware CHout Split Loop —— RTL Implementation Spec (B)

## Board deployment

- [deploy-gemma3-zcu102.md](deploy-gemma3-zcu102.md) — Gemma-3-270M on ZCU102 — the 7th board-verified model (post-paper)
- [REPRODUCE-TinyStories.md](REPRODUCE-TinyStories.md) — TinyStories LLM On-Board Reproduction Guide (from scratch to FPGA chat)
