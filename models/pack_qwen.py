#!/usr/bin/env python3
# pack_qwen.py [safetensors] [out.bin] [config.json] -- pack Qwen2.5-0.5B-Instruct into the accelerator blob.
#   W4A16 (INT4 weight-only) variant: the 7 projections/layer + lm_head are quantized to INT4
#   (symmetric, per output-channel per input-group-of-128 FP16 scale) in F2W stream order; the
#   dequant HW expands INT4->FP16 before the (unchanged) FP16 MAC array. See int4_format.py for the
#   locked byte contract (unpack_int4_hw == reshape_f2w(dequant), byte-exact). Env TS_INT4=0 -> old
#   all-FP16 blob (compat). vs FP16 blob: mvm weight bytes ~4x smaller -> ~4x less DDR traffic.
#   Bias stays FP16 (NOT folded: bias-fold makes chin=897, breaks /128 grouping) -> q/k/v bias are
#   separate FP16 segments added post-matmul on CPU. Raw FP16 embed restored for CPU token lookup
#   (blob ~535MB < 1GB window). Env: TS_TOUT (16), MAX_TOKEN (256), INT4_G (128).
import sys, os, json
import numpy as np
from st_load import SafeTensors
import int4_format as I4
HERE = os.path.dirname(os.path.abspath(__file__))
STP = sys.argv[1] if len(sys.argv) > 1 else os.path.join(HERE, "qwen", "model.safetensors")
OUT = sys.argv[2] if len(sys.argv) > 2 else os.path.join(HERE, "qwen_hw.bin")
#   可选第三个参数 = 那个 checkpoint 的 config.json(`aivado new qwen2` 传它)。
#     不给就读 models/qwen/config.json —— 只换了 safetensors 而 config 还是 models/qwen/ 那份时,维度会对不上。
CFGP = sys.argv[3] if len(sys.argv) > 3 else os.path.join(HERE, "qwen", "config.json")
TOUT   = int(os.environ.get("TS_TOUT", "16"))
MAXTOK = int(os.environ.get("MAX_TOKEN", "256"))
INT4   = os.environ.get("TS_INT4", "1") == "1"
G      = int(os.environ.get("INT4_G", "128"))
assert TOUT == I4.TOUT and G == I4.G, "TOUT/G must match int4_format"

st = SafeTensors(STP)
def W(n): return st.get(n, np.float16)                 # bf16 -> fp16
cfg = json.load(open(CFGP))
NE, NL, NH, NKV = cfg["hidden_size"], cfg["num_hidden_layers"], cfg["num_attention_heads"], cfg["num_key_value_heads"]
HD, FF, VOCAB = NE // NH, cfg["intermediate_size"], cfg["vocab_size"]
NREP, THETA, EPS = NH // NKV, cfg["rope_theta"], cfg["rms_norm_eps"]
print(f"pack qwen: NE={NE} NL={NL} NH={NH} NKV={NKV} HD={HD} FF={FF} vocab={VOCAB} TOUT={TOUT} INT4={INT4} G={G}")

