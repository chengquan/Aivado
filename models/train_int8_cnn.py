#!/usr/bin/env python3
# -----------------------------------------------------------------
# train_int8_cnn.py —— MNIST 全硬件路线:convint8 卷积 + POOL 硬件池化。
#   训练一个 INT8 CNN,前向【精确模拟 convint8 硬件定点】,导出 INT8 权重 + 测试图,
#   给端到端裸机 driver(串 convint8 win1 + POOL win4 + CPU argmax)用。
#
# ── convint8 硬件语义(已核实)──────────────────────────────────────
#   out_int8 = clamp_{-128,127}( ReLU( (Σ feat_int8·W_int8 + (1<<7)) >>> 8 ) )
#   **REQ_SHIFT=8 硬编码**,唯一缩放 = /256。无 per-layer scale、无 bias。
#   → 关键:训练必须把这个 /256 + 饱和放进前向(QAT),让网络学到"过 >>8 后仍在 INT8 范围"的权重。
#
# ── POOL 硬件:对 INT8 直接 2×2 maxpool(与 scale 无关,不改量纲)。
#
# ── 网络 ───────────────────────────────────────────────────────────
#   28×28×1 → Conv1(int8, CHOUT=16, k3 p1, ReLU, >>8) → maxpool 14×14×16
#           → Conv2(int8, CHOUT=16, k3 p1, ReLU, >>8) → maxpool 7×7×16
#           → flatten 784 → FC(→10) [CPU,定点] → argmax
#
#   输入图:[0,1] → 量化到 INT8(×IN_SCALE 后 round/clamp)。IN_SCALE 选小(避免首层 >>8 饱和)。
# -----------------------------------------------------------------
import os, sys, subprocess
import numpy as np
sys.path.insert(0, os.path.expanduser("~/mnist_pylibs"))
import torch, torch.nn as nn, torch.nn.functional as F
from torchvision import datasets, transforms

torch.manual_seed(0); np.random.seed(0)

C1, C2 = 16, 16                 # convint8 CHOUT 锁 2*Tout=16
EPOCHS = int(os.environ.get("EPOCHS", "6"))
N_TEST = int(os.environ.get("N_TEST", "20"))
SHIFT  = 8                       # 硬件 >>8

def clamp_i8(x):  # STE clamp 到 int8
    return x + (torch.clamp(x, -128, 127) - x).detach()
def round_ste(x):
    return x + (torch.round(x) - x).detach()

# 量化权重到 int8(per-tensor,STE)。返回整数值(float 持有,范围 [-128,127])。
def quant_w_i8(w, wbits_max):
    # 选 scale 使 max|w| → wbits_max(<=127),round+clamp。wbits_max 小 → 权重整数小 → 防累加爆 >>8。
    s = w.detach().abs().amax().clamp(min=1e-8) / wbits_max
    q = clamp_i8(round_ste(w / s))
    return q, s

# convint8 定点卷积前向:feat_q·w_q → Σ → +2^(shift-1) → >>shift(地板) → ReLU → clamp i8。
#   shift 现可配(对应硬件 CONV_REG_16[6:2]):卷积层用小 shift,FC 用大 shift 防 784 项饱和。
def conv_i8(feat_q, w_q, pad, shift, relu=True):
    div = float(1 << shift)
    bias = float(1 << (shift-1)) if shift>0 else 0.0
    acc = F.conv2d(feat_q, w_q, padding=pad)
    out = torch.floor((acc + bias) / div)
    out = round_ste(out)
    if relu: out = F.relu(out)
    out = clamp_i8(out)
    soft = (F.relu((F.conv2d(feat_q, w_q, padding=pad)+bias)/div) if relu
            else (F.conv2d(feat_q, w_q, padding=pad)+bias)/div)
    return soft + (out - soft).detach()

FC1_OUT, FC2_OUT = 120, 84     # 类 LeNet-5 分类头:784→120→84→10

# FC 当 1×1 卷积(全硬件 convint8):Σ x·W → +bias → >>shift → ReLU? → clamp INT8。
def fc_i8(x_flat, w, wmax, shift, relu):
    xq = x_flat.unsqueeze(-1).unsqueeze(-1)          # [N,CIN,1,1]
    wq, _ = quant_w_i8(w, wmax)
    wq2 = wq.unsqueeze(-1).unsqueeze(-1)             # [COUT,CIN,1,1]
    return conv_i8(xq, wq2, 0, shift, relu=relu).flatten(1)

class Int8CNN(nn.Module):
    def __init__(self):
        super().__init__()
        self.c1 = nn.Conv2d(1,  C1, 3, padding=1, bias=False)
        self.c2 = nn.Conv2d(C1, C2, 3, padding=1, bias=False)
        # 类 LeNet-5 三层全连接分类头(都当 1×1 卷积上 convint8):784→120→84→10
        self.fc1 = nn.Linear(7*7*C2, FC1_OUT, bias=False)
        self.fc2 = nn.Linear(FC1_OUT, FC2_OUT, bias=False)
        self.fc3 = nn.Linear(FC2_OUT, 10,      bias=False)
        # per-layer requantize shift(对应硬件 reg16[6:2]);FC fan-in 递减→shift 递减保分辨率。
        self.s1 = 8; self.s2 = 8
        self.sf1 = 8; self.sf2 = 7; self.sf3 = 6
        self.wmax1 = 12; self.wmax2 = 12
        self.wmaxf1 = 8; self.wmaxf2 = 8; self.wmaxf3 = 8
    def forward(self, x):
        xq = clamp_i8(round_ste(x * 64.0))     # 输入图 ×64 → INT8
        w1q, _ = quant_w_i8(self.c1.weight, self.wmax1)
        h = conv_i8(xq, w1q, 1, self.s1, relu=True)
        h = F.max_pool2d(h, 2)                 # POOL 硬件
        w2q, _ = quant_w_i8(self.c2.weight, self.wmax2)
        h = conv_i8(h, w2q, 1, self.s2, relu=True)
        h = F.max_pool2d(h, 2)
        f = h.flatten(1)                        # [N,784]
        f = fc_i8(f, self.fc1.weight, self.wmaxf1, self.sf1, relu=True)   # 784→120 +ReLU
        f = fc_i8(f, self.fc2.weight, self.wmaxf2, self.sf2, relu=True)   # 120→84  +ReLU
        f = fc_i8(f, self.fc3.weight, self.wmaxf3, self.sf3, relu=False)  # 84→10   无ReLU
        return f                                # [N,10] logits

