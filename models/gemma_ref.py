#!/usr/bin/env python3
# gemma_ref.py [prompt] [n_gen] -- Gemma-3-270m float reference forward + greedy generation.
#   From-scratch numpy forward (no transformers model) to lock our understanding of the arch before the
#   FP16/baremetal port -- must reproduce the HF greedy golden (gemma_golden.json) token-for-token.
#   Gemma-3 specifics vs Qwen2: (1) RMSNorm scales by (1+weight) not weight; (2) embed x sqrt(hidden);
#   (3) QK-norm = RMSNorm on each head's HD vector before RoPE; (4) query scale = query_pre_attn_scalar^-.5;
#   (5) GQA 4Q/1KV; (6) dual RoPE -- sliding layers use local base 1e4, full layers global 1e6;
#   (7) sliding-window(512) mask on 5/6 layers (no-op for T<=512); (8) GeGLU = gelu_tanh(gate)*up;
#   (9) 4 RMSNorms/layer (in/post-attn/pre-ffn/post-ffn); (10) tied lm_head, no proj bias, no softcap.
import sys, os, json, time
import numpy as np
from st_load import SafeTensors

HERE = os.path.dirname(os.path.abspath(__file__))
GDIR = os.path.join(HERE, "gemma")
PROMPT = sys.argv[1] if len(sys.argv) > 1 else "The capital of France is"
NGEN   = int(sys.argv[2]) if len(sys.argv) > 2 else 16

cfg = json.load(open(os.path.join(GDIR, "config.json")))
D, I, L = cfg["hidden_size"], cfg["intermediate_size"], cfg["num_hidden_layers"]
HQ, HKV, HD = cfg["num_attention_heads"], cfg["num_key_value_heads"], cfg["head_dim"]
VOCAB, EPS = cfg["vocab_size"], cfg["rms_norm_eps"]
THETA_G, THETA_L = cfg["rope_theta"], cfg["rope_local_base_freq"]
SW = cfg["sliding_window"]; LTYPES = cfg["layer_types"]
NREP = HQ // HKV
SCALE = float(cfg["query_pre_attn_scalar"]) ** -0.5           # 256^-0.5 = 1/16
EOS = cfg["eos_token_id"]
print(f"Gemma3-270m: D={D} I={I} L={L} HQ={HQ} HKV={HKV} HD={HD} vocab={VOCAB} "
      f"scale={SCALE:.5f} theta_g={THETA_G} theta_l={THETA_L} sw={SW}")

st = SafeTensors(os.path.join(GDIR, "model.safetensors"))
WT = {n: st.get(n, np.float32) for n in st.names()}
EMB = WT["model.embed_tokens.weight"]                          # [VOCAB, D] (tied lm_head)
def W(n): return WT[n]

def rmsnorm(x, w):                                             # Gemma: normed * (1 + w), var in fp32
    v = np.mean(x.astype(np.float32) ** 2, axis=-1, keepdims=True)
    return (x / np.sqrt(v + EPS)) * (1.0 + w)
def rope_tab(T, theta):
    inv = 1.0 / (theta ** (np.arange(0, HD, 2, dtype=np.float64) / HD))
    emb = np.concatenate([np.outer(np.arange(T), inv)] * 2, axis=-1)
    return np.cos(emb).astype(np.float32), np.sin(emb).astype(np.float32)
def rot_half(x): return np.concatenate([-x[..., HD//2:], x[..., :HD//2]], axis=-1)
def apply_rope(x, cs, sn): return x * cs[:, None, :] + rot_half(x) * sn[:, None, :]
def gelu_tanh(x): return 0.5 * x * (1.0 + np.tanh(0.7978845608028654 * (x + 0.044715 * x**3)))
def softmax(x):
    x = x - x.max(-1, keepdims=True); e = np.exp(x); return e / e.sum(-1, keepdims=True)

def forward(ids):
    T = len(ids)
    x = EMB[ids] * (D ** 0.5)                                  # embed scale sqrt(640)
    cg, sg = rope_tab(T, THETA_G); cl, sl = rope_tab(T, THETA_L)
    ii = np.arange(T)
    causal = np.triu(np.ones((T, T), np.float32), 1) * -1e9
    sliding = causal + (ii[None, :] <= (ii[:, None] - SW)).astype(np.float32) * -1e9
    for i in range(L):
        p = f"model.layers.{i}."
        sld = LTYPES[i] == "sliding_attention"
        cs, sn = (cl, sl) if sld else (cg, sg)
        mask = sliding if sld else causal
        res = x
        h = rmsnorm(x, W(p+"input_layernorm.weight"))
        q = (h @ W(p+"self_attn.q_proj.weight").T).reshape(T, HQ, HD)
        k = (h @ W(p+"self_attn.k_proj.weight").T).reshape(T, HKV, HD)
        v = (h @ W(p+"self_attn.v_proj.weight").T).reshape(T, HKV, HD)
        q = rmsnorm(q, W(p+"self_attn.q_norm.weight"))         # QK-norm (per-head HD)
        k = rmsnorm(k, W(p+"self_attn.k_norm.weight"))
        q = apply_rope(q, cs, sn); k = apply_rope(k, cs, sn)
        k = np.repeat(k, NREP, axis=1); v = np.repeat(v, NREP, axis=1)   # GQA
        qh, kh, vh = q.transpose(1,0,2), k.transpose(1,0,2), v.transpose(1,0,2)
        att = softmax(qh @ kh.transpose(0,2,1) * SCALE + mask)
        o = (att @ vh).transpose(1,0,2).reshape(T, HQ*HD)
        o = o @ W(p+"self_attn.o_proj.weight").T
        x = res + rmsnorm(o, W(p+"post_attention_layernorm.weight"))
        res = x
        h = rmsnorm(x, W(p+"pre_feedforward_layernorm.weight"))
        g = gelu_tanh(h @ W(p+"mlp.gate_proj.weight").T) * (h @ W(p+"mlp.up_proj.weight").T)
        h = g @ W(p+"mlp.down_proj.weight").T
        x = res + rmsnorm(h, W(p+"post_feedforward_layernorm.weight"))
    x = rmsnorm(x, W("model.norm.weight"))
    return x @ EMB.T                                           # tied lm_head [T, VOCAB]

def generate(ids0, ngen):
    ids = list(ids0); gen = []
    for _ in range(ngen):
        nxt = int(np.argmax(forward(ids)[-1]))
        ids.append(nxt); gen.append(nxt)
        if nxt == EOS: break
    return gen

if __name__ == "__main__":
    gold = json.load(open(os.path.join(HERE, "gemma_golden.json")))
    npass = 0
    for prompt, g in gold.items():
        ids0 = g["input_ids"]
        fa = int(np.argmax(forward(ids0)[-1]))
        gen = generate(ids0, len(g["greedy"]))
        ok_fa = (fa == g["first_argmax"]); ok_gen = (gen == g["greedy"])
        npass += ok_fa and ok_gen
        print(f"\n## {prompt!r}\n  first_argmax ref={fa} golden={g['first_argmax']} {'OK' if ok_fa else 'MISMATCH'}")
        print(f"  greedy ref   ={gen}")
        print(f"  greedy golden={g['greedy']}  {'OK' if ok_gen else 'MISMATCH'}")
    print(f"\n=== gemma_ref vs HF golden: {npass}/{len(gold)} cases match ===")
