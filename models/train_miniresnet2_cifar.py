#!/usr/bin/env python3
# -----------------------------------------------------------------
# train_miniresnet2_cifar.py -- "proper small" INT8 residual net for CIFAR-100, ONLY hardware-
#   validated ops (convint8 + POOL maxpool + convint8 res_add). Trains with the EXACT integer head.
#
#   KEY: per-layer requant shifts are AUTO-CALIBRATED at init so each conv's accumulation maps into
#   the INT8 range (no saturation / no vanishing). quant_w fixes weights to +-12, so accumulation
#   scale stays stable across training -> calibrate-once is sound. Shifts are then frozen + exported.
#
#   x -q-> stem 3->C(+ReLU) -> pool -> [c1a(+ReLU); c1b+res(+ReLU)] -> pool -> [c2a; c2b+res(+ReLU)]
#       -> GAP(sum>>gsh) -> INT8 FC C->100 -> argmax.  All convs 3x3 pad1 s1; identity residuals.
#
#   usage: python3 train_miniresnet2_cifar.py [--epochs 30] [--C 32] [--ntest 20]
# -----------------------------------------------------------------
import os, argparse, math
import numpy as np
import torch, torch.nn as nn, torch.nn.functional as F
from torchvision import datasets, transforms

ap = argparse.ArgumentParser()
ap.add_argument("--epochs", type=int, default=30)
ap.add_argument("--C", type=int, default=32)
ap.add_argument("--target", type=float, default=48.0)   # calib: p99(|acc|) -> this INT8 magnitude
ap.add_argument("--ntest", type=int, default=20)
ap.add_argument("--out", default=os.path.dirname(os.path.abspath(__file__)))
A = ap.parse_args()
C, NTEST, NCLS = A.C, A.ntest, 100
IN_SCALE = 32
MEAN=(0.5071,0.4865,0.4409); STD=(0.2673,0.2564,0.2762)
torch.manual_seed(0)

def clamp_i8(v): return torch.clamp(v,-128,127)
def round_ste(x): return (torch.round(x)-x).detach()+x
def floor_ste(x): return (torch.floor(x)-x).detach()+x
def quant_w(w,wmax=12):
    s=(w.detach().abs().amax()/wmax).clamp(min=1e-8); return clamp_i8(round_ste(w/s))
def calib_shift(acc, target):
    p=torch.quantile(acc.detach().abs().flatten().float(), 0.99).item()
    return max(0, min(15, int(round(math.log2(max(p,1.0)/target)))))

def conv_i8(feat,w,shift,relu,res=None,res_relu=False):
    div=float(1<<shift); bias=float(1<<(shift-1)) if shift>0 else 0.0
    acc=F.conv2d(feat,w,padding=1)
    out=round_ste(torch.floor((acc+bias)/div))
    if relu: out=F.relu(out)
    out=clamp_i8(out)
    if res is not None:
        out=clamp_i8(out+res)
        if res_relu: out=F.relu(out)
        out=clamp_i8(out)
    # gradient (soft) path MUST include the residual, else the skip carries no gradient
    # and the deep net can't learn (the whole point of residuals is the gradient highway).
    soft=(acc+bias)/div
    if res is not None:
        soft=soft+res
        if res_relu: soft=F.relu(soft)
    elif relu:
        soft=F.relu(soft)
    return soft+(out-soft).detach()

