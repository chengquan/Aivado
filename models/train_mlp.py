#!/usr/bin/env python3
# -----------------------------------------------------------------
# train_mlp.py — 在 MNIST 上训练一个 784→64→10 的 MLP,导出成
#   QSoC007_AXI 加速器(MVM 算子)能直接吃的 FP16 权重 + 测试图,
#   写成一个 C 头文件 mnist_data.h(裸机 driver include)。
#
# 加速器 MVM 语义(已核实 tb_soc_mvm.v:764):
#   out[wout][co] = Σ_chin feat[win=wout][chin] * W[chin][co]
#   = 全连接 out = X · W  (X:[1,chin], W:[chin,co])
# 数据/权重 DRAM 布局(FP16,Tout 通道一组打包):
#   feat: addr = ((chin/Tout)*HEIGHT + win)*(Tout*2) + (chin%Tout)*2
#   wt  : addr = ((chout/Tout)*WT_CHIN + chin)*(Tout*2) + (chout%Tout)*2
#
# 关键:前向用 FP16 round-trip 模拟硬件精度,训练即按硬件数值走,
#   避免"PyTorch float 训得好、FP16 推理掉点"。
# -----------------------------------------------------------------
import os, sys, struct
import numpy as np

# 隔离安装的 torch
sys.path.insert(0, os.path.expanduser("~/mnist_pylibs"))
import torch, torch.nn as nn, torch.nn.functional as F
from torchvision import datasets, transforms

torch.manual_seed(0); np.random.seed(0)

HIDDEN = 64
TOUT   = 8                      # 默认档(加速器 build 默认 Tout=8)
EPOCHS = int(os.environ.get("EPOCHS", "3"))
N_TEST = int(os.environ.get("N_TEST", "20"))   # 导出多少张测试图给裸机验证

# ---------- FP16 round-trip(模拟硬件 FP16 存储)----------
def fp16(x):
    """把张量量化到 FP16 再回 float32(STE 直通梯度)。"""
    if isinstance(x, torch.Tensor):
        return x + (x.half().float() - x).detach()
    return np.float32(np.float16(x))

# ---------- 网络:784→64→10,前向带 FP16 ----------
class MLP(nn.Module):
    def __init__(self):
        super().__init__()
        self.fc1 = nn.Linear(784, HIDDEN, bias=False)   # 加速器 MVM 无 bias → 训练也不用 bias
        self.fc2 = nn.Linear(HIDDEN, 10,  bias=False)
    def forward(self, x):
        x = fp16(x)
        w1 = fp16(self.fc1.weight)
        h  = fp16(F.linear(x, w1))      # MVM 第1层
        h  = F.relu(h)                   # ReLU(CPU 在裸机里补)
        h  = fp16(h)
        w2 = fp16(self.fc2.weight)
        o  = fp16(F.linear(h, w2))       # MVM 第2层
        return o                          # logits(裸机 argmax 即可,softmax 不改 argmax)

