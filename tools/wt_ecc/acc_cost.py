# acc_cost.py -- 估权重 ECC 方案的存储/带宽开销(纯算术,不跑 RTL)。
#   结论见 docs/权重ECC跨组交织-抗MBU.md。
import numpy as np
import os
#   ★仓库根从本文件位置推出来 —— 写死绝对路径(某台机器的家目录 + 仓库名)的话,
#     换一台机器或换个仓库名就跑不了。
_ROOT = os.path.abspath(os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", ".."))
d=np.load(os.path.join(_ROOT, "models", "resnet20_int8.npz"))
print(f"{'tensor':22} {'n':>7} {'range':>12}  B=7   B=6   B=5")
print("-"*62)
tot={7:0,6:0,5:0}; n_all=0
for k in d.keys():
    w=d[k].astype(np.int32).ravel()
    if w.size<10: continue
    n_all+=w.size
    line=f"{k[:22]:22} {w.size:7d} {str((int(w.min()),int(w.max()))):>12} "
    for B in (7,6,5):
        lo,hi=-(1<<(B-1)),(1<<(B-1))-1
        clipped=int(((w<lo)|(w>hi)).sum())
        tot[B]+=clipped
        line+=f"{100*clipped/w.size:5.1f}%"
    print(line)
print("-"*62)
for B in (7,6,5):
    print(f"  B={B}: 全模型被 clip 的权重 {tot[B]:6d} / {n_all}  = {100*tot[B]/n_all:.2f}%")
