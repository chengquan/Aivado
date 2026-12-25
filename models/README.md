# models/ —— The model side of the flow: DSE · codegen · weight packing · goldens

> _Part of **Aivado** — an open-source framework for rapid AI SoC generation & deployment. Repo ↔ paper map (sections, terms, numbers): a document that is not in this release._

This directory is **capability ② (analytic DSE)** plus everything that turns a trained network into
something the board can run: net specs, firmware codegen, weight blobs, and the reference
implementations the goldens come from.

> ⚠ **This is a map, not a file listing.** There are ~137 tracked files here and an exhaustive
> table would rot within a week. What follows is "what you came here to do → which file". Anything
> not listed is a one-off from a specific investigation; its own header says what it was for.
> Generated artifacts (`*.bin` weight blobs, `*.npz`) are **not** in git — see `.gitignore` and the
> per-model deployment docs for how to regenerate them.

## DSE — the paper's capability ②

| what | file |
|---|---|
| the cost model + two-phase search, and the report you read | `dse.py` |
| DSE result → synthesis defines / operator set for `aivado generate` | `dse_to_build.py` |
| HuggingFace `config.json` → net spec | `hf2net.py` (inputs in `hf_configs/`) |
| the net specs themselves (10) | `nets/*.json` |

> ⚠ **`aivado dse <net>` and `verify_calib.py` do not model the same workload** — do not compare
> their cycle counts. A net spec under `nets/` is a **whole forward pass** for the documented shape
> (`qwen05b.json` is 434 layers and includes 24 `mvm` + 24 `softmax`, i.e. attention over a context),
> so `aivado dse models/nets/qwen05b.json --objective table --ppl-tol 0.5` prints 118,349,337 cycles = 1183 ms (FP16:
> the 0.5% perplexity tolerance rules out MXINT8; since the 2026-12-09 DSE finalization the 512-bit GEMM weight loader is a default pick
> and FP16 uses it, two rows per beat, vs 122,603,545 cycles on the 256-bit path, the DSE calibration record (not in this release); without the tolerance the DSE picks MXINT8 weights on the 8-row MX array with the 512-bit read port (delivered since 2026-12-09),
> 56,206,389 cycles; without `--objective table` the spec's own `objective: request` applies, a 64-token prefill plus 64 decode
> steps -- see the DSE calibration record (not in this release)). The board figure
> everyone quotes for Qwen is **0.405 s per token**, and the thing that corresponds to it is
> `verify_calib.py`'s `qwen_decode`: **one decode step**, every layer at `token=1`, which is what the
> board's per-token counters measure (predicted 41,963,445 vs measured 40,510,668, **+3.6%**).
> Dividing the first number by the second looks like a 3x modelling error and is not one.
> (2026-09-25: written down after I nearly reported exactly that.)

**Three error tables, all recomputable offline** (all three run inside `python scripts/check_all.py`):

| script | compares | result |
|---|---|---|
| `verify_structural.py` | the **uncalibrated** analytic form vs the old `-DDSE_BENCH` point | matches the historical record |
| `verify_calib.py` | per-operator calibration vs **raw cycle counters taken on the delivered bitstreams** | per-operator max 19.8% / mean 3.6%; whole-model max 5.3% / mean 3.1% |
| `verify_hwcost.py` | the hardware-cost (LUT) model vs **12 bitstreams' post-route utilisation** | mean 0.10% / max 0.26% |

Both calibration scripts **embed their silicon measurements with provenance**, because the reports
and blobs they came from are gitignored — that is the only way a clean clone can recompute the
table. `verify_hwcost.py --check` re-reads every embedded number from the local reports when they
are present. Method and limitations: a document that is not in this release — §6 lists
what is **deliberately not** calibrated, which matters as much as the error figures.

`DSE_RAW=1` (or `DSE_CALIB=0`) returns `dse.py` to the uncalibrated path.

## Firmware codegen (JSON → C)

Two levels, so a CSR contract is written once: `gen_ops.py` turns the operator specs in `ops/*.json`
into an operator library header, `gen_firmware.py` turns a model into the `.c` that includes it, and
`gen_model.py` does both in one shot. Templates in `templates/`.

⚠ GPT-2 and Qwen use **extracted** operator headers instead: their control flow (causal masking,
RMSNorm, RoPE, INT4, elementwise modes) is real code, and embedding C inside JSON to emit C buys
nothing. That is a design decision, not an unfinished item.

⚠ **CNN and transformer firmware must be built inside WSL** via `sdk/baremetal/build_qwen.sh` —
native-Windows gcc miscompiles it and the firmware dies on the board.

## Weight packing → the blobs the board reads

`pack_*.py` (~20) produce the per-model weight blobs; `gen_*_layout.py` emit the layout JSON that
goes with them. Which blob each model needs, at which address, with which build command, is in
`deploy/<model>.json` — and `deploy/check_manifests.py` verifies those manifests (including
firmware md5) as part of `check_all.py`.

The packers are converters: they read a public model file that must already be on disk.
`python models/fetch_originals.py --all` fetches every one of them to where the scripts look and
checks the SHA-256 (list, sources and sizes: [docs/original-models.md](../docs/original-models.md)).

⚠ Segment alignment is **4 KB and not optional** for the CNN blobs: a 256-bit conv DMA burst
crossing a 4 KB page deadlocks the fabric (this is why VGG needs `vgg16_pc_t32_4k.bin`).

## References and goldens

`qwen_ref.py`, `gemma_ref.py`, `golden_gen*.py`, `ref_sum52.py` are the offline reference
implementations the board goldens are compared against.

> **The criterion must be independent of what it tests.** "Byte-identical to the previous version"
> proves nothing changed, not that it is right: MobileNetV2 read one row wrong from its very first
> version and dozens of "52 layers byte-exact" runs were self-referential. `ref_sum52.py` exists
> because of that — an integer reference recomputed offline over **all** bytes. See
> the `independent-oracle-rule` note.

Blob spot-checks: `verify_pack_*.py` (blob → forward → golden), `verify_int4_blob.py`,
`check_align.py` (4 KB alignment), `verify_words.py` (existence probe only — a few words at fixed
offsets; **not** byte-level verification, use sum32 for that).

## Training / quantisation

`train_*.py` and `*_ptq.py` produce the INT8 CNN checkpoints. These need **torch, in WSL**
(CPU build is enough) — they are the only thing here that does.
