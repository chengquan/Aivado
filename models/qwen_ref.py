#!/usr/bin/env python3
# qwen_ref.py [prompt] [n_gen] -- Qwen2.5-0.5B-Instruct float reference forward + greedy generation.
#   From-scratch numpy forward (no transformers) to validate our understanding before the FP16/
#   baremetal port. Qwen2 specifics vs GPT-2: RMSNorm (no mean/beta), RoPE (rotate_half, theta 1e6),
#   SwiGLU MLP (silu(gate)*up), GQA (14 Q heads / 2 KV heads), QKV bias, tied lm_head, silu act.
#   PyTorch Linear weights are [out,in] -> y = x @ W.T + b  (GPT-2 Conv1D was [in,out], no transpose).
import sys, os, json, time
import numpy as np
from st_load import SafeTensors
from qwen_bpe import QwenBPE

HERE = os.path.dirname(os.path.abspath(__file__))
QDIR = os.path.join(HERE, "qwen")
PROMPT = sys.argv[1] if len(sys.argv) > 1 else "What is the capital of France?"
NGEN   = int(sys.argv[2]) if len(sys.argv) > 2 else 24
RAW    = "--raw" in sys.argv          # feed PROMPT verbatim (no chat template)

cfg = json.load(open(os.path.join(QDIR, "config.json")))
NE, NL, NH, NKV = cfg["hidden_size"], cfg["num_hidden_layers"], cfg["num_attention_heads"], cfg["num_key_value_heads"]
HD   = NE // NH                       # 64
NREP = NH // NKV                      # 7
FF, VOCAB = cfg["intermediate_size"], cfg["vocab_size"]
EPS, THETA = cfg["rms_norm_eps"], cfg["rope_theta"]
SCALE = HD ** -0.5
EOS = cfg["eos_token_id"]
print(f"Qwen2.5-0.5B: NE={NE} NL={NL} NH={NH} NKV={NKV} HD={HD} FF={FF} vocab={VOCAB} theta={THETA} eps={EPS}")

# ---- preload all weights into RAM as fp16 (~494MB); embed also cached as fp32 (used every token) ----
t0 = time.time()
st = SafeTensors(os.path.join(QDIR, "model.safetensors"))
WT = {n: st.get(n, np.float16) for n in st.names()}
EMB = WT["model.embed_tokens.weight"].astype(np.float32)   # [VOCAB, NE]  (tied lm_head)
def W(n): return WT[n].astype(np.float32)
print(f"weights loaded in {time.time()-t0:.1f}s  ({len(WT)} tensors)")

# ---- rope precompute ----
inv_freq = 1.0 / (THETA ** (np.arange(0, HD, 2, dtype=np.float64) / HD))    # [HD/2]
def rope_cos_sin(T):
    freqs = np.outer(np.arange(T, dtype=np.float64), inv_freq)             # [T, HD/2]
    emb = np.concatenate([freqs, freqs], axis=-1)                          # [T, HD]
    return np.cos(emb).astype(np.float32), np.sin(emb).astype(np.float32)
def rotate_half(x):
    return np.concatenate([-x[..., HD//2:], x[..., :HD//2]], axis=-1)
def apply_rope(x, cos, sin):        # x [T,nh,HD], cos/sin [T,HD]
    return x * cos[:, None, :] + rotate_half(x) * sin[:, None, :]

def rmsnorm(x, w):                  # HF computes variance in fp32
    v = np.mean(x.astype(np.float32) ** 2, axis=-1, keepdims=True)
    return (x / np.sqrt(v + EPS)) * w
def silu(x):
    return x / (1.0 + np.exp(-x))
def softmax(x):
    x = x - x.max(-1, keepdims=True); e = np.exp(x); return e / e.sum(-1, keepdims=True)

def forward(ids):                   # ids list -> logits[T, VOCAB]
    T = len(ids)
    x = EMB[ids]                                                            # [T, NE]
    cos, sin = rope_cos_sin(T)
    cmask = np.triu(np.ones((T, T), np.float32), 1) * -1e9
    for i in range(NL):
        p = f"model.layers.{i}."
        h = rmsnorm(x, W(p+"input_layernorm.weight"))
        q = h @ W(p+"self_attn.q_proj.weight").T + W(p+"self_attn.q_proj.bias")   # [T,NE]
        k = h @ W(p+"self_attn.k_proj.weight").T + W(p+"self_attn.k_proj.bias")   # [T,NKV*HD]
        v = h @ W(p+"self_attn.v_proj.weight").T + W(p+"self_attn.v_proj.bias")
        q = q.reshape(T, NH, HD); k = k.reshape(T, NKV, HD); v = v.reshape(T, NKV, HD)
        q = apply_rope(q, cos, sin); k = apply_rope(k, cos, sin)
        k = np.repeat(k, NREP, axis=1); v = np.repeat(v, NREP, axis=1)      # GQA -> [T,NH,HD]
        qh, kh, vh = q.transpose(1,0,2), k.transpose(1,0,2), v.transpose(1,0,2)
        att = softmax(qh @ kh.transpose(0,2,1) * SCALE + cmask)             # [NH,T,T] causal
        o = (att @ vh).transpose(1,0,2).reshape(T, NE)
        x = x + o @ W(p+"self_attn.o_proj.weight").T                        # o_proj: no bias
        h = rmsnorm(x, W(p+"post_attention_layernorm.weight"))
        h = (silu(h @ W(p+"mlp.gate_proj.weight").T) * (h @ W(p+"mlp.up_proj.weight").T))
        x = x + h @ W(p+"mlp.down_proj.weight").T                           # SwiGLU
    x = rmsnorm(x, W("model.norm.weight"))
    return x @ EMB.T                                                        # tied lm_head [T,VOCAB]

bpe = QwenBPE()

def generate(prompt, ngen, raw=False, verbose=True):
    ids = bpe.encode(prompt if raw else bpe.apply_chat(prompt))
    plen = len(ids); gen = []
    if verbose:
        print(f"prompt ({'raw' if raw else 'chat'}) ids [{plen}]: {ids[:40]}{' ...' if plen>40 else ''}")
    for step in range(ngen):
        t = time.time()
        nxt = int(np.argmax(forward(ids)[-1]))
        ids.append(nxt); gen.append(nxt)
        if verbose:
            print(f"  step {step:2d}: token {nxt:6d} {bpe.decode([nxt])!r}  ({time.time()-t:.1f}s)")
        if nxt == EOS: break
    return ids[:plen], gen

if __name__ == "__main__":
    _, gen = generate(PROMPT, NGEN, raw=RAW)
    print("=== generation ===")
    print(bpe.decode(gen))
