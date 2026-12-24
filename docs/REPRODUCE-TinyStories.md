# TinyStories LLM On-Board Reproduction Guide (from scratch to FPGA chat)

> ℹ **This document is a standalone TinyStories-8M demo on Genesys2 (XC7K325T); it is not one of the six ZCU102 models** (VGG16/ResNet20/DeiT-S/ViT-S/GPT2/Qwen). The 25/50MHz and 93ms/token figures in it are specific to Genesys2/TinyStories (the bitstreams of the six ZCU102 models are all 100MHz). For reproduction of the six models, see a document that is not in this release.

Run the TinyStories-8M small language model on Genesys2 (XC7K325T), generating English short stories token by token for interactive chat.
This document is an **executable reproduction checklist**; for design principles and debugging history see a document that is not in this release.

> ★ **Canonical build since 2026-08-25 — TS+ISA28, broadcast `TOUT_T16`, 62ms/token.**
> The current reference system is TinyStories **on the ISA28 SECDED Linux stack**, built with the
> single broadcast define `TOUT_T16` (256-bit unified bus, zero down-sizing — the same posture as
> ZCU102). Reproduce it with **three repo-only steps**:
> `fpga/genesys2/scripts/isa28/stage_ts_isa28.sh` (self-bootstraps staging from the repo — never
> from an old C-drive snapshot) → Vivado batch `build_ts_isa28.tcl` (expect WNS≥0 and **no**
> `Synth 8-689` width warnings on Elem/Matrix) → `build_ts_linux_isa28.sh` + `board_ts_isa28.py`
> (golden story, steady-state **62ms/token**). Root-cause history:
> a document that is not in this release.
> The §4 `wtbuf17` recipe below (per-op `MX_/EL_TOUT_T16`, 128-bit bus, 93ms) is the **historical
> non-ISA28 flow** — it still works but is superseded; do not mix the two define styles.

> **ZCU102**: the separate TinyStories PL build for ZCU102 was removed on 2026-12-09 together with the PL DDR4 platform.
> On ZCU102 TinyStories-8M now runs bare-metal on the delivered DeiT bit `zcu102_deit_pso.bit` (pure PS):
> manifest [`models/deploy/tinystories.json`](../models/deploy/tinystories.json), record
> a document that is not in this release. It reuses the weight package of steps 1–2 below
> (`models/build_ts/ts_weights_prune.bin`, loaded at `0x88000000`); bit, firmware and run come from the manifest
> (`xsct fpga/zcu102_psddr/board/boot_ps_program.tcl fpga/zcu102_psddr/zcu102_deit_pso.bit`, then `python aivado.py deploy tinystories`).
> Its 20 generated tokens match the old PL board story in simulation; it has not run on the board yet (2026-12-09).
> The rest of this guide is the Genesys2 flow (Genesys2 is kept but no longer maintained).

## 0. Prerequisites

- **Hardware**: Genesys2 board (XC7K325T) + USB (UART @ COM port).
- **Toolchain**:
  - Vivado 2025.2 (synthesize bit + program). This repo's scripts are configured for WSL + Windows Vivado (`C:\AMDDesignTools\2025.2`); override with the environment variable `VIVADO=`.
  - `riscv64-unknown-elf-gcc` (rv32ima, for compiling baremetal programs).
  - Python 3 + `models/requirements-tinystories.txt` (download the model / build the weight package).
- **Network**: The first run of `export_tinystories.py` needs internet to download `roneneldan/TinyStories-8M` from HuggingFace.

```bash
# Python environment
cd models
python -m venv venv && source venv/bin/activate
pip install -r requirements-tinystories.txt
```

## 1. Export Weights (download model + FP16 + F2W reshape)

```bash
cd models
python export_tinystories.py            # download model + export FP16 weight .npz + host forward aligned to PyTorch
python export_tinystories.py --hwblob   # offline reshape into F2W MAC stream order (hardware layout)
# optional self-check: python export_tinystories.py --host  (host_forward vs PyTorch argmax bit-match)
```
The artifact `tinystories8m_fp16.npz` (weights, not checked into the repo, generated on site). `tinystories8m_tok/` (tokenizer) is already in the repo.

## 2. Build Weight Package + Prune Vocabulary (generate layout.h + ts_weights_prune.bin)

TinyStories has a full vocab=50257, and the lm_head weights at 26MB are too large. Prune down to the 4515 words actually used (weights 2.3MB).
`models/tinystories_used_tokens.npy` (the token set used for vocabulary pruning) **is checked into the repo**.

```bash
cd models
# ① build the full weight package (_bf version with bias folded into the wo/ff2 weights) + generate the layout json. TS_TOUT=16 = Tout16 tier.
TS_TOUT=16 python pack_ts_blob.py        # produces build_ts/ts_weights.bin + build_ts/ts_layout.json
# ② prune the vocabulary: splice the _bf blob → swap lm_head for the pruned version + append the kept_ids segment, recompute offsets.
#    produces build_ts/ts_weights_prune.bin (42MB, for board loading) + updates examples/ts_layout_prune.h (already in the repo, will be overwritten).
TS_TOUT=16 python prune_vocab_pack.py
```
Artifacts: `models/build_ts/ts_weights_prune.bin` (board-loaded weights) + `sdk/baremetal/examples/ts_layout_prune.h` (pruned-vocab segment offsets, already in the repo).

