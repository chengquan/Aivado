#!/usr/bin/env python3
# -----------------------------------------------------------------
# train_vgg16_cle.py -- VGG-16 CIFAR-100 in the Aivado HW format. 13 conv feature layers
#   (from pretrained cifar100_vgg16_bn, BN folded into weights, bias-free) + CLE + GAP + single FC,
#   QAT fine-tuned. VGG has NO residual -> the whole conv chain is one CLE-able path (maxpool is
#   also scale-equivariant), so CLE should help even more than on ResNet. Big convs (512ch) run
#   tiled on hardware (validated). Reuses convint8 + maxpool.
#
#   usage: python3 train_vgg16_cle.py [--epochs 40] [--out DIR]
# -----------------------------------------------------------------
import os, argparse, math
import numpy as np
import torch, torch.nn as nn, torch.nn.functional as F
from torchvision import datasets, transforms

ap = argparse.ArgumentParser()
ap.add_argument("--epochs", type=int, default=40)
ap.add_argument("--lr", type=float, default=6e-4)
ap.add_argument("--target", type=float, default=48.0)
ap.add_argument("--cle_iters", type=int, default=4)
ap.add_argument("--ntest", type=int, default=20)
ap.add_argument("--out", default=os.path.dirname(os.path.abspath(__file__)))
A = ap.parse_args()
IN_SCALE=32; MEAN=(0.5071,0.4865,0.4409); STD=(0.2673,0.2564,0.2762)
torch.manual_seed(0)
# VGG-16 conv widths + pool-after-conv indices (0-based over the 13 convs)
WIDTHS=[64,64,128,128,256,256,256,512,512,512,512,512,512]
POOL_AFTER={1,3,6,9,12}
# pretrained features.* conv indices, in order
PRE_CONV=[0,3,7,10,14,17,20,24,27,30,34,37,40]

def clamp_i8(v): return torch.clamp(v,-128,127)
def round_ste(x): return (torch.round(x)-x).detach()+x
def floor_ste(x): return (torch.floor(x)-x).detach()+x
def quant_w(w,wmax=12):
    s=(w.detach().abs().amax()/wmax).clamp(min=1e-8); return clamp_i8(round_ste(w/s))
def calib_shift(acc,target):
    p=torch.quantile(acc.detach().abs().flatten().float(),0.99).item()
    return max(0,min(15,int(round(math.log2(max(p,1.0)/target)))))
def conv_i8(feat,conv,shift,relu):
    w=quant_w(conv.weight); div=float(1<<shift); b=float(1<<(shift-1)) if shift>0 else 0.0
    acc=F.conv2d(feat,w,padding=1); out=round_ste(torch.floor((acc+b)/div))
    if relu: out=F.relu(out)
    out=clamp_i8(out)
    soft=(acc+b)/div
    if relu: soft=F.relu(soft)
    return soft+(out-soft).detach()

class VGG16(nn.Module):
    def __init__(s):
        super().__init__()
        s.convs=nn.ModuleList(); cin=3
        for w in WIDTHS: s.convs.append(nn.Conv2d(cin,w,3,padding=1,bias=False)); cin=w
        s.fc=nn.Linear(512,100,bias=False)
        s.sh=[6]*13; s.GSH=6
    def forward(s,x):
        h=clamp_i8(round_ste(x*IN_SCALE))
        for i,c in enumerate(s.convs):
            h=conv_i8(h,c,s.sh[i],relu=True)
            if i in POOL_AFTER: h=F.max_pool2d(h,2)
        gap=floor_ste(h.sum(dim=(2,3))/float(1<<s.GSH))    # 1x1 -> just the 512 values >> GSH
        return F.linear(gap, quant_w(s.fc.weight,127))
    @torch.no_grad()
    def calibrate(s,x,target):
        def rq(acc,sh):
            return clamp_i8(F.relu(torch.floor((acc+(1<<(sh-1)))/float(1<<sh))))
        h=clamp_i8(torch.round(x*IN_SCALE))
        for i,c in enumerate(s.convs):
            acc=F.conv2d(h,quant_w(c.weight),padding=1); s.sh[i]=calib_shift(acc,target); h=rq(acc,s.sh[i])
            if i in POOL_AFTER: h=F.max_pool2d(h,2)
        p=torch.quantile(h.sum(dim=(2,3)).abs().flatten().float(),0.99).item()
        s.GSH=max(0,min(15,int(round(math.log2(max(p,1.0)/target)))))
        print(f"calibrated shifts={s.sh} GSH={s.GSH}", flush=True)

