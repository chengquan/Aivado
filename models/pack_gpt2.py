#!/usr/bin/env python3
# pack_gpt2.py [bin_dir] [out.bin] -- pack GPT-2 small into the accelerator's FP16 F2W blob.
#   Like pack_deit.py but GPT-2-specific: weights are nn.Conv1D -> already [in,out] (chin,chout),
#   so NO transpose (DeiT/Linear needed .T). Embeddings wte/wpe stored raw for CPU lookup; lm_head
#   is tied (wte^T) packed as F2W (wte_hw). Attention scale 1/sqrt(head_dim) handled in baremetal.
import sys, os, json
import numpy as np, torch
HERE=os.path.dirname(os.path.abspath(__file__))
BIN = sys.argv[1] if len(sys.argv)>1 else os.path.join(HERE,"gpt2","pytorch_model.bin")
OUT = sys.argv[2] if len(sys.argv)>2 else os.path.join(HERE,"gpt2_hw.bin")
TOUT=int(os.environ.get("TS_TOUT","8"))

def reshape_f2w(Wt, bias=None):     # Wt:(chin,chout) fp16 -> F2W stream uint16; bias -> extra reduction row
    Wt=np.ascontiguousarray(Wt,np.float16); chin,chout=Wt.shape
    if bias is not None:
        b=np.asarray(bias,np.float16); W2=np.zeros((chin+1,chout),np.float16); W2[:chin]=Wt; W2[chin]=b; Wt=W2; chin+=1
    cout_pad=((chout+TOUT-1)//TOUT)*TOUT; chin_pad=((chin+TOUT-1)//TOUT)*TOUT
    Wp=np.zeros((chin_pad,cout_pad),np.float16); Wp[:Wt.shape[0],:chout]=Wt
    return Wp.reshape(chin_pad,cout_pad//TOUT,TOUT).transpose(1,0,2).reshape(-1,TOUT).view(np.uint16)
def h16(x): return np.ascontiguousarray(x,np.float16).view(np.uint16)

sd=torch.load(BIN, map_location="cpu")
def W(n):
    for k in (n,"transformer."+n):
        if k in sd: return sd[k].detach().numpy().astype(np.float16)
    raise KeyError(n)
NE,NH,NL=768,12,12; HD=NE//NH; VOCAB=W("wte.weight").shape[0]; FFN=4*NE
meta=dict(NE=NE,NH=NH,HD=HD,NL=NL,FFN=FFN,VOCAB=VOCAB,NCTX=1024,TOUT=TOUT,eps=1e-5,scale=float(HD**-0.5))
print(f"pack gpt2: NE={NE} NH={NH} hd={HD} NL={NL} ffn={FFN} vocab={VOCAB}")

segs=[]
def add(name,arr): segs.append((name,np.ascontiguousarray(arr).view(np.uint16).reshape(-1)))
add("wte", h16(W("wte.weight").reshape(-1)))         # [VOCAB,NE] raw (embed lookup)
add("wpe", h16(W("wpe.weight").reshape(-1)))         # [NCTX,NE] raw (positional)
for l in range(NL):
    p=f"h.{l}."
    add(f"l{l}_ln1g", h16(W(p+"ln_1.weight"))); add(f"l{l}_ln1b", h16(W(p+"ln_1.bias")))
    add(f"l{l}_qkv",  reshape_f2w(W(p+"attn.c_attn.weight"), bias=W(p+"attn.c_attn.bias")))  # Conv1D [768,2304], no .T
    add(f"l{l}_proj", reshape_f2w(W(p+"attn.c_proj.weight"), bias=W(p+"attn.c_proj.bias")))  # [768,768]
    add(f"l{l}_ln2g", h16(W(p+"ln_2.weight"))); add(f"l{l}_ln2b", h16(W(p+"ln_2.bias")))
    add(f"l{l}_fc1",  reshape_f2w(W(p+"mlp.c_fc.weight"),   bias=W(p+"mlp.c_fc.bias")))       # [768,3072]
    add(f"l{l}_fc2",  reshape_f2w(W(p+"mlp.c_proj.weight"), bias=W(p+"mlp.c_proj.bias")))     # [3072,768]
add("lnfg", h16(W("ln_f.weight"))); add("lnfb", h16(W("ln_f.bias")))
add("wte_hw", reshape_f2w(W("wte.weight").T))        # lm_head = x @ wte^T (tied, no bias)

# Segment starts are 64-byte aligned: the GEMM wide intake (ACC_GEMM_WT_RD512, two weight rows per 512-bit beat)
#   only takes a 512-bit read whose base is 64 B aligned (misaligned ops fall back to one row per beat).
#   Every GPT-2 segment length is already a multiple of 64 B, so this is byte-identical to the old 16-byte padding
#   (gpt2_hw.bin / gpt2_hw16.bin unchanged; checked from the layout json 2026-12-09).
def pad64(n): return (n+63)&~63
off=0; layout={}; body=bytearray()
for name,arr in segs:
    b=arr.tobytes(); layout[name]=dict(off=off,len=len(b))
    assert off % 64 == 0, name
    body+=b+b"\x00"*(pad64(off+len(b))-(off+len(b))); off=pad64(off+len(b))
open(OUT,"wb").write(body)
json.dump(dict(meta=meta,layout=layout), open(OUT.replace(".bin","_layout.json"),"w"), indent=0)
print(f"{OUT}: {len(body)/1e6:.2f} MB, {len(segs)} segs -> layout json written")
