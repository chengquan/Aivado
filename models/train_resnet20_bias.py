#!/usr/bin/env python3
# -----------------------------------------------------------------
# train_resnet20_bias.py -- ResNet-20 CIFAR-100 in HW format, WITH per-channel learnable biases
#   injected via the validated res_add hardware (recovers the BN bias that plain BN-fold drops).
#   res_add slots that are FREE (stem, every conv1, every downsample-1x1) carry a learnable
#   per-channel INT8 bias (broadcast); conv2 keeps res_add for its skip (no separate bias).
#   NEW file -- does not touch the working train_resnet20_cifar.py.  Only res_add HW used (no RTL).
#
#   usage: python3 train_resnet20_bias.py [--epochs 50] [--out DIR]
# -----------------------------------------------------------------
import os, argparse, math
import numpy as np
import torch, torch.nn as nn, torch.nn.functional as F
from torchvision import datasets, transforms

ap = argparse.ArgumentParser()
ap.add_argument("--epochs", type=int, default=50)
ap.add_argument("--lr", type=float, default=8e-4)
ap.add_argument("--target", type=float, default=48.0)
ap.add_argument("--ntest", type=int, default=20)
ap.add_argument("--out", default=os.path.dirname(os.path.abspath(__file__)))
A = ap.parse_args()
IN_SCALE=32; MEAN=(0.5071,0.4865,0.4409); STD=(0.2673,0.2564,0.2762)
torch.manual_seed(0)

def clamp_i8(v): return torch.clamp(v,-128,127)
def round_ste(x): return (torch.round(x)-x).detach()+x
def floor_ste(x): return (torch.floor(x)-x).detach()+x
def quant_w(w,wmax=12):
    s=(w.detach().abs().amax()/wmax).clamp(min=1e-8); return clamp_i8(round_ste(w/s))
def bias_ste(b):  # [C] float param -> INT8-valued, grad flows to b
    return b + (torch.clamp(torch.round(b),-128,127)-b).detach()
def calib_shift(acc,target):
    p=torch.quantile(acc.detach().abs().flatten().float(),0.99).item()
    return max(0,min(15,int(round(math.log2(max(p,1.0)/target)))))

# conv + res_add(res): res is a per-channel bias [1,C,1,1] (broadcast) OR a skip [N,C,H,W].
def conv_r(feat,conv,shift,res,res_relu):
    w=quant_w(conv.weight); div=float(1<<shift); rb=float(1<<(shift-1)) if shift>0 else 0.0
    acc=F.conv2d(feat,w,stride=conv.stride,padding=conv.padding)
    base=clamp_i8(round_ste(torch.floor((acc+rb)/div)))      # HW requant to INT8 (MAC stage)
    out=clamp_i8(base+res)                                    # res_add
    if res_relu: out=F.relu(out)
    out=clamp_i8(out)
    soft=(acc+rb)/div + res
    if res_relu: soft=F.relu(soft)
    return soft+(out-soft).detach()

class Block(nn.Module):
    def __init__(s,cin,cout,stride):
        super().__init__()
        s.conv1=nn.Conv2d(cin,cout,3,stride=stride,padding=1,bias=False)
        s.conv2=nn.Conv2d(cout,cout,3,stride=1,padding=1,bias=False)
        s.has_down=(stride!=1 or cin!=cout)
        s.down=nn.Conv2d(cin,cout,1,stride=stride,padding=0,bias=False) if s.has_down else None
        s.b1=nn.Parameter(torch.zeros(cout))                  # conv1 bias
        s.bd=nn.Parameter(torch.zeros(cout)) if s.has_down else None   # downsample bias
        s.sh=[6,6,6]
    def forward(s,x):
        skip = conv_r(x, s.down, s.sh[2], bias_ste(s.bd).view(1,-1,1,1), res_relu=False) if s.has_down else x
        a = conv_r(x, s.conv1, s.sh[0], bias_ste(s.b1).view(1,-1,1,1), res_relu=True)
        return conv_r(a, s.conv2, s.sh[1], skip, res_relu=True)

