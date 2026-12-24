#!/usr/bin/env python3
# quant_test_qwen.py -- W4A16 accuracy gate: quantize Qwen projection weights to INT4 (symmetric,
#   per-output-channel per-input-group scales, dequant back to FP16) and check the reference forward
#   still produces the golden greedy sequence. This is the CHEAP gate before any RTL/synth/board work:
#   if INT4 breaks " Paris" in numpy, W4A16 is a no-go; if it holds, we know the group size to bake HW.
#   Models exactly what the HW would do: MAC sees FP16 act x FP16(dequant INT4 weight); acts stay FP16.
import numpy as np, time
import qwen_ref as R   # importing runs the fp16 weight load (WT dict + EMB fp32) once

GOLDEN = [12095, 13, 1084, 374, 279, 7772, 3283, 304]     # RAW "The capital of France is" greedy
RAW_IDS = [785, 6722, 315, 9625, 374]
PROJ = ["self_attn.q_proj.weight","self_attn.k_proj.weight","self_attn.v_proj.weight",
        "self_attn.o_proj.weight","mlp.gate_proj.weight","mlp.up_proj.weight","mlp.down_proj.weight"]

def quant_int4_sym(Wt, group):
    # Wt [out,in] fp32 -> dequant fp16, symmetric INT4 (-8..7), per (out-channel, in-group) scale.
    W = np.asarray(Wt, np.float32); out, inn = W.shape
    Wq = W.copy()
    for s in range(0, inn, group):
        e = min(s+group, inn); blk = W[:, s:e]
        scale = np.abs(blk).max(1, keepdims=True) / 7.0
        scale[scale == 0] = 1.0
        Wq[:, s:e] = np.round(blk/scale).clip(-8, 7) * scale
    return Wq.astype(np.float16).astype(np.float32)   # HW stores dequant as fp16

# snapshot pristine fp16 weights we mutate, so configs are independent
_orig = {n: np.array(R.WT[n]) for i in range(R.NL) for n in [f"model.layers.{i}.{s}" for s in PROJ]}
_orig["model.embed_tokens.weight"] = np.array(R.WT["model.embed_tokens.weight"])
_orig_EMB = np.array(R.EMB)

def restore():
    for n, v in _orig.items(): R.WT[n] = np.array(v)
    R.EMB = np.array(_orig_EMB)

def apply_quant(group, quant_embed):
    restore()
    for i in range(R.NL):
        p = f"model.layers.{i}."
        for s in PROJ:
            n = p+s; R.WT[n] = quant_int4_sym(R.WT[n].astype(np.float32), group).astype(np.float16)
    if quant_embed:
        Wq = quant_int4_sym(_orig["model.embed_tokens.weight"].astype(np.float32), group)
        R.WT["model.embed_tokens.weight"] = Wq.astype(np.float16)
        R.EMB = Wq.astype(np.float32)        # both embed-lookup AND lm_head classifier see INT4

def run_greedy(n=8):
    ids = list(RAW_IDS); gen = []
    for _ in range(n):
        gen.append(int(np.argmax(R.forward(ids)[-1]))); ids.append(gen[-1])
    return gen

def report(tag, gen):
    m = sum(1 for a, b in zip(gen, GOLDEN) if a == b)
    txt = R.bpe.decode(gen)
    print(f"{tag:34s} first={gen[0]:6d} match={m}/8  seq={gen}  {txt!r}")

if __name__ == "__main__":
    print("=== W4A16 INT4 accuracy gate (RAW 'The capital of France is') ===")
    print(f"golden: {GOLDEN}  {R.bpe.decode(GOLDEN)!r}\n")
    restore(); report("baseline (fp16, no quant)", run_greedy())
    for g in (128, 64, 32):
        apply_quant(g, quant_embed=False); report(f"proj-only INT4 g{g} (embed fp16)", run_greedy())
        apply_quant(g, quant_embed=True);  report(f"proj+embed INT4 g{g} (all)", run_greedy())
