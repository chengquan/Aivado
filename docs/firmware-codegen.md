<!-- PRIMARY-HALF: en -->
# Firmware Codegen — generate the inference `.c` from a model JSON

Until now the Aivado flow generated everything **except** the per-model inference driver `.c`:
the SoC/RTL project (`gui/export_project.py`), the weight blob (`models/pack_*.py`), and the
weight-offset header (`gen_*_layout.py`, emitted as `<model>_layout.h`). The inference driver — the
`run_ci8`/`block`/`attention`/`forward` orchestration — was **hand-written**: every `acc_*.c` was
hand-adapted from `acc_deit.c` (see the `acc_gpt2.c` header: "ADAPTS acc_deit.c … VERBATIM").

`models/gen_firmware.py` closes that gap. It generates the inference `.c` straight from a model
JSON + hardware config, covering **all six board-verified models**.

## How it works

The heavy, hardware-tuned drivers (matrix/elem/pool CSR sequencing, FP16, cache/DMA barriers, the
attention/KV-cache kernels) are **not** re-implemented by the generator — they are extracted
**verbatim** into a shared header, so a generated binary is byte-for-byte identical to the
hand-written one. Only the *model-specific* part (layer/block table, buffer map, blob-header sizes,
head dims, banner) comes from the spec + the generated `<model>_layout.h`.

```
models/fw_specs/<name>.json ─► models/gen_firmware.py ─► sdk/baremetal/examples/acc_gen_<name>.c
     (family + dims/layers)         │  (fills a family template)        │
                                    ▼                                   ▼
              shared drivers: acc_encoder.h / acc_gpt2_ops.h /     build_qwen.sh (WSL) ─► .bin ─► ZCU102
              acc_qwen_ops.h / acc_vgg_family.h  (extracted verbatim)      + <model>_layout.h (gen_*_layout.py)
```

Each shared-driver header was validated by rebuilding the original hand-written `.c` **through** it
and confirming a byte-identical binary (same md5), so the generator inherits the exact, silicon-proven
driver code.

## Two levels: generate the operator library, then generate the model that calls it

Codegen runs at two levels. **This is now the default** for the CNN and encoder families — the
generated model `.c` `#include`s a generated operator-library header rather than carrying inline op
drivers:

1. **Operator library** (`models/gen_ops.py`) — generates the atomic operator drivers
   (`mvm_tile`, `mvm_tile_multi`, `hw_softmax`, `run_ln`, `hw_elem_add`, `run_ci8`, `run_pool`,
   `run_ci8_pc_r`, …) from a declarative **CSR-contract spec** (`models/ops/*.json`). Each op spec
   names the CSR window, the register→expression map (the hardware config contract), the derived
   locals, the prologue, and the done-poll; the driver boilerplate (PROF phases, poll loop,
   cache/settle barriers) is standardized by the generator via one of four profiles
   (`matrix` / `conv` / `conv_pc` / `pool`). Output: `acc_ops_<spec>.h` (spec basename → header name,
   so `ops/matrix.json` → `acc_ops_matrix.h`).

2. **Model firmware** (`models/gen_firmware.py`) — generates the model `.c` (the operator-scheduling
   orchestration: `block`/`attention`/`forward`/`main`) that **#includes and calls** the generated
   operator library.

3. **One command** (`models/gen_model.py`) — runs both levels for a model in one shot: reads the
   spec's `op_specs` list, runs `gen_ops.py` on each to emit the `acc_ops_*.h`, then runs
   `gen_firmware.py` to emit the model `.c`, and prints the exact `build_qwen.sh` command from the
   spec's `build` field.

The generated operator library IS the default include path: `acc_encoder.h` (DeiT/ViT) `#include`s
`acc_ops_matrix.h`, `acc_vgg_family.h` `#include`s `acc_ops_vgg.h`, and the `cnn_classifier` template
`#include`s `acc_ops_convint8.h`.

**Two flavors of operator library.** Every model is two-level (a model `.c` that `#include`s an
operator library), but the library comes in two flavors:
- **gen_ops.py-generated-from-spec** (CNN + encoder: `acc_ops_convint8.h` / `acc_ops_vgg.h` /
  `acc_ops_matrix.h`). These ops are pure CSR-contract: a register→expression map + a done-poll, which
  the declarative `models/ops/*.json` spec captures exactly.
- **extracted-verbatim** (gpt2: `acc_gpt2_ops.h`, qwen: `acc_qwen_ops.h`). These ops carry real
  control flow that is *not* a flat CSR-write list — causal softmax masking (`hw_softmax(...,need_mask)`),
  RMSNorm, RoPE rotation (`apply_rope`), INT4 unpack (`mvm_tile_multi_int4`), multi-mode elem
  (`hw_elem(...,mode)`). Forcing that into a declarative spec would mean embedding C in JSON, which
  defeats the point, so these stay as verbatim-extracted headers (each validated byte-identical to the
  original hand-written `.c`: gpt2 `e48dd474`, qwen `51a43e6a`). `op_specs` is empty for these two, and
  `gen_model.py` generates just the model `.c` + build command.

