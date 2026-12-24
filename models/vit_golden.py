#!/usr/bin/env python3
# vit_golden.py -- FP16 golden for the baremetal DeiT/ViT (acc_deit.c) board bring-up.
#   Computes the forward in the accelerator's datapath: FP16 activations between ops,
#   float32 accumulate WITHIN each matmul then round to FP16, hardware 2nd-order GELU
#   poly, 1/sqrt(head_dim) attention scale, softmax float exp->FP16. NOT bit-exact
#   (hw uses FP20 internals); compared on-board with a tolerance, per the handoff.
#
#   Emits:
#     <model>_x0.bin        embedded input tokens [NTOK,D] in feat layout (board @A_ACT)
#     stdout / <model>_golden.txt : per-stage sample values (tokens 0/1/196, ch 0..7)
#       for block 0 + every block output + final top-5, as (float | fp16-hex) for
#       diffing against acc_deit.c -DDEIT_DIAG UART dumps.
import sys, os, json
import numpy as np, torch, torch.nn.functional as F
from PIL import Image
HERE=os.path.dirname(os.path.abspath(__file__))
PTH  = sys.argv[1] if len(sys.argv)>1 else os.path.join(HERE,"deit_tiny_patch16_224.pth")
IMG  = sys.argv[2] if len(sys.argv)>2 else os.path.join(HERE,"test_dog.jpg")
STEM = os.path.basename(PTH).replace(".pth","")
TOUT=8; PIX=16

def h(x):   # round to FP16 (numpy), keep as fp16 array
    return np.asarray(x,np.float32).astype(np.float16)
def f(x):   # fp16 -> float32 for accumulation
    return np.asarray(x,np.float16).astype(np.float32)
def hexes(v):  # fp16 value -> "0x____"
    return "0x%04x"%int(np.asarray(v,np.float16).view(np.uint16))

