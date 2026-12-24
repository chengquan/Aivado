#!/usr/bin/env python3
# vit_ref.py -- from-scratch DeiT/ViT forward from a raw state_dict (.pth), NO timm.
#   Validates correctness on a real image (float32, exact GELU). Later reused as the base for the
#   HW-exact FP16 golden. Architecture read from the weights (embed dim / heads / blocks inferred).
import sys, os, json
import numpy as np, torch, torch.nn.functional as F
from PIL import Image
HERE=os.path.dirname(os.path.abspath(__file__))
PTH  = sys.argv[1] if len(sys.argv)>1 else os.path.join(HERE,"deit_tiny_patch16_224.pth")
IMG  = sys.argv[2] if len(sys.argv)>2 else os.path.join(HERE,"test_dog.jpg")
MEAN=torch.tensor([0.485,0.456,0.406]).view(3,1,1); STD=torch.tensor([0.229,0.224,0.225]).view(3,1,1)

sd=torch.load(PTH, map_location="cpu"); sd=sd.get("model",sd)
D   = sd["cls_token"].shape[-1]                                   # embed dim
NBLK= max(int(k.split(".")[1]) for k in sd if k.startswith("blocks"))+1
NH  = {192:3, 384:6, 768:12}.get(D, D//64)                        # heads (head_dim=64)
HD  = D//NH
P   = 16                                                          # patch
print(f"DeiT/ViT: D={D} heads={NH} head_dim={HD} blocks={NBLK} patch={P}")

def ln(x, w, b, eps=1e-6):
    m=x.mean(-1,keepdim=True); v=x.var(-1,unbiased=False,keepdim=True)
    return (x-m)/torch.sqrt(v+eps)*w + b

@torch.no_grad()
def forward(x):                                                  # x: (3,224,224) normalized
    # patch embed = Conv2d(3,D,16,16) == reshape to 196 patches of 3*16*16 then linear
    pe_w=sd["patch_embed.proj.weight"]; pe_b=sd["patch_embed.proj.bias"]     # (D,3,16,16),(D,)
    patches=F.conv2d(x.unsqueeze(0), pe_w, pe_b, stride=P)        # (1,D,14,14)
    t=patches.flatten(2).transpose(1,2)                          # (1,196,D)
    cls=sd["cls_token"].expand(1,-1,-1)                          # (1,1,D)
    t=torch.cat([cls,t],dim=1) + sd["pos_embed"]                 # (1,197,D)
    t=t[0]                                                       # (197,D)
    N=t.shape[0]
    for i in range(NBLK):
        p=f"blocks.{i}."
        h=ln(t, sd[p+"norm1.weight"], sd[p+"norm1.bias"])
        qkv=h@sd[p+"attn.qkv.weight"].T + sd[p+"attn.qkv.bias"]  # (N,3D)
        q,k,v=qkv.split(D,dim=1)
        q=q.view(N,NH,HD).transpose(0,1); k=k.view(N,NH,HD).transpose(0,1); v=v.view(N,NH,HD).transpose(0,1)  # (NH,N,HD)
        att=(q@k.transpose(-2,-1))*(HD**-0.5)                    # (NH,N,N)  scale 1/sqrt(head_dim)
        att=att.softmax(-1)
        o=(att@v).transpose(0,1).reshape(N,D)                    # (N,D)
        o=o@sd[p+"attn.proj.weight"].T + sd[p+"attn.proj.bias"]
        t=t+o                                                    # residual
        h=ln(t, sd[p+"norm2.weight"], sd[p+"norm2.bias"])
        h=h@sd[p+"mlp.fc1.weight"].T + sd[p+"mlp.fc1.bias"]
        h=F.gelu(h)                                              # exact GELU (float ref)
        h=h@sd[p+"mlp.fc2.weight"].T + sd[p+"mlp.fc2.bias"]
        t=t+h                                                    # residual
    t=ln(t, sd["norm.weight"], sd["norm.bias"])
    logits=t[0]@sd["head.weight"].T + sd["head.bias"]           # CLS token -> 1000 classes
    return logits

# preprocess (DeiT: resize 256 bicubic -> center crop 224 -> normalize)
im=Image.open(IMG).convert("RGB"); s=256
im=im.resize((int(im.width*s/min(im.size)), int(im.height*s/min(im.size))), Image.BICUBIC)
l=(im.width-224)//2; u=(im.height-224)//2; im=im.crop((l,u,l+224,u+224))
x=(torch.from_numpy(np.asarray(im,np.float32)/255.).permute(2,0,1)-MEAN)/STD

logits=forward(x)
cls_idx=json.load(open(os.path.join(HERE,"imagenet_class_index.json")))
top5=torch.topk(logits,5)
print("=== top-5 ===")
for v,i in zip(top5.values.tolist(), top5.indices.tolist()):
    print(f"  {i:4d} {cls_idx[str(i)][1]:24s} {v:.3f}")
