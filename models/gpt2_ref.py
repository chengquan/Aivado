#!/usr/bin/env python3
# gpt2_ref.py [prompt] [n_gen] -- GPT-2 small (124M) float reference forward + greedy generation.
#   Verifies our from-scratch numpy forward reproduces GPT-2 before the FP16/baremetal port.
#   GPT-2 specifics vs TinyStories (GPT-Neo): Conv1D weights (already [in,out], NO transpose),
#   attention SCALED by 1/sqrt(head_dim), causal mask, gelu_new (tanh), LN eps=1e-5, tied lm_head.
import sys, os
import numpy as np, torch
from gpt2_bpe import BPE
HERE=os.path.dirname(os.path.abspath(__file__))
PROMPT = sys.argv[1] if len(sys.argv)>1 else "The meaning of life is"
NGEN   = int(sys.argv[2]) if len(sys.argv)>2 else 30

sd=torch.load(os.path.join(HERE,"gpt2","pytorch_model.bin"), map_location="cpu")
def W(n):
    for k in (n, "transformer."+n):
        if k in sd: return sd[k].float().numpy()
    raise KeyError(n)
NE, NH, NL = 768, 12, 12; HD = NE//NH; SCALE = HD**-0.5
WTE=W("wte.weight"); WPE=W("wpe.weight")            # [50257,768], [1024,768]
print(f"GPT-2: n_embd={NE} n_head={NH} head_dim={HD} n_layer={NL} vocab={WTE.shape[0]}")

def ln(x,g,b,eps=1e-5):
    m=x.mean(-1,keepdims=True); v=x.var(-1,keepdims=True); return (x-m)/np.sqrt(v+eps)*g+b
def gelu_new(x):
    return 0.5*x*(1.0+np.tanh(0.7978845608*(x+0.044715*x**3)))
def softmax(x):
    x=x-x.max(-1,keepdims=True); e=np.exp(x); return e/e.sum(-1,keepdims=True)

def forward(ids):                                   # ids list -> logits[T, vocab]
    T=len(ids); x=WTE[ids]+WPE[:T]                   # [T,768]
    cmask=np.triu(np.ones((T,T),np.float32),1)*-1e10
    for i in range(NL):
        p=f"h.{i}."
        h=ln(x, W(p+"ln_1.weight"), W(p+"ln_1.bias"))
        qkv=h @ W(p+"attn.c_attn.weight") + W(p+"attn.c_attn.bias")   # Conv1D -> [T,2304]
        q,k,v=qkv[:,:NE],qkv[:,NE:2*NE],qkv[:,2*NE:]
        q=q.reshape(T,NH,HD).transpose(1,0,2); k=k.reshape(T,NH,HD).transpose(1,0,2); v=v.reshape(T,NH,HD).transpose(1,0,2)
        att=softmax(q@k.transpose(0,2,1)*SCALE + cmask)              # [NH,T,T] causal
        o=(att@v).transpose(1,0,2).reshape(T,NE)
        x=x + (o @ W(p+"attn.c_proj.weight") + W(p+"attn.c_proj.bias"))
        h=ln(x, W(p+"ln_2.weight"), W(p+"ln_2.bias"))
        h=gelu_new(h @ W(p+"mlp.c_fc.weight") + W(p+"mlp.c_fc.bias"))  # [T,3072]
        x=x + (h @ W(p+"mlp.c_proj.weight") + W(p+"mlp.c_proj.bias"))
    x=ln(x, W("ln_f.weight"), W("ln_f.bias"))
    return x @ WTE.T                                                  # tied lm_head [T,vocab]

bpe=BPE()
ids=bpe.encode(PROMPT)
print(f"prompt ids ({len(ids)}): {ids}")
for _ in range(NGEN):
    ids.append(int(np.argmax(forward(ids)[-1])))
print("=== generation ===")
print(bpe.decode(ids))
