#!/usr/bin/env python3
# pack_deit.py -- pack a DeiT/ViT (.pth state_dict) into the accelerator's FP16 F2W stream layout
#   (same reshape_f2w as export_tinystories.py) for baremetal MVM DMA-direct read. Emits a "VIT1"
#   blob (.bin) + a layout header (byte offsets). NO timm/torch model class needed — raw weights only.
#
#   Per MVM weight: reshape_f2w((chin,chout) FP16, bias folded as an extra reduction row where the
#   downstream op needs it). ViT segments per block: ln1(g,b) | qkv(192->576, bias-fold) | proj(bias)
#   | ln2 | fc1(bias-fold, GELU after) | fc2(bias). Front: patch_embed(768->D, bias) + cls + pos.
#   Tail: norm(g,b) + head(D->1000, bias).
import sys, os, json, struct
import numpy as np, torch
HERE=os.path.dirname(os.path.abspath(__file__))
PTH = sys.argv[1] if len(sys.argv)>1 else os.path.join(HERE,"deit_tiny_patch16_224.pth")
OUT = sys.argv[2] if len(sys.argv)>2 else os.path.join(HERE,"deit_tiny_hw.bin")
TOUT = int(os.environ.get("TS_TOUT","8"))

def reshape_f2w(Wt, bias=None):
    """Wt: (chin,chout) fp16 -> hardware F2W stream uint16. bias folds as an extra reduction row."""
    Wt=np.ascontiguousarray(Wt, dtype=np.float16); chin,chout=Wt.shape
    if bias is not None:
        b=np.asarray(bias,np.float16); Wt2=np.zeros((chin+1,chout),np.float16); Wt2[:chin]=Wt; Wt2[chin]=b; Wt=Wt2; chin+=1
    cout_pad=((chout+TOUT-1)//TOUT)*TOUT; chin_pad=((chin+TOUT-1)//TOUT)*TOUT
    Wp=np.zeros((chin_pad,cout_pad),np.float16); Wp[:Wt.shape[0],:chout]=Wt
    R=Wp.reshape(chin_pad, cout_pad//TOUT, TOUT).transpose(1,0,2)
    return R.reshape(-1,TOUT).view(np.uint16)

def h16(x): return np.ascontiguousarray(x, np.float16).view(np.uint16)   # raw fp16 -> uint16

sd=torch.load(PTH, map_location="cpu"); sd=sd.get("model",sd)
def W(name): return sd[name].detach().numpy().astype(np.float16)
D   = sd["cls_token"].shape[-1]; NBLK=max(int(k.split(".")[1]) for k in sd if k.startswith("blocks"))+1
NH  = {192:3,384:6,768:12}.get(D, D//64); HD=D//NH; NCLS=sd["head.weight"].shape[0]; PATCH=16
NTOK= 1 + (224//PATCH)**2                                    # 197
meta=dict(D=D, NBLK=NBLK, NH=NH, HD=HD, FFN=sd["blocks.0.mlp.fc1.weight"].shape[0], NCLS=NCLS,
          NTOK=NTOK, PATCH=PATCH, TOUT=TOUT, eps=1e-6, scale=float(HD**-0.5))
print(f"pack {os.path.basename(PTH)}: D={D} heads={NH} hd={HD} blk={NBLK} ffn={meta['FFN']} ncls={NCLS} ntok={NTOK}")

# ---- build ordered segment list (name -> uint16 payload) ----
segs=[]
def add(name, arr): segs.append((name, np.ascontiguousarray(arr).view(np.uint16).reshape(-1)))

# front: patch_embed as a linear (chin=3*16*16=768, chout=D) + bias; cls + pos raw
pe=W("patch_embed.proj.weight").reshape(D, 3*PATCH*PATCH)     # (D, 768) = (chout, chin)
add("patch_w", reshape_f2w(pe.T, bias=W("patch_embed.proj.bias")))     # chin=768 -> chout=D, bias folded
add("cls",     h16(W("cls_token").reshape(-1)))              # (D,)
add("pos",     h16(W("pos_embed").reshape(-1)))              # (NTOK*D,)
for l in range(NBLK):
    p=f"blocks.{l}."
    add(f"l{l}_ln1g", h16(W(p+"norm1.weight"))); add(f"l{l}_ln1b", h16(W(p+"norm1.bias")))
    add(f"l{l}_qkv",  reshape_f2w(W(p+"attn.qkv.weight").T, bias=W(p+"attn.qkv.bias")))   # 192->576, bias fold
    add(f"l{l}_proj", reshape_f2w(W(p+"attn.proj.weight").T, bias=W(p+"attn.proj.bias"))) # 192->192, bias fold
    add(f"l{l}_ln2g", h16(W(p+"norm2.weight"))); add(f"l{l}_ln2b", h16(W(p+"norm2.bias")))
    add(f"l{l}_fc1",  reshape_f2w(W(p+"mlp.fc1.weight").T, bias=W(p+"mlp.fc1.bias")))      # 192->768, bias fold (GELU after)
    add(f"l{l}_fc2",  reshape_f2w(W(p+"mlp.fc2.weight").T, bias=W(p+"mlp.fc2.bias")))      # 768->192, bias fold
add("normg", h16(W("norm.weight"))); add("normb", h16(W("norm.bias")))
add("head",  reshape_f2w(W("head.weight").T, bias=W("head.bias")))    # D->1000, bias fold

# ---- lay out (16-byte aligned) + write bin + json layout ----
def pad16(n): return (n+15)&~15
off=0; layout={}; body=bytearray()
for name,arr in segs:
    b=arr.tobytes(); layout[name]=dict(off=off, len=len(b))
    body+=b + b"\x00"*(pad16(off+len(b))-(off+len(b))); off=pad16(off+len(b))
open(OUT,"wb").write(body)
json.dump(dict(meta=meta, layout=layout), open(OUT.replace(".bin","_layout.json"),"w"), indent=0)
print(f"{OUT}: {len(body)/1e6:.2f} MB, {len(segs)} segs -> layout json written")
