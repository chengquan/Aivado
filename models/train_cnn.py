#!/usr/bin/env python3
# -----------------------------------------------------------------
# train_cnn.py — 在 MNIST 上训练一个小 LeNet 风格 CNN,导出成
#   QSoC007_AXI 加速器(conv 算子,FP16 feature × INT4 weight)能直接吃的
#   INT4 权重 + per-layer scale + 测试图,写成 C 头文件 mnist_cnn_data.h。
#
# ── 加速器 conv 语义(已核实 tb_soc_convres.v + Conv算子文档)──────────
#   out[ho][wo][co] = Σ_ky Σ_kx Σ_ci feat[hi][wi][ci]·(signed INT4)Wq[co][ci][ky][kx]
#     hi = Sy·ho+ky−Py, wi = Sx·wo+kx−Px,越界 feat=0(zero padding)
#   feature/out 是 FP16;权重是 signed INT4 [-8,7],HW 直接当整数 MAC。
#   可选 fused ReLU(reg16[0]=relu_en)。无 BN、无 weight-scale 寄存器。
#
# 关键约束:HW 把 INT4 权重当"裸整数"乘 FP16 feature,数据通路里没有
#   weight scale。所以每层 W_real ≈ scale·Wq,HW 只产出 Σ feat·Wq(=conv_raw),
#   真实结果 = scale·conv_raw。scale 必须由软件折进去 —— 我们折进
#   "层间 CPU pass"(maxpool/激活那一步):读 conv_raw 时乘上 scale。
#   ReLU 单调且 scale>0,故 ReLU(scale·x)=scale·ReLU(x),scale 可后置不影响。
#
# ── 网络(小 LeNet,全程贴合算子约束)─────────────────────────────────
#   28×28×1
#     → Conv1 3×3 pad1 s1, 8 通道, +fused ReLU         [HW conv]   → 28×28×8
#     → 2×2 maxpool                                     [CPU]       → 14×14×8
#     → Conv2 3×3 pad1 s1, 16 通道, +fused ReLU         [HW conv]   → 14×14×16
#     → 2×2 maxpool                                     [CPU]       → 7×7×16
#     → flatten 784 → FC(→10)                           [CPU,小]    → 10 logits
#     → argmax                                          [CPU]
#   FC 用 CPU(10 输出,几百次乘加),避开 MVM 方阵坑。
# -----------------------------------------------------------------
import os, sys
import numpy as np

sys.path.insert(0, os.path.expanduser("~/mnist_pylibs"))
import torch, torch.nn as nn, torch.nn.functional as F
from torchvision import datasets, transforms

torch.manual_seed(0); np.random.seed(0)

C1     = 8                      # conv1 输出通道(=Tout,一整组,避开通道不满组的边界)
C2     = 16                     # conv2 输出通道(2 组)
EPOCHS = int(os.environ.get("EPOCHS", "5"))
N_TEST = int(os.environ.get("N_TEST", "20"))   # 导出多少张测试图给裸机验证

# ---------- FP16 round-trip(模拟硬件 FP16 存储,STE 直通梯度)----------
def fp16(x):
    if isinstance(x, torch.Tensor):
        return x + (x.half().float() - x).detach()
    return np.float32(np.float16(x))

# ---------- INT4 对称量化(QAT,STE)----------
# W_real ≈ scale · clamp(round(W_real/scale), -8, 7)。scale = max|W| / 7(对称,留 7 给正)。
# 训练前向用 fake-quant 的权重;导出时存整数 Wq + scale。
QMIN, QMAX = -8, 7
def quant_int4_ste(w):
    scale = w.detach().abs().amax() / QMAX            # per-tensor scale(标量)
    scale = torch.clamp(scale, min=1e-8)
    q = torch.clamp(torch.round(w / scale), QMIN, QMAX)
    wq = q * scale                                    # 反量化
    return w + (wq - w).detach(), scale               # STE:前向用 wq,反传走 w

class CNN(nn.Module):
    def __init__(self):
        super().__init__()
        self.c1 = nn.Conv2d(1,  C1, 3, padding=1, bias=False)
        self.c2 = nn.Conv2d(C1, C2, 3, padding=1, bias=False)
        self.fc = nn.Linear(7*7*C2, 10, bias=False)
    def forward(self, x):
        x = fp16(x)
        w1, _ = quant_int4_ste(self.c1.weight)
        x = fp16(F.conv2d(x, w1, padding=1))          # HW conv1 (raw·scale 等价)
        x = F.relu(x); x = fp16(x)
        x = fp16(F.max_pool2d(x, 2))                  # CPU maxpool
        w2, _ = quant_int4_ste(self.c2.weight)
        x = fp16(F.conv2d(x, w2, padding=1))          # HW conv2
        x = F.relu(x); x = fp16(x)
        x = fp16(F.max_pool2d(x, 2))                  # CPU maxpool
        x = x.flatten(1)
        wf = fp16(self.fc.weight)                     # FC 走 CPU,留 FP16(不量化)
        return fp16(F.linear(x, wf))                  # logits

