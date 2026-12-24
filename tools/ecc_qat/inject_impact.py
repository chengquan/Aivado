"""按【对数值的实际影响】统计,而不是按比特是否复原。
   容器位翻转只改尾数最低位,对权重值影响 < 0.1%;数据位翻转可能改指数(数量级跳变)。"""
import numpy as np, sys; sys.path.insert(0,'.')
from fp16_ecc_fast import project
from decode_np import decode_groups
import os
#   ★仓库根从本文件位置推出来 —— 写死绝对路径(某台机器的家目录 + 仓库名)的话,
#     换一台机器或换个仓库名就跑不了。
_ROOT = os.path.abspath(os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", ".."))
np.random.seed(42); n,k=16,2

d=np.load(os.path.join(_ROOT, "models", "tinystories8m_fp16.npz"))
W=d['l0.wq'].astype(np.float16).ravel()[:16*4000]
G0=project(W,n,k).view(np.uint16).reshape(-1,n).copy()
ref=G0.view(np.float16).astype(np.float32)

def run(flip,label,N=20000):
    gi=np.random.randint(0,len(G0),N)
    prot=[]; unprot=[]
    for t in range(N):
        g0=G0[gi[t]]
        bad=g0.copy(); flip(bad)
        out,_,_=decode_groups(bad[None,:],n,k)
        r0=g0.view(np.float16).astype(np.float32)
        # 有保护:解码后;无保护:直接用坏数据
        for arr,acc in ((out[0],prot),(bad,unprot)):
            v=arr.view(np.float16).astype(np.float32)
            # 翻位可能造出 NaN/Inf(FP16 指数全 1)。这类是【灾难性】损坏,
            # 记为上限而非 NaN,否则整批统计被污染成 nan。
            # 注意:掩码不能叫 bad —— 会覆盖外层的坏数据数组(踩过)。
            nf = ~np.isfinite(v)
            v = np.where(nf, 0.0, v)
            den=np.linalg.norm(r0)
            e = np.linalg.norm(v-r0)/den if den>0 else 0.0
            acc.append(1e4 if nf.any() else min(e, 1e4))
    p=np.array(prot); u=np.array(unprot)
    print(f"{label:16} 无保护 平均{u.mean()*100:7.2f}% 最大{u.max()*100:9.1f}% | "
          f"有ECC 平均{p.mean()*100:6.3f}% 最大{p.max()*100:7.2f}%")

def f1(g): g[np.random.randint(n)]^=np.uint16(1<<np.random.randint(16))
def f2(g):
    w=np.random.randint(n); b=np.random.randint(15); g[w]^=np.uint16(3<<b)
run(f1,"单错 SEU"); run(f2,"相邻双错 MBU")