class MiniResNet2(nn.Module):
    def __init__(s):
        super().__init__()
        s.stem=nn.Conv2d(3,C,3,padding=1,bias=False)
        s.c1a=nn.Conv2d(C,C,3,padding=1,bias=False); s.c1b=nn.Conv2d(C,C,3,padding=1,bias=False)
        s.c2a=nn.Conv2d(C,C,3,padding=1,bias=False); s.c2b=nn.Conv2d(C,C,3,padding=1,bias=False)
        s.fc=nn.Linear(C,NCLS,bias=False)
        s.sh=[6,6,6,6,6]; s.GSH=6      # placeholders; set by calibrate()
    def forward(s,x):
        xq=clamp_i8(round_ste(x*IN_SCALE))
        h=conv_i8(xq, quant_w(s.stem.weight), s.sh[0], True)
        h=F.max_pool2d(h,2)
        a=conv_i8(h, quant_w(s.c1a.weight), s.sh[1], True)
        h=conv_i8(a, quant_w(s.c1b.weight), s.sh[2], False, res=h, res_relu=True)
        h=F.max_pool2d(h,2)
        a=conv_i8(h, quant_w(s.c2a.weight), s.sh[3], True)
        h=conv_i8(a, quant_w(s.c2b.weight), s.sh[4], False, res=h, res_relu=True)
        gap=floor_ste(h.sum(dim=(2,3))/float(1<<s.GSH))
        return F.linear(gap, quant_w(s.fc.weight,127))
    @torch.no_grad()
    def calibrate(s,x,target):
        xq=clamp_i8(torch.round(x*IN_SCALE))
        acc=F.conv2d(xq,quant_w(s.stem.weight),padding=1); s.sh[0]=calib_shift(acc,target)
        h=clamp_i8(F.relu(torch.floor((acc+(1<<(s.sh[0]-1)))/float(1<<s.sh[0]))))
        h=F.max_pool2d(h,2)
        acc=F.conv2d(h,quant_w(s.c1a.weight),padding=1); s.sh[1]=calib_shift(acc,target)
        a=clamp_i8(F.relu(torch.floor((acc+(1<<(s.sh[1]-1)))/float(1<<s.sh[1]))))
        acc=F.conv2d(a,quant_w(s.c1b.weight),padding=1); s.sh[2]=calib_shift(acc,target)
        b=clamp_i8(torch.floor((acc+(1<<(s.sh[2]-1)))/float(1<<s.sh[2]))); h=clamp_i8(F.relu(clamp_i8(b+h)))
        h=F.max_pool2d(h,2)
        acc=F.conv2d(h,quant_w(s.c2a.weight),padding=1); s.sh[3]=calib_shift(acc,target)
        a=clamp_i8(F.relu(torch.floor((acc+(1<<(s.sh[3]-1)))/float(1<<s.sh[3]))))
        acc=F.conv2d(a,quant_w(s.c2b.weight),padding=1); s.sh[4]=calib_shift(acc,target)
        b=clamp_i8(torch.floor((acc+(1<<(s.sh[4]-1)))/float(1<<s.sh[4]))); h=clamp_i8(F.relu(clamp_i8(b+h)))
        ssum=h.sum(dim=(2,3)); p=torch.quantile(ssum.abs().flatten().float(),0.99).item()
        s.GSH=max(0,min(15,int(round(math.log2(max(p,1.0)/target)))))
        print(f"calibrated shifts={s.sh} GSH={s.GSH}", flush=True)

def main():
    tr_tf=transforms.Compose([transforms.RandomCrop(32,padding=4),transforms.RandomHorizontalFlip(),
                              transforms.ToTensor(),transforms.Normalize(MEAN,STD)])
    te_tf=transforms.Compose([transforms.ToTensor(),transforms.Normalize(MEAN,STD)])
    root=os.path.expanduser("~/cifar_data")
    train=datasets.CIFAR100(root,train=True,download=True,transform=tr_tf)
    test =datasets.CIFAR100(root,train=False,download=True,transform=te_tf)
    trl=torch.utils.data.DataLoader(train,batch_size=128,shuffle=True,num_workers=8)
    tel=torch.utils.data.DataLoader(test,batch_size=256,num_workers=8)
    net=MiniResNet2()
    xb0,_=next(iter(trl)); net.calibrate(xb0,A.target)
    opt=torch.optim.Adam(net.parameters(),lr=1e-3)
    sched=torch.optim.lr_scheduler.CosineAnnealingLR(opt,A.epochs)
    best=0.0
    for ep in range(A.epochs):
        net.train()
        for xb,yb in trl:
            opt.zero_grad(); F.cross_entropy(net(xb),yb).backward(); opt.step()
        sched.step()
        net.eval(); correct=total=0
        with torch.no_grad():
            for xb,yb in tel:
                correct+=(net(xb).argmax(1)==yb).sum().item(); total+=yb.size(0)
        acc=100.0*correct/total; best=max(best,acc)
        print(f"epoch {ep}: INT8-HW-sim CIFAR-100 acc = {acc:.2f}%  (best {best:.2f}%)", flush=True)

    def qw(w,wmax):
        s=(w.detach().abs().amax()/wmax).clamp(min=1e-8)
        return torch.clamp(torch.round(w/s),-128,127).to(torch.int8).numpy()
    Ws=qw(net.stem.weight,12); W1a=qw(net.c1a.weight,12); W1b=qw(net.c1b.weight,12)
    W2a=qw(net.c2a.weight,12); W2b=qw(net.c2b.weight,12); Wfc=qw(net.fc.weight,127)
    xs,ys=[],[]
    with torch.no_grad():
        for xb,yb in tel:
            for i in range(xb.size(0)):
                xs.append(xb[i].numpy()); ys.append(int(yb[i]))
                if len(xs)>=NTEST: break
            if len(xs)>=NTEST: break
    X=np.stack(xs); Y=np.array(ys,np.int32)
    Xq=np.clip(np.round(X*IN_SCALE),-128,127).astype(np.int8)
    np.savez(os.path.join(A.out,"miniresnet2_int8.npz"),
             Ws=Ws,W1a=W1a,W1b=W1b,W2a=W2a,W2b=W2b,Wfc=Wfc,Xq=Xq,Y=Y,
             acc=best,C=C,sh=np.array(net.sh,np.int32),GSH=net.GSH)
    print(f"wrote miniresnet2_int8.npz (best acc={best:.2f}%, C={C}, shifts={net.sh}, GSH={net.GSH})", flush=True)

if __name__=="__main__": main()