Verification of the operator library: all 8 generated drivers are identical to the hand-written
delivered drivers — `run_ci8`, `run_pool`, `run_ci8_pc_r`, `hw_softmax`, `hw_elem_add` are
character-identical (whitespace-free), and `mvm_tile`, `mvm_tile_multi`, `run_ln` match the delivered
path exactly (the hand-written extras are `#ifdef`-guarded diagnostics that are off in the delivered
build, plus `CWmV`≡`CWm`). End-to-end, all three two-level families build byte-identical to the
board-verified inline firmware:
- **ResNet-20 (CNN)** — `acc_gen_resnet20.c` `#include`s the generated `acc_ops_convint8.h`, builds
  byte-identical (`a98c69c5`) AND runs **golden hw==golden 20/20 byte-exact on the ZCU102**, so the
  generated operator library is silicon-verified.
- **VGG-16 (CNN per-channel)** — `acc_gen_vgg16.c` via `acc_vgg_family.h` → `acc_ops_vgg.h`
  (`run_ci8_pc_r` + `run_pool`), builds reproducibly to `84b0df0e`, which is **logically identical** to
  the hand-written `acc_vgg16_pc_t32.c` (`e1c674c0`) — the normalized `main()` diff is **only the banner
  string** — and is now **board-verified feat byte-exact 2/2 on the ZCU102** (13/13 convs OK, L0 hw
  sum/nz == golden; validated `zcu102_cnn_from_src_pc100.bit` + the 4KB-aligned `vgg16_pc_t32_4k.bin`).
- **DeiT-Small / ViT-Small (transformer)** — `acc_gen_deit_small.c` via `acc_encoder.h` →
  `acc_ops_matrix.h` (mvm_tile / mvm_tile_multi / hw_softmax / run_ln / hw_elem_add), builds
  byte-identical (`364becf2`), so the transformer operators compose correctly from the library.

## Level 0: the SoC address map is a single source, and the C derives from it

The accelerator CSR base and each operator's control window are a **hardware contract** fixed by the
SoC interconnect: which PERIPH slot the accelerator's AXI-Lite CSR face decodes to (`0x96000000` =
PERIPH6 on the shipped ZCU102), and which `S_AXI_ADDR[20:18]` window each operator answers on
(convint8=1, elem=2, matrix=3, pool=4; base of window *w* = `csr_base + w*0x40000`). That contract is
**authored in the GUI** — `gui/export_project.py` already assigns `win_of_op` from each op node's
"CSR window" and knows the base.

Previously the C side carried its own hardcoded copy (`ACC_CSR_BASE 0x96000000` in `soc.h`/`irq.h`,
`WIN_* (n<<18)` literals in the op headers), so re-targeting the accelerator's slot/windows would **not**
re-target the firmware. Now there is a single source — `acc_addr_map.h` — that the op headers derive
`WIN_*` from:

```
models/addr_map.json (optional; else the shipped default map)
   └─ models/gen_addr_map.py ─► sdk/baremetal/examples/acc_addr_map.h
        (#define ACC_CSR_BASE / ACC_WIN_SPAN / ACC_WIN_<register file> (CONVI8, GEMM, SOFTMAX, ...) / ACC_NWIN)
           └─ acc_csr.h + the generated <op>_csr.h (scripts/gen_csr.py) address
              ACC_CSR_BASE + ACC_WIN_<OP> * ACC_WIN_SPAN + offset  ─►  every <OP>_WR / <OP>_RD / <OP>_START
```