def main():
    tf = transforms.Compose([transforms.ToTensor()])
    root = os.path.expanduser("~/mnist_data")
    train = datasets.MNIST(root, train=True,  download=True, transform=tf)
    test  = datasets.MNIST(root, train=False, download=True, transform=tf)
    trl = torch.utils.data.DataLoader(train, batch_size=128, shuffle=True)
    tel = torch.utils.data.DataLoader(test,  batch_size=256)

    net = CNN()
    opt = torch.optim.Adam(net.parameters(), lr=1e-3)
    for ep in range(EPOCHS):
        net.train()
        for xb, yb in trl:
            opt.zero_grad()
            loss = F.cross_entropy(net(xb), yb)
            loss.backward(); opt.step()
        net.eval(); correct = total = 0
        with torch.no_grad():
            for xb, yb in tel:
                pred = net(xb).argmax(1)
                correct += (pred == yb).sum().item(); total += yb.size(0)
        print(f"epoch {ep}: FP16+INT4-sim test acc = {100.0*correct/total:.2f}%")
    acc = 100.0*correct/total

    # ---------- 导出 INT4 权重 + scale + 测试图 ----------
    def int4_export(w):
        """返回 (Wq:int8[-8..7], scale:float)。per-tensor 对称量化。"""
        w = w.detach()
        scale = (w.abs().amax() / QMAX).clamp(min=1e-8)
        q = torch.clamp(torch.round(w / scale), QMIN, QMAX).to(torch.int8)
        return q.numpy(), float(scale)

    Wq1, s1 = int4_export(net.c1.weight)   # [C1,1,3,3]
    Wq2, s2 = int4_export(net.c2.weight)   # [C2,C1,3,3]
    Wf      = fp16(net.fc.weight).detach().numpy().astype(np.float32)  # [10,784] FP16

    # 取 N_TEST 张测试图 + 标签
    xs, ys = [], []
    with torch.no_grad():
        for xb, yb in tel:
            for i in range(xb.size(0)):
                xs.append(fp16(xb[i]).numpy().astype(np.float32))  # [1,28,28]
                ys.append(int(yb[i]))
                if len(xs) >= N_TEST: break
            if len(xs) >= N_TEST: break
    X = np.stack(xs)   # [N,1,28,28]
    Y = np.array(ys)

    def f2h(f):
        return np.frombuffer(np.float16(f).tobytes(), dtype=np.uint16)[0]

    def emit_int8(name, arr):
        flat = arr.reshape(-1).astype(np.int8)
        out = [f"static const signed char {name}[{flat.size}] = {{"]
        line = "  "
        for i, v in enumerate(flat):
            line += f"{int(v)},"
            if (i+1) % 20 == 0: out.append(line); line = "  "
        if line.strip(): out.append(line)
        out.append("};"); return "\n".join(out)

    def emit_fp16(name, arr):
        flat = arr.reshape(-1)
        out = [f"static const unsigned short {name}[{flat.size}] = {{"]
        line = "  "
        for i, v in enumerate(flat):
            line += f"0x{f2h(v):04x},"
            if (i+1) % 12 == 0: out.append(line); line = "  "
        if line.strip(): out.append(line)
        out.append("};"); return "\n".join(out)

    HERE = os.path.dirname(os.path.abspath(__file__))
    hp = os.path.join(HERE, "mnist_cnn_data.h")
    with open(hp, "w") as f:
        f.write("// 自动生成 by train_cnn.py —— MNIST 小 LeNet 的 INT4 卷积权重 + scale + 测试图。\n")
        f.write(f"// FP16+INT4-sim test accuracy = {acc:.2f}%\n")
        f.write("// conv: out = Σ feat(FP16)·Wq(signed INT4);真实值 = scale·out(scale 软件折进层间 pass)。\n")
        f.write("#ifndef MNIST_CNN_DATA_H\n#define MNIST_CNN_DATA_H\n\n")
        f.write(f"#define CN_C1 {C1}\n#define CN_C2 {C2}\n")
        f.write(f"#define CN_H  28\n#define CN_W  28\n")
        f.write(f"#define CN_NTEST {N_TEST}\n\n")
        # per-layer scale(以 float 字面量给 host;baremetal 用 FP16 bits)
        f.write(f"#define CN_S1 {s1:.10e}f\n")
        f.write(f"#define CN_S2 {s2:.10e}f\n")
        f.write(f"static const unsigned short CN_S1_H = 0x{f2h(s1):04x};\n")
        f.write(f"static const unsigned short CN_S2_H = 0x{f2h(s2):04x};\n\n")
        # 权重(int8 存 INT4):Wq1[C1][1][3][3], Wq2[C2][C1][3][3] —— PyTorch 行优先
        f.write("// Wq1[co=C1][ci=1][ky=3][kx=3] (signed INT4, PyTorch [out,in,ky,kx] 行优先)\n")
        f.write(emit_int8("CN_WQ1", Wq1) + "\n\n")
        f.write("// Wq2[co=C2][ci=C1][ky=3][kx=3]\n")
        f.write(emit_int8("CN_WQ2", Wq2) + "\n\n")
        # FC 权重 FP16:Wf[10][784] (out,in 行优先)
        f.write("// FC Wf[co=10][ci=784] (FP16 bits, 行优先) —— CPU 算\n")
        f.write(emit_fp16("CN_WF", Wf) + "\n\n")
        # 测试图 X[N][1][28][28] FP16
        f.write("// 测试图 X[N][28*28] (FP16 bits, 行优先)\n")
        f.write(emit_fp16("CN_TESTX", X) + "\n\n")
        f.write("static const unsigned char CN_TESTY[%d] = {" % N_TEST)
        f.write(",".join(str(int(v)) for v in Y)); f.write("};\n\n")
        f.write("#endif\n")
    print(f"wrote {hp}  (acc={acc:.2f}%, s1={s1:.4g}, s2={s2:.4g}, {N_TEST} imgs)")

    np.savez(os.path.join(HERE, "cnn_weights.npz"),
             Wq1=Wq1, Wq2=Wq2, s1=s1, s2=s2, Wf=Wf, X=X, Y=Y, acc=acc)

if __name__ == "__main__":
    main()