class ResNet20(nn.Module):
    def __init__(s):
        super().__init__()
        s.stem=nn.Conv2d(3,16,3,stride=1,padding=1,bias=False); s.stem_sh=6
        s.bstem=nn.Parameter(torch.zeros(16))
        def stage(cin,cout,stride): return nn.ModuleList([Block(cin,cout,stride),Block(cout,cout,1),Block(cout,cout,1)])
        s.layer1=stage(16,16,1); s.layer2=stage(16,32,2); s.layer3=stage(32,64,2)
        s.fc=nn.Linear(64,100,bias=False); s.GSH=6
    def blocks(s): return list(s.layer1)+list(s.layer2)+list(s.layer3)
    def forward(s,x):
        h=conv_r(clamp_i8(round_ste(x*IN_SCALE)), s.stem, s.stem_sh, bias_ste(s.bstem).view(1,-1,1,1), res_relu=True)
        for b in s.blocks(): h=b(h)
        gap=floor_ste(h.sum(dim=(2,3))/float(1<<s.GSH))
        return F.linear(gap, quant_w(s.fc.weight,127))
    @torch.no_grad()
    def calibrate(s,x,target):   # biases are 0 at init -> ignore them here (calib on conv acc only)
        def rq(acc,sh,relu):
            o=torch.floor((acc+(1<<(sh-1)))/float(1<<sh))
            if relu: o=F.relu(o)
            return clamp_i8(o)
        h=clamp_i8(torch.round(x*IN_SCALE))
        acc=F.conv2d(h,quant_w(s.stem.weight),padding=1); s.stem_sh=calib_shift(acc,target); h=rq(acc,s.stem_sh,True)
        for b in s.blocks():
            if b.has_down:
                acc=F.conv2d(h,quant_w(b.down.weight),stride=b.down.stride,padding=0); b.sh[2]=calib_shift(acc,target); skip=rq(acc,b.sh[2],False)
            else: skip=h
            acc=F.conv2d(h,quant_w(b.conv1.weight),stride=b.conv1.stride,padding=1); b.sh[0]=calib_shift(acc,target); a=rq(acc,b.sh[0],True)
            acc=F.conv2d(a,quant_w(b.conv2.weight),padding=1); b.sh[1]=calib_shift(acc,target)
            h=clamp_i8(F.relu(clamp_i8(rq(acc,b.sh[1],False)+skip)))
        p=torch.quantile(h.sum(dim=(2,3)).abs().flatten().float(),0.99).item()
        s.GSH=max(0,min(15,int(round(math.log2(max(p,1.0)/target)))))
        print(f"calibrated: stem={s.stem_sh} blocks={[b.sh for b in s.blocks()]} GSH={s.GSH}", flush=True)

@torch.no_grad()
def fold_bn(w,bn): return w*(bn.weight/torch.sqrt(bn.running_var+bn.eps)).reshape(-1,1,1,1)
@torch.no_grad()
def init_pre(net):
    pre=torch.hub.load("chenyaofo/pytorch-cifar-models","cifar100_resnet20",pretrained=True,trust_repo=True)
    sd=dict(pre.named_modules())
    net.stem.weight.copy_(fold_bn(sd["conv1"].weight,sd["bn1"]))
    for ln,lst in {"layer1":net.layer1,"layer2":net.layer2,"layer3":net.layer3}.items():
        for bi,blk in enumerate(lst):
            p=f"{ln}.{bi}"
            blk.conv1.weight.copy_(fold_bn(sd[f"{p}.conv1"].weight,sd[f"{p}.bn1"]))
            blk.conv2.weight.copy_(fold_bn(sd[f"{p}.conv2"].weight,sd[f"{p}.bn2"]))
            if blk.has_down: blk.down.weight.copy_(fold_bn(sd[f"{p}.downsample.0"].weight,sd[f"{p}.downsample.1"]))
    net.fc.weight.copy_(pre.fc.weight)
    print("init from pretrained (BN scale folded into weights; per-channel bias = learnable via res_add)", flush=True)

