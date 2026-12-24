#!/usr/bin/env python3
# -----------------------------------------------------------------
# train_resnet20_cifar.py -- CIFAR-100 ResNet-20 in the Aivado HARDWARE format
#   (bias-free, no BN, single power-of-2 shift per layer), initialized from the pretrained
#   chenyaofo cifar100_resnet20 (BN folded into conv weights, unrepresentable bias dropped),
#   then QAT fine-tuned. Uses ONLY validated ops: convint8 (any stride/kernel) + res_add.
#
#   arch: stem 3->16 | layer1: 3x[16->16] | layer2: [16->32 s2 + 1x1 skip],2x[32->32]
#         layer3: [32->64 s2 + 1x1 skip],2x[64->64] | GAP -> FC 64->100
#   Per-layer requant shifts auto-calibrated at init. Integer head (GAP=sum>>gsh, INT8 FC).
#
#   usage: python3 train_resnet20_cifar.py [--epochs 25] [--scratch] [--ntest 20]
# -----------------------------------------------------------------
import os, argparse, math
import numpy as np
import torch, torch.nn as nn, torch.nn.functional as F
from torchvision import datasets, transforms

ap = argparse.ArgumentParser()
ap.add_argument("--epochs", type=int, default=25)
ap.add_argument("--lr", type=float, default=8e-4)
ap.add_argument("--target", type=float, default=48.0)
ap.add_argument("--ntest", type=int, default=20)
ap.add_argument("--scratch", action="store_true", help="random init instead of pretrained")
ap.add_argument("--out", default=os.path.dirname(os.path.abspath(__file__)))
A = ap.parse_args()
IN_SCALE = 32
MEAN=(0.5071,0.4865,0.4409); STD=(0.2673,0.2564,0.2762)
torch.manual_seed(0)

def clamp_i8(v): return torch.clamp(v,-128,127)
def round_ste(x): return (torch.round(x)-x).detach()+x
def floor_ste(x): return (torch.floor(x)-x).detach()+x
def quant_w(w,wmax=12):
    s=(w.detach().abs().amax()/wmax).clamp(min=1e-8); return clamp_i8(round_ste(w/s))
def calib_shift(acc,target):
    p=torch.quantile(acc.detach().abs().flatten().float(),0.99).item()
    return max(0,min(15,int(round(math.log2(max(p,1.0)/target)))))

# INT8 conv (STE), stride/pad from the Conv2d, optional INT8 residual add (soft path includes res).
def conv_i8(feat,conv,shift,relu,res=None,res_relu=False):
    w=quant_w(conv.weight); div=float(1<<shift); bias=float(1<<(shift-1)) if shift>0 else 0.0
    acc=F.conv2d(feat,w,stride=conv.stride,padding=conv.padding)
    out=round_ste(torch.floor((acc+bias)/div))
    if relu: out=F.relu(out)
    out=clamp_i8(out)
    if res is not None:
        out=clamp_i8(out+res)
        if res_relu: out=F.relu(out)
        out=clamp_i8(out)
    soft=(acc+bias)/div
    if res is not None:
        soft=soft+res
        if res_relu: soft=F.relu(soft)
    elif relu:
        soft=F.relu(soft)
    return soft+(out-soft).detach()

class Block(nn.Module):
    def __init__(s,cin,cout,stride):
        super().__init__()
        s.conv1=nn.Conv2d(cin,cout,3,stride=stride,padding=1,bias=False)
        s.conv2=nn.Conv2d(cout,cout,3,stride=1,padding=1,bias=False)
        s.down=nn.Conv2d(cin,cout,1,stride=stride,padding=0,bias=False) if (stride!=1 or cin!=cout) else None
        s.sh=[6,6,6]   # conv1, conv2, down (placeholders)
    def forward(s,x):
        skip = conv_i8(x, s.down, s.sh[2], relu=False) if s.down is not None else x
        a = conv_i8(x, s.conv1, s.sh[0], relu=True)
        return conv_i8(a, s.conv2, s.sh[1], relu=False, res=skip, res_relu=True)

