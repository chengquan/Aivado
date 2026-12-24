"""最小验证:ECC 约束下网络能否收敛 + 精度代价。
   用真实 TinyStories 权重初始化一个线性层,拟合它自己的输出。
   对照组:无 ECC / 直接投影(不训练)/ ECC-aware 训练。"""
import torch, numpy as np, sys, os
sys.path.insert(0,'.')
from ecc_qat import ecc_project
from fp16_ecc_fast import project as proj_np
#   ★仓库根从本文件位置推出来 —— 写死绝对路径(某台机器的家目录 + 仓库名)的话,
#     换一台机器或换个仓库名就跑不了。
_ROOT = os.path.abspath(os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", ".."))

torch.manual_seed(0); np.random.seed(0)
d=np.load(os.path.join(_ROOT, "models", "tinystories8m_fp16.npz"))
W0=torch.tensor(d['l0.wq'].astype(np.float32))       # (256,256) 真实权重
X =torch.randn(512, W0.shape[1])
Y =X @ W0.T                                           # 目标:复现原权重的输出

def mse(W): return torch.nn.functional.mse_loss(X@W.T, Y).item()

# ① 原始
print(f"① 原始 FP32 权重              MSE = {mse(W0):.6e}")
# ② 直接投影(不训练)
Wp = torch.tensor(proj_np(W0.numpy().astype(np.float16), 16, 2).astype(np.float32))
base = mse(Wp)
print(f"② 直接投影 k=2(不训练)       MSE = {base:.6e}")
# ③ ECC-aware 训练
W = W0.clone().requires_grad_(True)
opt = torch.optim.Adam([W], lr=2e-4)
for it in range(300):
    opt.zero_grad()
    loss = torch.nn.functional.mse_loss(X @ ecc_project(W,16,2).T, Y)
    loss.backward(); opt.step()
    if it in (0,99,299):
        print(f"   iter {it:3d}  loss = {loss.item():.6e}")
final = mse(torch.tensor(proj_np(W.detach().numpy().astype(np.float16),16,2).astype(np.float32)))
print(f"③ ECC-aware 训练后            MSE = {final:.6e}")
print(f"\n   训练补偿了 {100*(1-final/base):.1f}% 的投影误差")