> Default paths: the `pack`/`prune` artifacts land in `models/build_ts/`, and `used_tokens` uses the in-repo `models/tinystories_used_tokens.npy`.
> You can override the artifact directory with `TS_SCRATCH=<dir>`, or pass `prune_vocab_pack.py` the three arguments `<blob> <layout_json> <used_tokens>`.

## 3. Compile the Baremetal Program (ts_pfrow.bin)

```bash
cd fpga/genesys2/scripts/tinystories
./build_kv.sh ts_pfrow "-DTOUT=16 -DTS_CHAT -DKV_CACHE -DKV_CACHE_DIRECT -DQ_ROW1 -DPREFILL_ROWWISE -DVOCAB_PRUNE -DRED_MAX=512 -DTILE_GAP_OFF"
# produces build/ts_pfrow.bin
```
For the meaning of the switches, see the explanation printed when `build_kv.sh` is run without arguments. **RED_MAX=512 must match the bit's s_WT_BUF_LOG2BITS=17 (512 rows).**

## 4. Synthesize the bitstream (genesys2_wtbuf17.bit)

**You must set up staging first (export the repo RTL), then synthesize.** The synthesis script `build_stage2_wtbuf17.tcl` lives in
`fpga/genesys2/scripts/tinystories/`, and reads the stage2 staging directory's `rtl.f`/`rtl/`.

```bash
# ① export RTL to stage1 (socgen), then lay out the staging into stage2 (default /mnt/c/qsoc_fpga/stage{1,2}, override with S1=/S2=)
cd fpga/genesys2/scripts
./run_stage1_bringup.sh --stage-only     # export RTL → stage1
./run_stage2.sh --stage-only             # lay out staging → stage2 (rtl.f/rtl/ + xdc + IP)
# ② copy the synthesis script into staging and synthesize (outputs genesys2_wtbuf17.bit)
cp tinystories/build_stage2_wtbuf17.tcl "$S2/"   # $S2 defaults to /mnt/c/qsoc_fpga/stage2
cd "$S2" && vivado -mode batch -source build_stage2_wtbuf17.tcl
```
**Key bit configuration** (the verilog_define in `build_stage2_wtbuf17.tcl`):
`MATRIX_TOUT_T16 EL_TOUT_T16 DISABLE_CONV DISABLE_CONVINT8 s_WT_BUF_LOG2BITS=17` (**no LSU_FIFO_FIX**).
- `s_WT_BUF_LOG2BITS=17`: weight cache 8KB→16KB (256→512 rows), fixing the KV decode long-sequence AV cache-overflow hang.
- `DISABLE_CONV/CONVINT8`: cut the convolution operators the LLM doesn't use (to free area).
- WNS must be ≥0 (measured +0.040ns passes, area not exceeded).

> The `s_WT_BUF_LOG2BITS` macro in the RTL is already in the repo (`MATRIX_defines.vh` `ifndef` defaults to 16; `matrix_group.v` / `gemm_shell.v` parameter uses it; before B4 `matrix_top.v` / `matrix_shell.v`); not adding the define = 16 with zero regression.

## 5. Program the bit + load weights + chat

The programming script `program_wtbuf17.tcl` lives in `fpga/genesys2/scripts/tinystories/`. Since 2026-09-25 it no longer carries a dev-machine default: pass the bit explicitly (`-tclargs <path>`), or set `BIT=<path>`, or set `S2=<staging dir>` — the same `S2` the build script uses. With none of the three it stops with an error instead of flashing something it guessed.

```bash
# ① program the bit
vivado -mode batch -source fpga/genesys2/scripts/tinystories/program_wtbuf17.tcl

# ② load weights (42MB ~7min) + program, one integrated script (avoids send_image zombie-hogging the serial port). Change COM port/paths to match yours.
#    allinone.py lives in fpga/genesys2/scripts/tinystories/; or use send_image.py directly:
python fpga/genesys2/scripts/send_image.py --port COM4 --baud 1000000 \
    --load models/build_ts/ts_weights_prune.bin@0x82000000 \
    --load fpga/genesys2/scripts/tinystories/build/ts_pfrow.bin@0x80000000 --go 0x80000000

# ③ chat (the program is already running, no --prog)
python fpga/genesys2/scripts/chat_tinystories.py --port COM4 --baud 1000000 --gen 300 --tok models/tinystories8m_tok
```
Type English and press Enter (e.g. `Once upon a time, a little girl.`), and the accelerator streams the continuation. On `<|endoftext|>` it stops automatically (one story finished).

## 5b. Linux User-Space Chat (ts_linux) — board-level test passed (2026-07-18)

