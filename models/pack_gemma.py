#!/usr/bin/env python3
# pack_gemma.py [safetensors] [out.bin] -- pack Gemma-3-270m into the accelerator FP16 blob + emit
#   gemma_layout.h for acc_gemma.c.  ALL-FP16 (no INT4): the F2W MVM array is FP16, so weights are
#   stored as F2W-reshaped FP16 tiles (reshape_f2w, same tile order as pack_qwen/gpt2).
#
#   Gemma-3 vs Qwen packing differences:
#     * NO projection bias (attention_bias=false) -> weights packed raw, no bias-fold row.
#     * RMSNorm gamma stored as (1 + weight): Gemma RMSNorm scales by (1+w); baking it here keeps
#       both the HW LN op (gamma*normed) and the cpu_rmsnorm fallback byte-identical to gemma_ref.
#     * 4 norms/layer: input / post_attention / pre_feedforward / post_feedforward (each [D]).
#     * QK-norm: per-layer q_norm/k_norm gammas over HD (=256), applied per-head before RoPE.
#     * DUAL RoPE tables: global (theta 1e6, used by full-attention layers) + local (base 1e4, sliding
#       layers). cos/sin each [MAXTOK,HD]. Layer->table picked in firmware by layer_types.
#     * NO SiLU LUT: GeGLU's GELU is the matrix engine's FUSED tanh-GELU (head_cfg bit24, ELEM_GELU
#       bit -- the DeiT/GPT-2 bit already has it), so no activation table is baked.
#     * embed: NOT stored raw -- reconstructed in firmware from the tied lm_head F2W (embed = lm_head),
#       then scaled by sqrt(D) at gather (Gemma input-embedding normalizer). Saves ~335MB.
#   Env: TS_TOUT (16), MAX_TOKEN (64).
import sys, os, json
import numpy as np
from st_load import SafeTensors
HERE = os.path.dirname(os.path.abspath(__file__))
STP = sys.argv[1] if len(sys.argv) > 1 else os.path.join(HERE, "gemma", "model.safetensors")
OUT = sys.argv[2] if len(sys.argv) > 2 else os.path.join(HERE, "gemma_hw.bin")
TOUT   = int(os.environ.get("TS_TOUT", "16"))
MAXTOK = int(os.environ.get("MAX_TOKEN", "64"))

st = SafeTensors(STP)
def W(n): return st.get(n, np.float16)                     # bf16 -> fp16
cfg = json.load(open(os.path.join(HERE, "gemma", "config.json")))
D, I, L = cfg["hidden_size"], cfg["intermediate_size"], cfg["num_hidden_layers"]
HQ, HKV, HD = cfg["num_attention_heads"], cfg["num_key_value_heads"], cfg["head_dim"]
VOCAB, EPS = cfg["vocab_size"], cfg["rms_norm_eps"]
THETA_G, THETA_L = cfg["rope_theta"], cfg["rope_local_base_freq"]
SW, LTYPES = cfg["sliding_window"], cfg["layer_types"]
QD, KVD, NREP = HQ*HD, HKV*HD, HQ//HKV
SCALE = float(cfg["query_pre_attn_scalar"]) ** -0.5
SLIDING = [1 if t == "sliding_attention" else 0 for t in LTYPES]
print(f"pack gemma: D={D} I={I} L={L} HQ={HQ} HKV={HKV} HD={HD} QD={QD} KVD={KVD} "
      f"vocab={VOCAB} scale={SCALE:.5f} TOUT={TOUT} MAXTOK={MAXTOK}")

