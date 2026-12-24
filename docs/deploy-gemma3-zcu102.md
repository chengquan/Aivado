<!-- PRIMARY-HALF: zh -->
# Gemma-3-270M on ZCU102 — the 7th board-verified model (post-paper)

> **TL;DR (2026-09-04/05)**: Gemma-3-270M runs real inference on the ZCU102 through the **same
> framework flow as the paper's 6 models** (spec → DSE → transformer 16×16 → **reuse the DeiT bit, no
> re-synthesis** → JTAG weights → board). Greedy output: Count prompt **byte-exact 8/8 vs the fp32 HF
> golden**; France → " Paris. …the most visited city…" (coherent). KV-cache decode **~2.25 tok/s** (445 ms/tok) on `zcu102_deit_from_src_mo.bit`. Kept **clean FP16** (INT4 is HW-feasible via the `int4_en` CSR but
> rejected: quality over speed). **Not one of the paper's seven workloads** — added after, to show the flow generalizes.
>
> **fp16 floor (key finding)**: Gemma's residual stream runs near the fp16 ceiling (~55 000; fp16 spacing
> there = 32). PyTorch's own `torch.float16` forward returns **all-zeros** (activations overflow), while
> this board — also fp16 — produces coherent output and matches fp32 golden on clear-margin prompts →
> the board is a *better-than-reference* fp16 Gemma. Near-tie tokens (0.054-logit gaps) flip vs fp32 —
> intrinsic fp16 rounding, unclosable without a >fp16 datapath; bf16 golden == fp32 golden here.