`gen_model.py` regenerates `acc_addr_map.h` as **level 0** of the pipeline (from `models/addr_map.json`
if present, else the shipped default map = the delivered bits' windows convint8:1/elem:2/matrix:3/pool:4).
`acc_addr_map.h` is included **before** `bm.h` so its `ACC_CSR_BASE` wins; `soc.h`/`irq.h` keep the same
value behind `#ifndef` as the fallback for code that does not include the map.

> ★ **The main-repo `acc_addr_map.h` is the DELIVERED-bit map** (fixed windows). A GUI **export**
> (`gui/export_project.py`) assigns windows by canvas order and writes **its own** `dest/addr_map.json`
> + `dest/acc_addr_map.h` into the exported project — it does **not** write back to the main repo (a
> fresh export's window assignment differs from the delivered bits, so clobbering the default would
> mis-target the delivered firmware). Use `models/addr_map.json` only when building firmware for a
> genuinely different hardware address map.

Verified both directions on silicon-proven firmware:
- **Default map (0x96000000)** → ResNet/VGG/DeiT rebuild **byte-identical** (`a98c69c5`/`84b0df0e`/
  `364becf2`) — the map makes the address explicit without changing a single byte.
- **Re-targeted map (csr_base 0xA0000000)** → the ResNet binary **changes** (`b89da3c1`), i.e. the GUI
  config really drives the compiled CSR stores; restoring the default returns `a98c69c5`.

## Families

| `family` / `subfamily` | Template | Shared drivers | Models |
|---|---|---|---|
| `cnn_classifier` | (inline in generator) | `run_ci8`, GAP/FC word-reads | ResNet-20 |
| `cnn_vgg` | `templates/cnn_vgg.c.tmpl` | `acc_vgg_family.h` (per-channel conv + pool) | VGG-16 |
| `cnn_mobilenet` | `templates/cnn_mobilenet.c.tmpl` | `acc_ops_mobilenet.h` / `acc_ops_depthwise.h` / `acc_ops_fuse.h` (row-strip tiling, depthwise, residual add) | MobileNetV2 |
| `cnn_resnet` | `templates/cnn_resnet.c.tmpl` | `acc_ops_resnet50.h` (per-channel conv with residual add + ReLU, general pool); the layer table is a graph (each layer names its source and shortcut), buffers assigned by liveness | ResNet-50 |
| `transformer` / `encoder` | `templates/encoder.c.tmpl` | `acc_encoder.h` | DeiT-Small, ViT-Small |
| `transformer` / `gpt2_decoder` | `templates/gpt2_decoder.c.tmpl` | `acc_gpt2_ops.h` (causal, KV-cache, LN, GELU) | GPT-2 small |
| `transformer` / `qwen_decoder` | `templates/qwen_decoder.c.tmpl` | `acc_qwen_ops.h` (RMSNorm, RoPE, SwiGLU, GQA, INT4) | Qwen2.5-0.5B |

## Verification

| Model | Split byte-identical (md5) | Generated `.c` vs hand-written | On-silicon |
|---|---|---|---|
| ResNet-20 | (generator emits BLK[] from spec) | logic identical | ✅ **golden hw==golden 20/20 byte-exact** |
| VGG-16 | gen `84b0df0e` ≡ hand `e1c674c0` (logic) | main identical (banner only) | ✅ **feat byte-exact 2/2 (generated fw on silicon)** |
| DeiT-Small | `963e1b2b` | forward identical (banner only) | ✅ **golden258 (top-5 258/259/261/257/248), 305ms** |
| ViT-Small | (same firmware as DeiT) | — | golden259 by construction (same firmware as DeiT) |
| GPT-2 small | `e48dd474` | forward identical (banner + prompt) | ✅ **golden 20-tok 407,262,976,355,… byte-exact, 5.55 tok/s** |
| Qwen2.5-0.5B | `51a43e6a` | forward identical (banner + prompt) | golden [785,6722,315,9625,374] by construction (split binary == delivered) |

Four generated firmwares — ResNet-20 (CNN-resblock), VGG-16 (CNN-plain), **DeiT-Small (transformer
encoder)** and **GPT-2 small (transformer gpt2-decoder)** — were run on the ZCU102 and produced
byte-exact golden output, covering all three architectural families and both transformer sub-families
(ViT-Small shares the DeiT firmware). Qwen2.5-0.5B is proven functionally identical to the delivered
hand-written `.c` — the shared-driver split builds byte-identical (`51a43e6a`, i.e. the generated
binary *is* the delivered board-verified binary modulo banner/prompt), and the generated forward diffs
by only the banner / prompt / `#include` line.

## Usage

```bash
# One command — op library + model .c + prints the build command (spec's op_specs + build fields):
python models/gen_model.py models/fw_specs/resnet20.json
# or run the two levels separately:
python models/gen_ops.py models/ops/convint8.json -o sdk/baremetal/examples/acc_ops_convint8.h
python models/gen_firmware.py models/fw_specs/resnet20.json                 # -> sdk/baremetal/examples/acc_gen_resnet20.c
# then build (WSL, xPack riscv-none-elf):
bash sdk/baremetal/build_qwen.sh acc_gen_resnet20 "-DPROF -DCYC_PER_MS=100000"
```

A spec names its `family`, the model dims (or points at the generated `<model>_layout.h` for the
transformers), and family-specific fields (CNN block/conv tables, transformer prompt, banner). See
`models/fw_specs/{resnet20,vgg16,deit_small,gpt2_small_fw,qwen05_fw}.json`.

> ⚠ Build CNN/transformer firmware via **WSL `build_qwen.sh`**, not native Windows riscv-gcc (native
> miscompiles → startup crash). This is the toolchain the hand-written `.c` were always built with.