class ResNet20(nn.Module):
    def __init__(s):
        super().__init__()
        s.stem=nn.Conv2d(3,16,3,stride=1,padding=1,bias=False); s.stem_sh=6
        def stage(cin,cout,stride): return nn.ModuleList([Block(cin,cout,stride),Block(cout,cout,1),Block(cout,cout,1)])
        s.layer1=stage(16,16,1); s.layer2=stage(16,32,2); s.layer3=stage(32,64,2)
        s.fc=nn.Linear(64,100,bias=False); s.GSH=6
    def blocks(s): return list(s.layer1)+list(s.layer2)+list(s.layer3)
    def forward(s,x):
        h=conv_i8(clamp_i8(round_ste(x*IN_SCALE)), s.stem, s.stem_sh, relu=True)
        for b in s.blocks(): h=b(h)
        gap=floor_ste(h.sum(dim=(2,3))/float(1<<s.GSH))
        return F.linear(gap, quant_w(s.fc.weight,127))
    @torch.no_grad()
    def calibrate(s,x,target):
        # replicate the hard forward, setting each conv's shift from its raw accumulation
        def rq(acc,sh,relu):
            o=torch.floor((acc+(1<<(sh-1)))/float(1<<sh))
            if relu: o=F.relu(o)
            return clamp_i8(o)
        xq=clamp_i8(torch.round(x*IN_SCALE))
        acc=F.conv2d(xq,quant_w(s.stem.weight),padding=1); s.stem_sh=calib_shift(acc,target); h=rq(acc,s.stem_sh,True)
        for b in s.blocks():
            if b.down is not None:
                acc=F.conv2d(h,quant_w(b.down.weight),stride=b.down.stride,padding=0); b.sh[2]=calib_shift(acc,target); skip=rq(acc,b.sh[2],False)
            else: skip=h
            acc=F.conv2d(h,quant_w(b.conv1.weight),stride=b.conv1.stride,padding=1); b.sh[0]=calib_shift(acc,target); a=rq(acc,b.sh[0],True)
            acc=F.conv2d(a,quant_w(b.conv2.weight),padding=1); b.sh[1]=calib_shift(acc,target)
            c=rq(acc,b.sh[1],False); h=clamp_i8(F.relu(clamp_i8(c+skip)))
        ssum=h.sum(dim=(2,3)); p=torch.quantile(ssum.abs().flatten().float(),0.99).item()
        s.GSH=max(0,min(15,int(round(math.log2(max(p,1.0)/target)))))
        print(f"calibrated: stem={s.stem_sh} blocks={[b.sh for b in s.blocks()]} GSH={s.GSH}", flush=True)

@torch.no_grad()
def fold_bn(conv_w, bn):
    # returns BN-folded weights: W * gamma/sqrt(var+eps) per out-channel (bias dropped)
    scale = bn.weight / torch.sqrt(bn.running_var + bn.eps)
    return conv_w * scale.reshape(-1,1,1,1)

@torch.no_grad()
def init_from_pretrained(net):
    pre = torch.hub.load("chenyaofo/pytorch-cifar-models","cifar100_resnet20",pretrained=True,trust_repo=True)
    sd = dict(pre.named_modules())
    net.stem.weight.copy_(fold_bn(sd["conv1"].weight, sd["bn1"]))
    stages={"layer1":net.layer1,"layer2":net.layer2,"layer3":net.layer3}
    for lname,lst in stages.items():
        for bi,blk in enumerate(lst):
            p=f"{lname}.{bi}"
            blk.conv1.weight.copy_(fold_bn(sd[f"{p}.conv1"].weight, sd[f"{p}.bn1"]))
            blk.conv2.weight.copy_(fold_bn(sd[f"{p}.conv2"].weight, sd[f"{p}.bn2"]))
            if blk.down is not None:
                blk.down.weight.copy_(fold_bn(sd[f"{p}.downsample.0"].weight, sd[f"{p}.downsample.1"]))
    net.fc.weight.copy_(pre.fc.weight)
    print("initialized from pretrained cifar100_resnet20 (BN folded, bias dropped)", flush=True)