def main():
    tf = transforms.Compose([transforms.ToTensor()])
    root = os.path.expanduser("~/mnist_data")
    train = datasets.MNIST(root, train=True,  download=True, transform=tf)
    test  = datasets.MNIST(root, train=False, download=True, transform=tf)
    trl = torch.utils.data.DataLoader(train, batch_size=128, shuffle=True)
    tel = torch.utils.data.DataLoader(test,  batch_size=256)

    net = Int8CNN()
    opt = torch.optim.Adam(net.parameters(), lr=1e-3)
    for ep in range(EPOCHS):
        net.train()
        for xb, yb in trl:
            opt.zero_grad()
            loss = F.cross_entropy(net(xb), yb)
            loss.backward(); opt.step()
        net.eval(); correct=total=0
        with torch.no_grad():
            for xb, yb in tel:
                pred = net(xb).argmax(1)
                correct += (pred==yb).sum().item(); total += yb.size(0)
        print(f"epoch {ep}: INT8-HW-sim test acc = {100.0*correct/total:.2f}%")
    acc = 100.0*correct/total

    # ---- 导出 INT8 权重整数 + scale + 测试图 ----
    def export_w(w, wmax):
        w = w.detach()
        s = (w.abs().amax()/wmax).clamp(min=1e-8)
        q = torch.clamp(torch.round(w/s), -128, 127).to(torch.int8)
        return q.numpy(), float(s)
    Wq1, s1 = export_w(net.c1.weight, net.wmax1)     # [16,1,3,3]
    Wq2, s2 = export_w(net.c2.weight, net.wmax2)     # [16,16,3,3]
    Wf1, sf1 = export_w(net.fc1.weight, net.wmaxf1)  # [120,784]
    Wf2, sf2 = export_w(net.fc2.weight, net.wmaxf2)  # [84,120]
    Wf3, sf3 = export_w(net.fc3.weight, net.wmaxf3)  # [10,84]

    xs, ys = [], []
    with torch.no_grad():
        for xb, yb in tel:
            for i in range(xb.size(0)):
                xs.append(xb[i].numpy()); ys.append(int(yb[i]))
                if len(xs)>=N_TEST: break
            if len(xs)>=N_TEST: break
    X = np.stack(xs)   # [N,1,28,28] float [0,1]
    Y = np.array(ys)
    # 输入图量化到 INT8(×64)
    Xq = np.clip(np.round(X*64.0), -128, 127).astype(np.int8)

    # ---- 直接导出数据蓝本 mnist_data.bin(格式见 acc_mnist_int8.c 头注,魔数 MI81)----
    import struct
    HERE = os.path.dirname(os.path.abspath(__file__))
    segs = [Wq1.reshape(-1).astype(np.int8).tobytes(),
            Wq2.reshape(-1).astype(np.int8).tobytes(),
            Wf1.reshape(-1).astype(np.int8).tobytes(),
            Wf2.reshape(-1).astype(np.int8).tobytes(),
            Wf3.reshape(-1).astype(np.int8).tobytes(),
            Xq.reshape(-1).astype(np.int8).tobytes(),
            Y.astype(np.uint8).tobytes()]
    def pad4(n): return (n+3)&~3
    hdr_len = 4 + 5*4 + 5*4 + 7*8
    off = pad4(hdr_len); offlens=[]
    for sg in segs:
        offlens.append((off, len(sg))); off = pad4(off+len(sg))
    blob  = struct.pack("<I", 0x4D493831)
    blob += struct.pack("<5I", N_TEST, C1, C2, FC1_OUT, FC2_OUT)
    blob += struct.pack("<5I", net.s1, net.s2, net.sf1, net.sf2, net.sf3)
    for o,l in offlens: blob += struct.pack("<II", o, l)
    blob += b"\x00" * (offlens[0][0]-len(blob))
    for sg,(o,l) in zip(segs, offlens):
        blob += sg + b"\x00"*(pad4(o+l)-(o+l))
    bp = os.path.join(HERE, "mnist_data.bin")
    open(bp,"wb").write(blob)
    print(f"wrote {bp} ({len(blob)} B, acc={acc:.2f}%, n_test={N_TEST})")
    np.savez(os.path.join(HERE,"int8_cnn_weights.npz"), Wq1=Wq1,Wq2=Wq2,Wf1=Wf1,Wf2=Wf2,Wf3=Wf3,Xq=Xq,Y=Y,acc=acc)
    # ---- 顺带直出 MI82 硬件流序蓝本(权重预排,板上零拷贝;裸机+Linux 实测 16/20)----
    try:
        subprocess.run([sys.executable, os.path.join(HERE,"pack_hw_blob.py"), bp,
                        os.path.join(HERE,"mnist_data_hw.bin")], check=True)
    except Exception as e:
        print(f"[warn] MI82 预排跳过: {e}")

if __name__=="__main__":
    main()
