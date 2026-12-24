"""交织 = 两个已编码码字在【物理存储】上按位交错。码字内容不动。

物理布局(512 bit 一行):  phys[2i]=a[i], phys[2i+1]=b[i]
MBU 打中 phys[j], phys[j+1] -> 一个落 a、一个落 b -> 各是单错 -> 都能纠。
"""
import numpy as np, sys; sys.path.insert(0,'.')
from fp16_ecc_fast import project
from decode_np import decode_groups
import os
#   ★仓库根从本文件位置推出来 —— 写死绝对路径(某台机器的家目录 + 仓库名)的话,
#     换一台机器或换个仓库名就跑不了。
_ROOT = os.path.abspath(os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", ".."))
np.random.seed(33)

d=np.load(os.path.join(_ROOT, "models", "tinystories8m_fp16.npz"))
Wr=d['l0.wq'].astype(np.float16).ravel()[:16*8000]
C=project(Wr,16,2).view(np.uint16).reshape(-1,16)   # 已编码码字
NP=len(C)//2

def getbit(g,i):  return (int(g[i//16])>>(i%16))&1
def flipbit(g,i): g[i//16]^=np.uint16(1<<(i%16))

def run(interleaved,N=20000):
    corr=det=sil=0
    for t in range(N):
        p=np.random.randint(NP)
        a=C[2*p].copy(); b=C[2*p+1].copy()
        a0,b0=C[2*p],C[2*p+1]
        j=np.random.randint(0,511)          # 物理相邻两位 j, j+1
        if interleaved:
            # phys[2i]=a[i], phys[2i+1]=b[i]
            for pj in (j,j+1):
                if pj%2==0: flipbit(a,pj//2)
                else:       flipbit(b,pj//2)
        else:
            # 顺排:phys[0..255]=a, phys[256..511]=b
            for pj in (j,j+1):
                if pj<256: flipbit(a,pj)
                else:      flipbit(b,pj-256)
        oa,sa,da=decode_groups(a[None,:],16,2)
        ob,sb,db=decode_groups(b[None,:],16,2)
        good=(np.array_equal(oa[0]>>2,a0>>2) and np.array_equal(ob[0]>>2,b0>>2))
        if good: corr+=1
        elif da[0] or db[0]: det+=1
        else: sil+=1
    tag="交织 deg=2" if interleaved else "顺排(基线)"
    print(f"  {tag:12} 完全恢复 {corr/N*100:5.1f}%  仅检出 {det/N*100:5.1f}%  静默 {sil}")

print("真实 LLM 权重,物理相邻双错(MBU) 20000 例:")
run(False); run(True)