def reshape_f2w(Wt, bias=None):     # FP16 F2W (compat path / non-quantized weights)
    Wt = np.ascontiguousarray(Wt, np.float16); chin, chout = Wt.shape
    if bias is not None:
        b = np.asarray(bias, np.float16); W2 = np.zeros((chin+1, chout), np.float16); W2[:chin] = Wt; W2[chin] = b; Wt = W2; chin += 1
    cout_pad = ((chout+TOUT-1)//TOUT)*TOUT; chin_pad = ((chin+TOUT-1)//TOUT)*TOUT
    Wp = np.zeros((chin_pad, cout_pad), np.float16); Wp[:Wt.shape[0], :chout] = Wt
    return Wp.reshape(chin_pad, cout_pad//TOUT, TOUT).transpose(1, 0, 2).reshape(-1, TOUT).view(np.uint16)
def h16(x): return np.ascontiguousarray(x, np.float16).view(np.uint16)

segs = []
def add(name, arr): segs.append((name, np.frombuffer(np.ascontiguousarray(arr).tobytes(), np.uint8)))

def add_proj(name, wname, bname=None):
    # INT4-quantized projection: weight (INT4 F2W) + scale (FP16 F2W) [+ FP16 bias, separate].
    Wt = W(wname).T                                              # Linear [out,in] -> (chin,chout)
    if INT4:
        body, _, _ = I4.pack_int4(Wt)   # ONE inline segment (scale-beats interleaved; driver derives Wwin/stride)
        add(name, body)
    else:
        add(name, reshape_f2w(Wt, W(bname) if bname else None))  # compat: fold bias
        return
    if bname is not None: add(name+"_b", h16(W(bname)))          # bias FP16, added on CPU post-matmul

# ---- RoPE cos/sin tables [MAXTOK,HD] (rotate_half: emb=concat(freqs,freqs)) ----
inv_freq = 1.0 / (THETA ** (np.arange(0, HD, 2, dtype=np.float64) / HD))
freqs = np.outer(np.arange(MAXTOK, dtype=np.float64), inv_freq)
emb = np.concatenate([freqs, freqs], axis=-1)
add("rope_cos", h16(np.cos(emb).reshape(-1)))
add("rope_sin", h16(np.sin(emb).reshape(-1)))
# ---- SiLU LUT (65536 fp16->fp16) ----
xf = np.arange(65536, dtype=np.uint16).view(np.float16).astype(np.float32)
with np.errstate(over="ignore", invalid="ignore"):
    silu = xf / (1.0 + np.exp(-xf))
add("silu_lut", h16(np.nan_to_num(silu, nan=0.0).reshape(-1)))
# ---- raw FP16 embed [VOCAB,NE] for CPU token lookup: INT4 ONLY (its lm_head is classifier-only).
#      FP16 reconstructs embed from the tied lm_head F2W (token_embed #else) -> DROP it here or the
#      1.26GB blob pushes lm_head past the 1GB RISC-V weight window -> garbage high-vocab logits. ----
if INT4:
    add("embed", h16(W("model.embed_tokens.weight")))
# ---- transformer layers ----
for l in range(NL):
    p = f"model.layers.{l}."
    add(f"l{l}_ln1",  h16(W(p+"input_layernorm.weight")))
    add_proj(f"l{l}_q", p+"self_attn.q_proj.weight", p+"self_attn.q_proj.bias")
    add_proj(f"l{l}_k", p+"self_attn.k_proj.weight", p+"self_attn.k_proj.bias")
    add_proj(f"l{l}_v", p+"self_attn.v_proj.weight", p+"self_attn.v_proj.bias")
    add_proj(f"l{l}_o", p+"self_attn.o_proj.weight")
    add(f"l{l}_ln2",  h16(W(p+"post_attention_layernorm.weight")))
    add_proj(f"l{l}_gate", p+"mlp.gate_proj.weight")
    add_proj(f"l{l}_up",   p+"mlp.up_proj.weight")
    add_proj(f"l{l}_down", p+"mlp.down_proj.weight")
add("lnf", h16(W("model.norm.weight")))
add_proj("lm_head", "model.embed_tokens.weight")                # tied classifier, INT4

meta = dict(NE=NE, NH=NH, NKV=NKV, HD=HD, NREP=NREP, NL=NL, FF=FF, VOCAB=VOCAB,
            TOUT=TOUT, MAXTOK=MAXTOK, eps=EPS, theta=THETA, scale=float(HD**-0.5),
            eos=cfg["eos_token_id"], bos=cfg["bos_token_id"], int4=INT4, g=G)
def pad16(n): return (n+15) & ~15
# 4KB-align every segment start (env TS_ALIGN4K=1, default on): F2W weight tiles are chin_pad*32B;
#   for the big matrices (o/gate/up cin=896, down 4864, lm_head 896 -- all 128-multiples) each tile is
#   an EXACT 4KB multiple, so a 4KB-aligned base makes every 128-beat(=4KB) weight-DMA burst 4KB-aligned
#   -> the ZynqMP PS interconnect stops splitting them at 4KB page boundaries under single-outstanding
#   -> fewer round-trips on the mvm wall (73% of decode). Blob grows <1MB (still <1GB window). q/k/v
#   fold bias -> chin_pad=912 (not 128x) so their inner tiles stay slightly off, but they're ~7% of mvm.
def pad4k(n): return (n+4095) & ~4095
ALIGN = pad4k if os.environ.get("TS_ALIGN4K", "1") == "1" else pad16
off = 0; layout = {}; body = bytearray()
for name, arr in segs:
    b = arr.tobytes(); layout[name] = dict(off=off, len=len(b))
    body += b + b"\x00"*(ALIGN(off+len(b))-(off+len(b))); off = ALIGN(off+len(b))
open(OUT, "wb").write(body)
json.dump(dict(meta=meta, layout=layout), open(OUT.replace(".bin", "_layout.json"), "w"), indent=0)
print(f"{OUT}: {len(body)/1e6:.2f} MB, {len(segs)} segs -> {OUT.replace('.bin','_layout.json')}")