def main():
    tf = transforms.Compose([transforms.ToTensor()])   # [0,1], shape [1,28,28]
    root = os.path.expanduser("~/mnist_data")
    train = datasets.MNIST(root, train=True,  download=True, transform=tf)
    test  = datasets.MNIST(root, train=False, download=True, transform=tf)
    trl = torch.utils.data.DataLoader(train, batch_size=128, shuffle=True)
    tel = torch.utils.data.DataLoader(test,  batch_size=256)

    net = MLP()
    opt = torch.optim.Adam(net.parameters(), lr=1e-3)
    for ep in range(EPOCHS):
        net.train()
        for xb, yb in trl:
            xb = xb.view(xb.size(0), -1)
            opt.zero_grad()
            loss = F.cross_entropy(net(xb), yb)
            loss.backward(); opt.step()
        # eval
        net.eval(); correct = total = 0
        with torch.no_grad():
            for xb, yb in tel:
                xb = xb.view(xb.size(0), -1)
                pred = net(xb).argmax(1)
                correct += (pred == yb).sum().item(); total += yb.size(0)
        print(f"epoch {ep}: FP16-sim test acc = {100.0*correct/total:.2f}%")
    acc = 100.0*correct/total

    # ---------- 导出权重 + 测试图 ----------
    W1 = fp16(net.fc1.weight).detach().numpy().astype(np.float32)   # [64,784]  (out,in)
    W2 = fp16(net.fc2.weight).detach().numpy().astype(np.float32)   # [10,64]
    # MVM 要 W[chin][chout] 布局 → 转置:Wt1[784][64], Wt2[64][10]
    Wt1 = W1.T.copy()    # [784,64]
    Wt2 = W2.T.copy()    # [64,10]

    # 取 N_TEST 张测试图 + 标签
    xs, ys = [], []
    with torch.no_grad():
        for xb, yb in tel:
            for i in range(xb.size(0)):
                xs.append(fp16(xb[i].view(-1)).numpy().astype(np.float32)); ys.append(int(yb[i]))
                if len(xs) >= N_TEST: break
            if len(xs) >= N_TEST: break
    X = np.stack(xs)     # [N,784]
    Y = np.array(ys)

    def f2h(f):   # float → fp16 bits (uint16)
        return np.frombuffer(np.float16(f).tobytes(), dtype=np.uint16)[0]

    def emit_fp16_array(name, arr2d, rows, cols):
        """按行优先导出 [rows][cols] 的 fp16 bits C 数组(裸机按相同索引重排到 DRAM)。"""
        flat = arr2d.reshape(-1)
        out = [f"static const unsigned short {name}[{rows*cols}] = {{"]
        line = "  "
        for i, v in enumerate(flat):
            line += f"0x{f2h(v):04x},"
            if (i+1) % 12 == 0: out.append(line); line = "  "
        if line.strip(): out.append(line)
        out.append("};")
        return "\n".join(out)

    HERE = os.path.dirname(os.path.abspath(__file__))
    hp = os.path.join(HERE, "mnist_data.h")
    with open(hp, "w") as f:
        f.write("// 自动生成 by train_mlp.py —— MNIST MLP 784→64→10 的 FP16 权重 + 测试图。\n")
        f.write(f"// FP16-sim test accuracy = {acc:.2f}%\n")
        f.write("#ifndef MNIST_DATA_H\n#define MNIST_DATA_H\n\n")
        f.write(f"#define MN_IN    784\n#define MN_HID   {HIDDEN}\n#define MN_OUT   10\n")
        f.write(f"#define MN_NTEST {N_TEST}\n\n")
        # 权重:Wt1[chin=784][chout=64] 行优先;Wt2[chin=64][chout=10] 行优先
        f.write("// Wt1[chin=784][chout=64] (行优先 chin 外 chout 内)\n")
        f.write(emit_fp16_array("MN_WT1", Wt1, 784, HIDDEN) + "\n\n")
        f.write("// Wt2[chin=64][chout=10]\n")
        f.write(emit_fp16_array("MN_WT2", Wt2, HIDDEN, 10) + "\n\n")
        # 测试图:X[N][784]
        f.write("// 测试图 X[N][784] (fp16 bits, 行优先)\n")
        f.write(emit_fp16_array("MN_TESTX", X, N_TEST, 784) + "\n\n")
        # 标签
        f.write("static const unsigned char MN_TESTY[%d] = {" % N_TEST)
        f.write(",".join(str(int(v)) for v in Y))
        f.write("};\n\n")
        f.write("#endif\n")
    print(f"wrote {hp}  (acc={acc:.2f}%, {N_TEST} test imgs)")

    # 也存一份 npz 供后续 LeNet / 调试
    np.savez(os.path.join(HERE, "mlp_weights.npz"), Wt1=Wt1, Wt2=Wt2, X=X, Y=Y, acc=acc)

if __name__ == "__main__":
    main()