sd=torch.load(PTH, map_location="cpu"); sd=sd.get("model",sd)
def W(n): return sd[n].detach().numpy().astype(np.float32)
D   = sd["cls_token"].shape[-1]
NBLK= max(int(k.split(".")[1]) for k in sd if k.startswith("blocks"))+1
NH  = {192:3,384:6,768:12}.get(D, D//64); HD=D//NH; P=16
FFN = sd["blocks.0.mlp.fc1.weight"].shape[0]; NCLS=sd["head.weight"].shape[0]
NTOK= 1+(224//P)**2
SCALE = HD**-0.5
print(f"# {STEM}: D={D} NH={NH} HD={HD} FFN={FFN} blk={NBLK} ncls={NCLS} ntok={NTOK} scale={SCALE}")

# ---------- hardware 2nd-order GELU poly (== cpu_gelu_inplace / s_GELU.v) ----------
def hw_gelu(x):
    z=x*0.70710678; az=np.abs(z); sgn=np.sign(z)
    az=np.minimum(az,1.769); u=az-1.769
    Lp=-0.2888*u*u+1.0; L=sgn*Lp; g=0.5*(1.0+L)
    return x*g

# ---------- FP16 matmul: y = x@Wt + b, accumulate float, round FP16 ----------
def mvm(x_fp16, Wt, b):        # x:[T,cin] fp16, Wt:[cin,cout], b:[cout]
    y = f(x_fp16) @ f(Wt) + f(b)
    return h(y)

def ln(x_fp16, g, b, eps=1e-6):
    x=f(x_fp16); m=x.mean(-1,keepdims=True); v=x.var(-1,keepdims=True)  # biased
    y=(x-m)/np.sqrt(v+eps)*f(g)+f(b)
    return h(y)

def softmax_rows(s_fp16):      # s:[T,T] fp16 -> fp16
    s=f(s_fp16); s=s-s.max(-1,keepdims=True)
    e=np.exp(s); p=e/e.sum(-1,keepdims=True)
    return h(p)

# ---------- preprocess (VIT_PREP=deit: ImageNet mean/std + crop 0.875; augreg: 0.5/0.5 + crop 0.9)
#   timm augreg ViT (e.g. vit_small_patch16_224.augreg_*) needs augreg; DeiT uses deit (default). ----
PREP=os.environ.get("VIT_PREP","deit")
if PREP=="augreg":
    MEAN=np.array([0.5,0.5,0.5],np.float32).reshape(3,1,1); STD=np.array([0.5,0.5,0.5],np.float32).reshape(3,1,1); CROP=0.9
else:
    MEAN=np.array([0.485,0.456,0.406],np.float32).reshape(3,1,1); STD=np.array([0.229,0.224,0.225],np.float32).reshape(3,1,1); CROP=0.875
print(f"# preprocessing: {PREP} (crop_pct={CROP})")
im=Image.open(IMG).convert("RGB"); s=int(round(224/CROP))
im=im.resize((int(im.width*s/min(im.size)), int(im.height*s/min(im.size))), Image.BICUBIC)
l=(im.width-224)//2; u=(im.height-224)//2; im=im.crop((l,u,l+224,u+224))
x=(np.asarray(im,np.float32)/255.0).transpose(2,0,1)
x=(x-MEAN)/STD                                      # [3,224,224]

# patch-embed (Conv2d 3->D k16 s16) == patchify + linear; compute in FP16 datapath
pe_w=W("patch_embed.proj.weight").reshape(D,3*P*P)  # [D,768]
pe_b=W("patch_embed.proj.bias")
patches=[]
for py in range(14):
    for px in range(14):
        blk=x[:, py*16:py*16+16, px*16:px*16+16].reshape(-1)   # [768] (c,ky,kx) order == conv
        patches.append(blk)
patches=h(np.stack(patches))                        # [196,768] fp16
tok=mvm(patches, pe_w.T, pe_b)                       # [196,D] fp16
cls=h(W("cls_token").reshape(1,D))
t0=np.concatenate([cls, tok],0)                      # [197,D]
pos=h(W("pos_embed").reshape(NTOK,D))
x0=h(f(t0)+f(pos))                                   # embedded input, fp16

# ---------- write x0 in feat layout ----------
def to_feat(a_fp16):        # [T,C] fp16 -> bytes in feat layout
    T,C=a_fp16.shape; grp=(C+TOUT-1)//TOUT
    buf=np.zeros(grp*T*PIX,np.uint8)
    u16=np.ascontiguousarray(a_fp16,np.float16).view(np.uint16)
    for c in range(C):
        base=(c//TOUT)*T*PIX+(c%TOUT)*2
        for t in range(T):
            off=base+t*PIX
            buf[off]  = u16[t,c]&0xff
            buf[off+1]= (u16[t,c]>>8)&0xff
    return buf.tobytes()
open(os.path.join(HERE,f"{STEM}_x0.bin"),"wb").write(to_feat(x0))
print(f"# wrote {STEM}_x0.bin  ({(D//TOUT)*NTOK*PIX} bytes, feat layout T={NTOK} D={D})")
# patchified image [196, 768] in feat layout -> board does patch-embed MVM on the accelerator
open(os.path.join(HERE,f"{STEM}_patches.bin"),"wb").write(to_feat(patches))
print(f"# wrote {STEM}_patches.bin  ({(3*P*P//TOUT)*(NTOK-1)*PIX} bytes, feat layout T={NTOK-1} C={3*P*P})")

# ---------- dump helper ----------
OUT=[]
def dump(tag, arr, toks=(0,1,196), chs=8):
    for t in toks:
        vals=arr[t,:chs]
        s=" ".join("%9.4f"%v for v in f(vals))
        hx=" ".join(hexes(v) for v in vals)
        line=f"{tag:14s} t{t:<3d}: {s}   | {hx}"
        OUT.append(line); print(line)

dump("x0", x0)

# ---------- forward, dumping block 0 sub-stages + every block output ----------
t=x0.copy()
for i in range(NBLK):
    p=f"blocks.{i}."
    g1,b1=W(p+"norm1.weight"),W(p+"norm1.bias")
    hln=ln(t,g1,b1)
    qkv=mvm(hln, W(p+"attn.qkv.weight").T, W(p+"attn.qkv.bias"))   # [T,3D]
    q,k,v=qkv[:,:D],qkv[:,D:2*D],qkv[:,2*D:]
    o=np.zeros((NTOK,D),np.float32)
    head_scores0=None; head_smax0=None
    for hh in range(NH):
        c0=hh*HD
        qh=q[:,c0:c0+HD]; kh=k[:,c0:c0+HD]; vh=v[:,c0:c0+HD]
        sc=h(f(qh)@f(kh).T*SCALE)          # [T,T] fp16 scores (scaled)
        pm=softmax_rows(sc)                # [T,T] fp16
        oh=mvm(pm, f(vh), np.zeros(HD,np.float32))  # AV: [T,HD] (vh as weight [T->HD]? no)
        # AV = pm @ vh : reduction over key tokens -> [T,HD]
        oh=h(f(pm)@f(vh))
        o[:,c0:c0+HD]=f(oh)
        if hh==0: head_scores0=sc; head_smax0=pm
    o=h(o)
    proj=mvm(o, W(p+"attn.proj.weight").T, W(p+"attn.proj.bias"))
    res1=h(f(t)+f(proj))
    g2,b2=W(p+"norm2.weight"),W(p+"norm2.bias")
    hln2=ln(res1,g2,b2)
    fc1=mvm(hln2, W(p+"mlp.fc1.weight").T, W(p+"mlp.fc1.bias"))    # [T,FFN]
    fc1g=h(hw_gelu(f(fc1)))
    fc2=mvm(fc1g, W(p+"mlp.fc2.weight").T, W(p+"mlp.fc2.bias"))
    res2=h(f(res1)+f(fc2))
    if i==0:
        dump("ln1", hln); dump("q", q); dump("k", k); dump("v", v)
        dump("scores_h0", head_scores0, toks=(0,1,196))
        dump("smax_h0", head_smax0, toks=(0,1,196))
        dump("attn_o", o); dump("proj", proj); dump("res1", res1)
        dump("ln2", hln2); dump("fc1_gelu", fc1g); dump("fc2", fc2)
        for (t,c0) in [(0,384),(0,760),(196,760)]:
            vals=f(fc1g[t,c0:c0+8]); print("fc1hi t%d c%d: %s"%(t,c0," ".join("%d"%int(round(v*1000)) for v in vals)))
    dump(f"block{i}_out", res2)
    t=res2

tf=ln(t, W("norm.weight"), W("norm.bias"))
logits=(f(tf[0]) @ f(W("head.weight").T) + f(W("head.bias")))
cls_idx=json.load(open(os.path.join(HERE,"imagenet_class_index.json")))
top5=np.argsort(-logits)[:5]
print("# === FP16 golden top-5 ===")
OUT.append("# === FP16 golden top-5 ===")
for idx in top5:
    line=f"#   {idx:4d} {cls_idx[str(int(idx))][1]:24s} {logits[idx]:.3f}"
    print(line); OUT.append(line)
open(os.path.join(HERE,f"{STEM}_golden.txt"),"w").write("\n".join(OUT)+"\n")
print(f"# wrote {STEM}_golden.txt")