def main():
    tr=transforms.Compose([transforms.RandomCrop(32,padding=4),transforms.RandomHorizontalFlip(),transforms.ToTensor(),transforms.Normalize(MEAN,STD)])
    te=transforms.Compose([transforms.ToTensor(),transforms.Normalize(MEAN,STD)])
    root=os.path.expanduser("~/cifar_data")
    trl=torch.utils.data.DataLoader(datasets.CIFAR100(root,True,download=True,transform=tr),batch_size=128,shuffle=True,num_workers=8)
    tel=torch.utils.data.DataLoader(datasets.CIFAR100(root,False,download=True,transform=te),batch_size=256,num_workers=8)
    net=ResNet20(); init_pre(net)
    xb0,_=next(iter(trl)); net.calibrate(xb0,A.target)
    # biases are INT8 (round-STE); at weight-LR from 0 they never cross 0.5 -> stay 0. Give them a
    # much higher LR so they reach meaningful integer values.
    bias_params=[net.bstem]+[p for b in net.blocks() for p in ([b.b1]+([b.bd] if b.has_down else []))]
    bias_ids=set(id(p) for p in bias_params)
    other=[p for p in net.parameters() if id(p) not in bias_ids]
    opt=torch.optim.Adam([{"params":other,"lr":A.lr},{"params":bias_params,"lr":0.05}])
    sched=torch.optim.lr_scheduler.CosineAnnealingLR(opt,A.epochs); best=0.0
    for ep in range(A.epochs):
        net.train()
        for xb,yb in trl:
            opt.zero_grad(); F.cross_entropy(net(xb),yb).backward(); opt.step()
        sched.step(); net.eval(); c=t=0
        with torch.no_grad():
            for xb,yb in tel: c+=(net(xb).argmax(1)==yb).sum().item(); t+=yb.size(0)
        acc=100.0*c/t; best=max(best,acc)
        print(f"epoch {ep}: INT8-HW-sim(+bias) CIFAR-100 acc = {acc:.2f}%  (best {best:.2f}%)", flush=True)

    def qw(w,wmax):
        s=(w.detach().abs().amax()/wmax).clamp(min=1e-8); return torch.clamp(torch.round(w/s),-128,127).to(torch.int8).numpy()
    def qb(b): return torch.clamp(torch.round(b.detach()),-128,127).to(torch.int8).numpy()
    W={"stem":qw(net.stem.weight,12)}; B={"stem":qb(net.bstem)}; S={"stem":net.stem_sh,"GSH":net.GSH}
    for gi,lst in enumerate([net.layer1,net.layer2,net.layer3],1):
        for bi,blk in enumerate(lst):
            k=f"l{gi}b{bi}"
            W[k+"_c1"]=qw(blk.conv1.weight,12); W[k+"_c2"]=qw(blk.conv2.weight,12); B[k+"_c1"]=qb(blk.b1)
            if blk.has_down: W[k+"_dn"]=qw(blk.down.weight,12); B[k+"_dn"]=qb(blk.bd)
            S[k]=list(blk.sh)
    Wfc=qw(net.fc.weight,127)
    xs,ys=[],[]
    with torch.no_grad():
        for xb,yb in tel:
            for i in range(xb.size(0)):
                xs.append(xb[i].numpy()); ys.append(int(yb[i]))
                if len(xs)>=A.ntest: break
            if len(xs)>=A.ntest: break
    Xq=np.clip(np.round(np.stack(xs)*IN_SCALE),-128,127).astype(np.int8)
    np.savez(os.path.join(A.out,"resnet20_bias_int8.npz"), Xq=Xq, Y=np.array(ys,np.int32), Wfc=Wfc, acc=best, GSH=net.GSH,
             **{f"W_{k}":v for k,v in W.items()}, **{f"B_{k}":v for k,v in B.items()},
             **{f"S_{k}":np.array(v) for k,v in S.items()})
    print(f"wrote resnet20_bias_int8.npz (best acc={best:.2f}%)", flush=True)

if __name__=="__main__": main()