def main():
    tr_tf=transforms.Compose([transforms.RandomCrop(32,padding=4),transforms.RandomHorizontalFlip(),
                              transforms.ToTensor(),transforms.Normalize(MEAN,STD)])
    te_tf=transforms.Compose([transforms.ToTensor(),transforms.Normalize(MEAN,STD)])
    root=os.path.expanduser("~/cifar_data")
    train=datasets.CIFAR100(root,train=True,download=True,transform=tr_tf)
    test =datasets.CIFAR100(root,train=False,download=True,transform=te_tf)
    trl=torch.utils.data.DataLoader(train,batch_size=128,shuffle=True,num_workers=8)
    tel=torch.utils.data.DataLoader(test,batch_size=256,num_workers=8)
    net=ResNet20()
    if not A.scratch: init_from_pretrained(net)
    xb0,_=next(iter(trl)); net.calibrate(xb0,A.target)
    opt=torch.optim.Adam(net.parameters(),lr=A.lr)
    sched=torch.optim.lr_scheduler.CosineAnnealingLR(opt,A.epochs); best=0.0
    for ep in range(A.epochs):
        net.train()
        for xb,yb in trl:
            opt.zero_grad(); F.cross_entropy(net(xb),yb).backward(); opt.step()
        sched.step()
        net.eval(); c=t=0
        with torch.no_grad():
            for xb,yb in tel:
                c+=(net(xb).argmax(1)==yb).sum().item(); t+=yb.size(0)
        acc=100.0*c/t; best=max(best,acc)
        print(f"epoch {ep}: INT8-HW-sim CIFAR-100 acc = {acc:.2f}%  (best {best:.2f}%)", flush=True)

    def qw(w,wmax):
        s=(w.detach().abs().amax()/wmax).clamp(min=1e-8)
        return torch.clamp(torch.round(w/s),-128,127).to(torch.int8).numpy()
    W={}
    W["stem"]=qw(net.stem.weight,12)
    for gi,lst in enumerate([net.layer1,net.layer2,net.layer3],start=1):
        for bi,blk in enumerate(lst):
            W[f"l{gi}b{bi}_c1"]=qw(blk.conv1.weight,12); W[f"l{gi}b{bi}_c2"]=qw(blk.conv2.weight,12)
            if blk.down is not None: W[f"l{gi}b{bi}_dn"]=qw(blk.down.weight,12)
    Wfc=qw(net.fc.weight,127)
    shifts={"stem":net.stem_sh,"GSH":net.GSH}
    for gi,lst in enumerate([net.layer1,net.layer2,net.layer3],start=1):
        for bi,blk in enumerate(lst): shifts[f"l{gi}b{bi}"]=list(blk.sh)
    xs,ys=[],[]
    with torch.no_grad():
        for xb,yb in tel:
            for i in range(xb.size(0)):
                xs.append(xb[i].numpy()); ys.append(int(yb[i]))
                if len(xs)>=A.ntest: break
            if len(xs)>=A.ntest: break
    Xq=np.clip(np.round(np.stack(xs)*IN_SCALE),-128,127).astype(np.int8)
    np.savez(os.path.join(A.out,"resnet20_int8.npz"), Xq=Xq, Y=np.array(ys,np.int32),
             Wfc=Wfc, acc=best, GSH=net.GSH, shifts=np.array([0]), **{f"W_{k}":v for k,v in W.items()},
             **{f"S_{k}":np.array(v) for k,v in shifts.items()})
    print(f"wrote resnet20_int8.npz (best acc={best:.2f}%)", flush=True)

if __name__=="__main__": main()
