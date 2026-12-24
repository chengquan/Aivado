"""修正版:先把权重【投影到可表示集合】再训练。
   关键:优化的是"高位数据",低位由高位唯一决定 —— 所以每步先量化高位,
   再重算校验位。这样优化器不会在无效低位上浪费梯度。"""
import torch, numpy as np, sys; sys.path.insert(0,'.')
from fp16_ecc_fast import project as proj_np
import os
#   ★仓库根从本文件位置推出来 —— 写死绝对路径(某台机器的家目录 + 仓库名)的话,
#     换一台机器或换个仓库名就跑不了。
_ROOT = os.path.abspath(os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", ".."))

torch.manual_seed(0); np.random.seed(0)
d=np.load(os.path.join(_ROOT, "models", "tinystories8m_fp16.npz"))
W0=torch.tensor(d['l0.wq'].astype(np.float32))
X=torch.randn(512, W0.shape[1]); Y=X@W0.T
def mse(W): return torch.nn.functional.mse_loss(X@W.T, Y).item()

def trunc_hi(w, k):
    """把 FP16 低 k 位清零 —— 这才是"可表示集合",投影只在此之上写校验位"""
    u = w.detach().numpy().astype(np.float16).view(np.uint16)
    u = (u & np.uint16(0xFFFF ^ ((1<<k)-1))).copy()
    return torch.tensor(u.view(np.float16).astype(np.float32))

Wp = torch.tensor(proj_np(W0.numpy().astype(np.float16),16,2).astype(np.float32))
base = mse(Wp)
print(f"直接投影(不训练)          MSE = {base:.6e}")
print(f"仅截低 2 位(不写校验位)    MSE = {mse(trunc_hi(W0,2)):.6e}   ← 精度损失的下界")

# 训练:每步把权重拉回"低位已清零"的格点,再算 loss
W = trunc_hi(W0,2).clone().requires_grad_(True)
opt = torch.optim.Adam([W], lr=1e-4)
for it in range(200):
    opt.zero_grad()
    Wq = W + (trunc_hi(W,2) - W).detach()      # STE 到截断格点
    torch.nn.functional.mse_loss(X@Wq.T, Y).backward()
    opt.step()
final_trunc = mse(trunc_hi(W,2))
final_proj  = mse(torch.tensor(proj_np(W.detach().numpy().astype(np.float16),16,2).astype(np.float32)))
print(f"训练后(截断格点)          MSE = {final_trunc:.6e}")
print(f"训练后 + 写入校验位        MSE = {final_proj:.6e}")
