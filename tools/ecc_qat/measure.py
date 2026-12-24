# measure.py -- 量 FP16 权重投影到 ECC 可容忍格式后的误差(抽 6 个 ndim>=2 的张量)。
#   .npz 走仓库相对路径（models/）；该文件本身不入库（.gitignore），缺了先拿训练脚本生。
#   配 fp16_ecc.project 使用;结论见 docs/FP16权重内嵌ECC-抗SEU.md。
import numpy as np, sys
sys.path.insert(0,'.')
from fp16_ecc import project
import os
#   ★仓库根从本文件位置推出来 —— 写死绝对路径(某台机器的家目录 + 仓库名)的话,
#     换一台机器或换个仓库名就跑不了。
_ROOT = os.path.abspath(os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", ".."))

d = np.load(os.path.join(_ROOT, "models", "tinystories8m_fp16.npz"))
keys = [k for k in d.files if d[k].ndim>=2][:6]
print(f"{'tensor':16} {'shape':>14} {'相对误差(k=2)':>14} {'k=3':>10}")
print("-"*58)
for k_ in keys:
    W = d[k_].astype(np.float16)
    row = f"{k_[:16]:16} {str(W.shape):>14}"
    for kk in (2,3):
        Wp = project(W, n=16, k=kk)
        num = np.linalg.norm(W.astype(np.float32)-Wp.astype(np.float32))
        den = np.linalg.norm(W.astype(np.float32))
        row += f" {100*num/den:12.3f}%" if kk==2 else f" {100*num/den:8.3f}%"
    print(row)
