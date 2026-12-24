#!/usr/bin/env python3
# vit_accuracy.py <model.pth> [n_per_class] -- top-1 accuracy of the FP16 datapath (== the board,
#   which is bit-exact to this golden) over imagenette2-320 val (10 ImageNet classes, labeled).
#   The board forward equals this golden, so this IS the on-board accuracy (measured on host, fast).
import sys, os, json, glob
import numpy as np, torch
from PIL import Image
HERE=os.path.dirname(os.path.abspath(__file__))
PTH = sys.argv[1] if len(sys.argv)>1 else os.path.join(HERE,"deit_tiny_patch16_224.pth")
NPC = int(sys.argv[2]) if len(sys.argv)>2 else 0    # images/class (0 = all)
VAL = os.path.join(HERE,"imagenette2-320","val")

def h(x): return np.asarray(x,np.float32).astype(np.float16)
def f(x): return np.asarray(x,np.float16).astype(np.float32)
sd=torch.load(PTH,map_location="cpu"); sd=sd.get("model",sd)
def W(n): return sd[n].detach().numpy().astype(np.float32)
D=sd["cls_token"].shape[-1]; NBLK=max(int(k.split(".")[1]) for k in sd if k.startswith("blocks"))+1
NH={192:3,384:6,768:12}.get(D,D//64); HD=D//NH; P=16; NTOK=197; SCALE=HD**-0.5
def hw_gelu(x):
    z=x*0.70710678; az=np.minimum(np.abs(z),1.769); sgn=np.sign(z); u=az-1.769
    return x*(0.5*(1.0+sgn*(-0.2888*u*u+1.0)))
def mvm(x,Wt,b): return h(f(x)@f(Wt)+f(b))
def ln(x,g,b,eps=1e-6):
    x=f(x); m=x.mean(-1,keepdims=True); v=x.var(-1,keepdims=True); return h((x-m)/np.sqrt(v+eps)*f(g)+f(b))
def smax(s):
    s=f(s); s=s-s.max(-1,keepdims=True); e=np.exp(s); return h(e/e.sum(-1,keepdims=True))

# preload weights per block
BW=[{k:W(f"blocks.{i}.{k}") for k in ["norm1.weight","norm1.bias","attn.qkv.weight","attn.qkv.bias",
     "attn.proj.weight","attn.proj.bias","norm2.weight","norm2.bias","mlp.fc1.weight","mlp.fc1.bias",
     "mlp.fc2.weight","mlp.fc2.bias"]} for i in range(NBLK)]
PEW=W("patch_embed.proj.weight").reshape(D,3*P*P); PEB=W("patch_embed.proj.bias")
CLS=h(W("cls_token").reshape(1,D)); POS=h(W("pos_embed").reshape(NTOK,D))
NG,NB=W("norm.weight"),W("norm.bias"); HW,HB=W("head.weight"),W("head.bias")

def forward(x):  # x normalized [3,224,224] -> logits[1000] (FP16 datapath)
    patches=h(np.stack([x[:,py*16:py*16+16,px*16:px*16+16].reshape(-1) for py in range(14) for px in range(14)]))
    tok=mvm(patches,PEW.T,PEB); t=h(f(np.concatenate([CLS,tok],0))+f(POS))
    for i in range(NBLK):
        w=BW[i]; hln=ln(t,w["norm1.weight"],w["norm1.bias"])
        qkv=mvm(hln,w["attn.qkv.weight"].T,w["attn.qkv.bias"]); q,k,v=qkv[:,:D],qkv[:,D:2*D],qkv[:,2*D:]
        o=np.zeros((NTOK,D),np.float32)
        for hh in range(NH):
            c0=hh*HD; sc=h(f(q[:,c0:c0+HD])@f(k[:,c0:c0+HD]).T*SCALE); pm=smax(sc)
            o[:,c0:c0+HD]=f(h(f(pm)@f(v[:,c0:c0+HD])))
        proj=mvm(h(o),w["attn.proj.weight"].T,w["attn.proj.bias"]); t=h(f(t)+f(proj))
        hln2=ln(t,w["norm2.weight"],w["norm2.bias"])
        fc1g=h(hw_gelu(f(mvm(hln2,w["mlp.fc1.weight"].T,w["mlp.fc1.bias"]))))
        t=h(f(t)+f(mvm(fc1g,w["mlp.fc2.weight"].T,w["mlp.fc2.bias"])))
    tf=ln(t,NG,NB); return f(tf[0])@f(HW.T)+f(HB)

# preprocessing: DeiT uses ImageNet mean/std + crop_pct 0.875; timm augreg ViT uses 0.5/0.5 + 0.9.
MODE = sys.argv[3] if len(sys.argv)>3 else "deit"
if MODE=="augreg":
    MEAN=np.array([0.5,0.5,0.5],np.float32).reshape(3,1,1); STD=np.array([0.5,0.5,0.5],np.float32).reshape(3,1,1); CROP=0.9
else:
    MEAN=np.array([0.485,0.456,0.406],np.float32).reshape(3,1,1); STD=np.array([0.229,0.224,0.225],np.float32).reshape(3,1,1); CROP=0.875
def prep(path):
    im=Image.open(path).convert("RGB"); s=int(round(224/CROP))
    im=im.resize((int(im.width*s/min(im.size)),int(im.height*s/min(im.size))),Image.BICUBIC)
    l=(im.width-224)//2;u=(im.height-224)//2;im=im.crop((l,u,l+224,u+224))
    x=(np.asarray(im,np.float32)/255.0).transpose(2,0,1); return (x-MEAN)/STD

idx=json.load(open(os.path.join(HERE,"imagenet_class_index.json")))
wnid2idx={v[0]:int(k) for k,v in idx.items()}
print(f"# {os.path.basename(PTH)}: D={D} NH={NH} FFN={sd['blocks.0.mlp.fc1.weight'].shape[0]} blk={NBLK}")
tot=cor=0
for wnid in sorted(os.listdir(VAL)):
    true=wnid2idx.get(wnid);
    if true is None: continue
    files=sorted(glob.glob(os.path.join(VAL,wnid,"*.JPEG")))
    if NPC>0: files=files[:NPC]
    c=0
    for fp in files:
        pred=int(np.argmax(forward(prep(fp))))
        c+= (pred==true); tot+=1; cor+= (pred==true)
    print(f"  {wnid} ({idx[str(true)][1]:20s} cls{true}): {c}/{len(files)}")
print(f"# TOP-1 ACCURACY: {cor}/{tot} = {100.0*cor/max(tot,1):.1f}%")