def reshape_f2w(Wt):                                       # (chin,chout) FP16 -> F2W tile stream
    Wt = np.ascontiguousarray(Wt, np.float16); chin, chout = Wt.shape
    cout_pad = ((chout+TOUT-1)//TOUT)*TOUT; chin_pad = ((chin+TOUT-1)//TOUT)*TOUT
    Wp = np.zeros((chin_pad, cout_pad), np.float16); Wp[:chin, :chout] = Wt
    return Wp.reshape(chin_pad, cout_pad//TOUT, TOUT).transpose(1, 0, 2).reshape(-1, TOUT).view(np.uint16)
def h16(x): return np.ascontiguousarray(x, np.float16).view(np.uint16)

segs = []
def add(name, arr): segs.append((name, np.frombuffer(np.ascontiguousarray(arr).tobytes(), np.uint8)))
def add_proj(name, wname): add(name, reshape_f2w(W(wname).T.astype(np.float16)))    # Linear [out,in]->(in,out)
def add_gamma(name, wname):                                # RMSNorm gamma stored as (1 + weight) FP16
    add(name, h16((1.0 + W(wname).astype(np.float32)).astype(np.float16)))

# ---- dual RoPE cos/sin [MAXTOK,HD] (rotate_half: emb=concat(freqs,freqs)) ----
def rope(theta):
    inv = 1.0 / (theta ** (np.arange(0, HD, 2, dtype=np.float64) / HD))
    emb = np.concatenate([np.outer(np.arange(MAXTOK, dtype=np.float64), inv)] * 2, axis=-1)
    return np.cos(emb).reshape(-1), np.sin(emb).reshape(-1)
cg, sg = rope(THETA_G); cl, sl = rope(THETA_L)
add("rope_cos_g", h16(cg)); add("rope_sin_g", h16(sg))
add("rope_cos_l", h16(cl)); add("rope_sin_l", h16(sl))

# ---- tanh-GELU LUT (65536 FP16->FP16): the bit's HW GELU is a 2nd-order erf-poly whose error flips
#      Gemma tokens; this table is byte-faithful to gelu_pytorch_tanh (firmware does a pure table load). ----
xf = np.arange(65536, dtype=np.uint16).view(np.float16).astype(np.float32)
with np.errstate(over="ignore", invalid="ignore"):
    g = 0.5*xf*(1.0+np.tanh(0.7978845608028654*(xf+0.044715*xf**3)))
add("gelu_lut", h16(np.nan_to_num(g, nan=0.0)))

# ---- transformer layers (NO bias; 4 norms; q/k norm over HD) ----
for l in range(L):
    p = f"model.layers.{l}."
    add_gamma(f"l{l}_ln_in",   p+"input_layernorm.weight")
    add_gamma(f"l{l}_qn",      p+"self_attn.q_norm.weight")
    add_gamma(f"l{l}_kn",      p+"self_attn.k_norm.weight")
    add_gamma(f"l{l}_ln_pa",   p+"post_attention_layernorm.weight")
    add_gamma(f"l{l}_ln_pf",   p+"pre_feedforward_layernorm.weight")
    add_gamma(f"l{l}_ln_po",   p+"post_feedforward_layernorm.weight")
    add_proj(f"l{l}_q",    p+"self_attn.q_proj.weight")    # [QD,D]
    add_proj(f"l{l}_k",    p+"self_attn.k_proj.weight")    # [KVD,D]
    add_proj(f"l{l}_v",    p+"self_attn.v_proj.weight")    # [KVD,D]
    add_proj(f"l{l}_o",    p+"self_attn.o_proj.weight")    # [D,QD]
    add_proj(f"l{l}_gate", p+"mlp.gate_proj.weight")       # [I,D]
    add_proj(f"l{l}_up",   p+"mlp.up_proj.weight")         # [I,D]
    add_proj(f"l{l}_down", p+"mlp.down_proj.weight")       # [D,I]
add_gamma("lnf", "model.norm.weight")
add_proj("lm_head", "model.embed_tokens.weight")          # tied classifier [VOCAB,D] -> F2W; also = embed

# ---- lay out: 4KB-align every segment (weight DMA bursts stay page-aligned) ----
def pad4k(n): return (n+4095) & ~4095
off = 0; layout = {}; body = bytearray()
for name, arr in segs:
    b = arr.tobytes(); layout[name] = off
    body += b + b"\x00"*(pad4k(off+len(b))-(off+len(b))); off = pad4k(off+len(b))
open(OUT, "wb").write(body)
json.dump(dict(off=layout, D=D, QD=QD, KVD=KVD, HD=HD, L=L, HQ=HQ, HKV=HKV, NREP=NREP,
               FFN=I, VOCAB=VOCAB, MAXTOK=MAXTOK, TOUT=TOUT, scale=SCALE, sliding=SLIDING,
               eps=EPS, theta_g=THETA_G, theta_l=THETA_L, sw=SW),
          open(OUT.replace(".bin", "_layout.json"), "w"))
print(f"{OUT}: {len(body)/1e6:.2f} MB, {len(segs)} segs")

# ---- emit gemma_layout.h ----
def arr(name, key_fmt):
    return "{ " + ", ".join(f"{layout[key_fmt.format(l=l)]}u" for l in range(L)) + " }"
H = os.path.join(HERE, "..", "sdk", "baremetal", "examples", "gemma_layout.h")
with open(H, "w") as f:
    f.write("// AUTO-GENERATED by pack_gemma.py -- weight byte offsets + dims for acc_gemma.c\n")
    f.write("#ifndef GEMMA_LAYOUT_H\n#define GEMMA_LAYOUT_H\n")
    f.write(f"#define D       {D}\n#define QD      {QD}\n#define KVD     {KVD}\n")
    f.write(f"#define NBLK    {L}\n#define NH      {HQ}\n#define NKV     {HKV}\n#define NREP    {NREP}\n")
    f.write(f"#define HD      {HD}\n#define FFN     {I}\n#define VOCAB   {VOCAB}\n")
    f.write(f"#define MAXTOK  {MAXTOK}\n#define EOS_ID  {cfg['eos_token_id']}\n#define BOS_ID  {cfg['bos_token_id']}\n")
    f.write(f"#define RMS_EPS {EPS:.8e}f\n#define SW_WIN  {SW}\n")
    f.write(f"#define EMB_SCALE {float(D)**0.5:.9f}f   // sqrt(D)\n")
    f.write(f"#define QSCALE_LOG2 4   // query_pre_attn_scalar^-.5 = 256^-.5 = 2^-4 (exact FP16 exp shift)\n")
    f.write(f"#define WT_BLOB_BASE 0xC0000000u\n#define A_BASE   0x85000000u\n#define A_STRIDE 0x100000u\n")
    f.write("static const unsigned char SLIDING[NBLK] = { " + ", ".join(str(s) for s in SLIDING) + " };\n")
    f.write(f"#define OFF_ROPE_COS_G {layout['rope_cos_g']}u\n#define OFF_ROPE_SIN_G {layout['rope_sin_g']}u\n")
    f.write(f"#define OFF_ROPE_COS_L {layout['rope_cos_l']}u\n#define OFF_ROPE_SIN_L {layout['rope_sin_l']}u\n")
    f.write(f"#define OFF_GELU_LUT {layout['gelu_lut']}u\n")
    f.write(f"#define OFF_LNF   {layout['lnf']}u\n#define OFF_LM_HEAD {layout['lm_head']}u\n")
    for nm, key in [("OFF_LN_IN","l{l}_ln_in"),("OFF_QN","l{l}_qn"),("OFF_KN","l{l}_kn"),
                    ("OFF_LN_PA","l{l}_ln_pa"),("OFF_LN_PF","l{l}_ln_pf"),("OFF_LN_PO","l{l}_ln_po"),
                    ("OFF_Q","l{l}_q"),("OFF_K","l{l}_k"),("OFF_V","l{l}_v"),("OFF_O","l{l}_o"),
                    ("OFF_GATE","l{l}_gate"),("OFF_UP","l{l}_up"),("OFF_DOWN","l{l}_down")]:
        f.write(f"static const unsigned {nm}[NBLK] = {arr(nm, key)};\n")
    f.write("#endif // GEMMA_LAYOUT_H\n")
print(f"wrote {os.path.normpath(H)}")
