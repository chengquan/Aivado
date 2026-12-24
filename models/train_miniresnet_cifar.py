#!/usr/bin/env python3
# -----------------------------------------------------------------
# train_miniresnet_cifar.py -- minimal INT8 residual net for CIFAR-100, to light up
#   the hardware convint8 res_add path in a trained context (bit-exact on-board check).
#
#   Net (BN-free, bias-free; INT8 STE == hardware fixed-point, incl. the INT8 residual add):
#     x(3x32x32) -q-> stem conv3x3 3->C (+ReLU, s_stem)
#       block: a = conv3x3 C->C (+ReLU, s1);  b = conv3x3 C->C (no ReLU, s2)
#              r = ReLU( clamp_i8( b + x_stem ) )        <-- convint8 res_add (identity skip)
#     GAP over 32x32 -> C  (CPU);  FC C->100 (CPU);  argmax
#
#   Exports blob "MRN1" (weights MAC-stream-order, test imgs conv-input layout, plus a
#   raw copy of everything for the host golden) + golden predictions. Accuracy is secondary;
#   the point is hardware==golden on the conv/res path.
#
#   usage: python3 train_miniresnet_cifar.py [--epochs N] [--C 16] [--ntest 20] [--out DIR]
# -----------------------------------------------------------------
import os, sys, struct, argparse
import numpy as np
import torch, torch.nn as nn, torch.nn.functional as F
from torchvision import datasets, transforms

ap = argparse.ArgumentParser()
ap.add_argument("--epochs", type=int, default=12)
ap.add_argument("--C", type=int, default=16)          # channels (one Tout group -> clean layout)
ap.add_argument("--ntest", type=int, default=20)
ap.add_argument("--out", default=os.path.dirname(os.path.abspath(__file__)))
A = ap.parse_args()
C, NTEST, NCLS = A.C, A.ntest, 100
TOUT, TIN = 8, 16
torch.manual_seed(0)

def clamp_i8(v): return torch.clamp(v, -128, 127)
def round_ste(x): return (torch.round(x) - x).detach() + x

def quant_w(w, wmax):
    s = (w.detach().abs().amax()/wmax).clamp(min=1e-8)
    return clamp_i8(round_ste(w/s))

# INT8 conv (STE): acc -> floor((acc+2^(s-1))/2^s) -> [ReLU] -> clamp_i8.  Optional INT8 residual add.
def conv_i8(feat_q, w_q, shift, relu, res_q=None, res_relu=False):
    div = float(1 << shift); bias = float(1 << (shift-1)) if shift > 0 else 0.0
    acc = F.conv2d(feat_q, w_q, padding=1)
    out = round_ste(torch.floor((acc + bias)/div))
    if relu: out = F.relu(out)
    out = clamp_i8(out)
    if res_q is not None:
        out = clamp_i8(out + res_q)
        if res_relu: out = F.relu(out)
        out = clamp_i8(out)
    soft = (acc + bias)/div
    if relu and res_q is None: soft = F.relu(soft)
    return soft + (out - soft).detach()

class MiniResNet(nn.Module):
    def __init__(self):
        super().__init__()
        self.stem = nn.Conv2d(3, C, 3, padding=1, bias=False)
        self.c1   = nn.Conv2d(C, C, 3, padding=1, bias=False)
        self.c2   = nn.Conv2d(C, C, 3, padding=1, bias=False)
        self.fc   = nn.Linear(C, NCLS, bias=False)
        self.s_stem, self.s1, self.s2 = 6, 6, 6
        self.wmax = 12
    def forward(self, x):
        xq = clamp_i8(round_ste(x*64.0))
        h  = conv_i8(xq, quant_w(self.stem.weight, self.wmax), self.s_stem, relu=True)   # stem
        a  = conv_i8(h,  quant_w(self.c1.weight,  self.wmax), self.s1, relu=True)         # block conv1
        r  = conv_i8(a,  quant_w(self.c2.weight,  self.wmax), self.s2, relu=False,
                     res_q=h, res_relu=True)                                              # conv2 + res_add(h)
        g  = r.mean(dim=(2,3))                                                            # GAP -> [N,C]
        return self.fc(g)

def main():
    tf = transforms.Compose([transforms.ToTensor()])
    root = os.path.expanduser("~/cifar_data")
    train = datasets.CIFAR100(root, train=True,  download=True, transform=tf)
    test  = datasets.CIFAR100(root, train=False, download=True, transform=tf)
    trl = torch.utils.data.DataLoader(train, batch_size=128, shuffle=True, num_workers=4)
    tel = torch.utils.data.DataLoader(test,  batch_size=256, num_workers=4)
    net = MiniResNet(); opt = torch.optim.Adam(net.parameters(), lr=1e-3)
    for ep in range(A.epochs):
        net.train()
        for xb, yb in trl:
            opt.zero_grad(); F.cross_entropy(net(xb), yb).backward(); opt.step()
        net.eval(); correct=total=0
        with torch.no_grad():
            for xb, yb in tel:
                correct += (net(xb).argmax(1)==yb).sum().item(); total += yb.size(0)
        print(f"epoch {ep}: INT8-HW-sim CIFAR-100 test acc = {100.0*correct/total:.2f}%", flush=True)
    acc = 100.0*correct/total

    # ---- export integer weights (per-tensor) ----
    def qw(w, wmax):
        s = (w.detach().abs().amax()/wmax).clamp(min=1e-8)
        return torch.clamp(torch.round(w/s), -128, 127).to(torch.int8).numpy()
    Ws  = qw(net.stem.weight, net.wmax)   # [C,3,3,3]
    W1  = qw(net.c1.weight,   net.wmax)   # [C,C,3,3]
    W2  = qw(net.c2.weight,   net.wmax)   # [C,C,3,3]
    Wfc = torch.round(net.fc.weight.detach()/ (net.fc.weight.detach().abs().amax()/127).clamp(min=1e-8))
    Wfc = torch.clamp(Wfc, -128, 127).to(torch.int8).numpy()   # [100,C]

    # ---- test images (first NTEST) ----
    xs, ys = [], []
    with torch.no_grad():
        for xb, yb in tel:
            for i in range(xb.size(0)):
                xs.append(xb[i].numpy()); ys.append(int(yb[i]))
                if len(xs)>=NTEST: break
            if len(xs)>=NTEST: break
    X = np.stack(xs)                                  # [N,3,32,32] float[0,1]
    Y = np.array(ys, np.int32)
    Xq = np.clip(np.round(X*64.0), -128, 127).astype(np.int8)   # [N,3,32,32] int8

    np.savez(os.path.join(A.out,"miniresnet_int8.npz"),
             Ws=Ws, W1=W1, W2=W2, Wfc=Wfc, Xq=Xq, Y=Y, acc=acc,
             C=C, s_stem=net.s_stem, s1=net.s1, s2=net.s2)
    print(f"wrote miniresnet_int8.npz (acc={acc:.2f}%, C={C}, ntest={NTEST})", flush=True)

if __name__ == "__main__":
    main()