Besides the baremetal version, the same accelerator can also run TinyStories **as a process inside a booted Linux** (`sdk/linux/examples/ts_linux.c`).
It uses the **same optimization chain** as the baremetal version (KV cache O(n) decode / row-wise prefill / Q_ROW1 / EOS stop / RED_MAX=512 / **vocabulary pruning**),
differing only in the hardware access method: CSR goes through the `/dev/aivado_operator` driver, memory is translated via `p2v()`, and the non-cached mapping removes dcache.
**It requires the same wtbuf17.bit (s_WT_BUF_LOG2BITS=17). Board-level measured at 93ms/token, coherent English stories, numerically consistent with PyTorch.**

### ① Generate weights (full _bf blob → pruned-vocab blob)

```bash
cd models
# ★you must first export --hwblob to regenerate the hardware-stream-order weights (bias folded by default, FF1 cin_pad=272).
#   ⚠trap: if tinystories8m_hw.npz is stale / mistakenly uses TS_FFN1_HWBIAS (cin_pad=256), the board outputs garbage — only periods!
#   pack has a guard (errors out on FF1 cin_pad≠272); just re-run export as it prompts.
rm -f tinystories8m_hw.npz
TS_TOUT=16 python export_tinystories.py --hwblob        # produces hw.npz with the correct cin_pad
TS_TOUT=16 python pack_ts_blob.py                       # produces build_ts/ts_weights.bin (full vocab _bf, 65MB)
TS_TOUT=16 python prune_vocab_pack.py build_ts/ts_weights.bin build_ts/ts_layout.json tinystories_used_tokens.npy
#   produces build_ts/ts_weights_prune.bin (pruned vocab 42MB, for board loading) + ts_layout_prune.h
cp build_ts/ts_weights_prune.bin /mnt/c/qsoc_fpga/stage2/ts_weights_prune_linux.bin   # copy to the board-loading machine
```
The Linux pruned-vocab layout header `sdk/linux/examples/ts_layout_prune_t16.h` is already in the repo (from the same source as the blob).

### ② Compile ts_linux into the virtual disk

```bash
cd ../sdk/linux
# pruned-vocab version (the workhorse, -DVOCAB_PRUNE) + full version for comparison, packed into disk.cpio together:
CC=~/rvlinux/toolchain/riscv32ima-linux/bin/riscv32-unknown-linux-gnu-gcc
$CC -march=rv32ima -mabi=ilp32 -O2 -static -DVOCAB_PRUNE examples/ts_linux.c -o build/disk/ts_linux -lm
$CC -march=rv32ima -mabi=ilp32 -O2 -static           examples/ts_linux.c -o build/disk/ts_linux_full -lm
python3 mkcpio.py build/disk build/disk.cpio
cp build/disk.cpio /mnt/c/qsoc_fpga/stage2/disk.cpio.bin
```

### ③ On-Board (Windows): one-click JTAG boot (recommended, no SW0 toggle / no reset)

```powershell
cd C:\qsoc_fpga\ts        # or <repo>\fpga\genesys2\scripts\tinystories\win\
python jtag_boot.py       # JTAG halt→load Linux+weights+boot (~2min)→ enter Linux terminal
```
Once inside, at the `~ #` prompt type:
```
ts_linux "Once upon a time, there was a brave knight" -gen 100   # -gen sets the token count (default 40)
ts_linux                  # interactive mode (prompt> loop, /q to quit)
ls / cd /opt / pwd        # any Linux command
```
For the Windows scripts (term/chat/jtag_boot/boot/run) and full usage, see a document that is not in this release.

> **JTAG vs UART loading**: JTAG (6MHz TCK, ~2min, no SW0/reset) is better than the UART loader (5-7min+ and requires toggling SW0);
> ★JTAG boot must `reset halt`→set PC=0x80000000→resume (resuming directly from a dirty state will prevent Linux from starting).
> UART loading fallbacks: `boot.py` (SW0 must be toggled up) or `send_image.py` (same as §5 baremetal).

> ⚠ The Linux version's KV cache is at `0x88600000`, **available only on the board** (tb simulation DRAM is only 72MB and cannot hold the overflowing cache).
> The baremetal version and the Linux version are numerically token-by-token consistent (same bit, same weights, same CSR sequence).

## 6. Capabilities / Known Boundaries

- ✅ Long sequences (gen≤~480) + long prompts (≤~496 tokens) + repeated multi-turn — **no input hangs it** (row-wise prefill + decode guard rail + expanded cache 512; verified over repeated 8 turns).
- ✅ Numerically token-by-token consistent with PyTorch host greedy decoding (within FP16 rounding).
- ⚠ Small model + greedy decoding: prompts work best when they are **complete sentences (with a period)**; gen 100-150 is enough for one story (too large will finish the story then repeat / continue a new story; on EOS it already stops automatically).

## Broken Links Now Repaired (2026-07-18)

This guide fills in the reproduction breaks that previously existed only on the windows/scratchpad side: the synthesis script `build_stage2_wtbuf17.tcl`,
the programming script `program_wtbuf17.tcl`, the board-level compilation `build_kv.sh`, and the weight loader `allinone.py` (all now under
`fpga/genesys2/scripts/tinystories/`); fixed the hardcoded paths in `pack_ts_blob.py`/`prune_vocab_pack.py`
to point at the in-repo `models/build_ts/` + `models/tinystories_used_tokens.npy`; added `requirements-tinystories.txt`.
