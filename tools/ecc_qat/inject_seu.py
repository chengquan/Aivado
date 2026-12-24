import numpy as np, sys; sys.path.insert(0,'.')
from fp16_ecc_fast import project, _plan
from decode_np import decode_groups
import os
#   ★仓库根从本文件位置推出来 —— 写死绝对路径(某台机器的家目录 + 仓库名)的话,
#     换一台机器或换个仓库名就跑不了。
_ROOT = os.path.abspath(os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", ".."))
np.random.seed(42)
# ★判据:只看【数据位】(每权重高 dat_w 位)。低 k 位是容器,其中 r+1 位放校验、
#   其余 23 位空闲 —— 空闲位翻转对权重数值零影响,不该记成"静默错误"。
n,k=16,2
dat_w,d,r,H=_plan(n,k); used=d+r+1

d_npz=np.load(os.path.join(_ROOT, "models", "tinystories8m_fp16.npz"))
W=d_npz['l0.wq'].astype(np.float16).ravel()[:16*4000]
G0=project(W,n,k).view(np.uint16).reshape(-1,n).copy()
NG=len(G0)
print(f"真实 LLM 权重 l0.wq,{NG} 组 × {n} 权重 = {NG*n} 个 FP16\n")

def run(flip_fn, label, N=20000):
    corr=det=sil=0
    gi=np.random.randint(0,NG,N)
    for t in range(N):
        g=G0[gi[t]].copy()
        flip_fn(g)
        out,sec,ded=decode_groups(g[None,:],n,k)
        good = np.array_equal(out[0]>>k, G0[gi[t]]>>k)   # 只比数据位
        if ded[0]: det+=1
        elif sec[0]:
            corr+=1
            if not good: sil+=1
        else:
            if not good: sil+=1
    print(f"{label:26} 纠正 {corr:6d}  检出 {det:6d}  ★静默错误 {sil}")
    return sil

def f1(g):                      # 单错:任意一位
    b=np.random.randint(0,16); w=np.random.randint(0,n); g[w]^=np.uint16(1<<b)
def f2adj(g):                   # 相邻双错(MBU 主形态)
    w=np.random.randint(0,n); b=np.random.randint(0,15); g[w]^=np.uint16(3<<b)
def f2rand(g):                  # 随机双错
    for _ in range(2):
        b=np.random.randint(0,16); w=np.random.randint(0,n); g[w]^=np.uint16(1<<b)

s1=run(f1,   "单错(SEU)")
s2=run(f2adj,"相邻双错(MBU)")
s3=run(f2rand,"随机双错")
print(f"\n合计静默错误: {s1+s2+s3}")