@torch.no_grad()
def fold_bn(w,bn): return w*(bn.weight/torch.sqrt(bn.running_var+bn.eps)).reshape(-1,1,1,1)
@torch.no_grad()
def init_pre(net):
    pre=torch.hub.load("chenyaofo/pytorch-cifar-models","cifar100_vgg16_bn",pretrained=True,trust_repo=True)
    feats=pre.features
    for k,ci in enumerate(PRE_CONV):
        net.convs[k].weight.copy_(fold_bn(feats[ci].weight, feats[ci+1]))
    print("init from pretrained vgg16_bn (BN folded into conv weights, bias dropped)", flush=True)

@torch.no_grad()
def cle_equalize(net, iters):
    def pair(W1,W2):
        r1=W1.abs().amax(dim=(1,2,3)); r2=W2.abs().amax(dim=(0,2,3))
        # geometric-mean equalization; wide clamp so extreme (near-dead) channels get corrected too
        s=torch.sqrt(r1/(r2+1e-8)).clamp(0.02,50.0)
        W1.mul_((1.0/s).view(-1,1,1,1)); W2.mul_(s.view(1,-1,1,1))
    def ratio():
        rs=[(c.weight.abs().amax(dim=(1,2,3))) for c in net.convs]
        return sum((r.max()/r.clamp(min=1e-8).min()).item() for r in rs)/len(rs)
    print(f"CLE: mean conv channel range-ratio before = {ratio():.1f}", flush=True)
    for _ in range(iters):
        for k in range(len(net.convs)-1):
            pair(net.convs[k].weight, net.convs[k+1].weight)   # conv_k -> conv_{k+1} (ReLU/pool scale-equivariant)
    print(f"CLE: after = {ratio():.1f}  ({iters} iters)", flush=True)

def main():
    tr=transforms.Compose([transforms.RandomCrop(32,padding=4),transforms.RandomHorizontalFlip(),transforms.ToTensor(),transforms.Normalize(MEAN,STD)])
    te=transforms.Compose([transforms.ToTensor(),transforms.Normalize(MEAN,STD)])
    root=os.path.expanduser("~/cifar_data")
    trl=torch.utils.data.DataLoader(datasets.CIFAR100(root,True,download=True,transform=tr),batch_size=128,shuffle=True,num_workers=8)
    tel=torch.utils.data.DataLoader(datasets.CIFAR100(root,False,download=True,transform=te),batch_size=256,num_workers=8)
    net=VGG16(); init_pre(net); cle_equalize(net,A.cle_iters)
    xb0,_=next(iter(trl)); net.calibrate(xb0,A.target)
    opt=torch.optim.Adam(net.parameters(),lr=A.lr); sched=torch.optim.lr_scheduler.CosineAnnealingLR(opt,A.epochs); best=0.0
    for ep in range(A.epochs):
        net.train()
        for xb,yb in trl:
            opt.zero_grad(); F.cross_entropy(net(xb),yb).backward(); opt.step()
        sched.step(); net.eval(); c=t=0
        with torch.no_grad():
            for xb,yb in tel: c+=(net(xb).argmax(1)==yb).sum().item(); t+=yb.size(0)
        acc=100.0*c/t; best=max(best,acc)
        print(f"epoch {ep}: INT8-HW-sim(VGG-CLE) CIFAR-100 acc = {acc:.2f}%  (best {best:.2f}%)", flush=True)

    def qw(w,wmax):
        s=(w.detach().abs().amax()/wmax).clamp(min=1e-8); return torch.clamp(torch.round(w/s),-128,127).to(torch.int8).numpy()
    W={f"c{k}":qw(net.convs[k].weight,12) for k in range(13)}
    Wfc=qw(net.fc.weight,127)
    xs,ys=[],[]
    with torch.no_grad():
        for xb,yb in tel:
            for i in range(xb.size(0)):
                xs.append(xb[i].numpy()); ys.append(int(yb[i]))
                if len(xs)>=A.ntest: break
            if len(xs)>=A.ntest: break
    Xq=np.clip(np.round(np.stack(xs)*IN_SCALE),-128,127).astype(np.int8)
    np.savez(os.path.join(A.out,"vgg16_int8.npz"), Xq=Xq, Y=np.array(ys,np.int32), Wfc=Wfc, acc=best, GSH=net.GSH,
             sh=np.array(net.sh,np.int32), **{f"W_{k}":v for k,v in W.items()})
    print(f"wrote vgg16_int8.npz (best acc={best:.2f}%)", flush=True)

if __name__=="__main__": main()
