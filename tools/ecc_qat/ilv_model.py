"""正确的跨组交织:交织必须发生在【编码之前】,不能在编码之后打散码字。

  写路径:  取两组原始权重 -> 按物理相邻位交织 -> 各自编码 -> 存储
  读路径:  读回 -> 各自解码(纠单错) -> 反交织 -> 得回原始两组

这样"物理相邻两位"天然属于两个不同码字,MBU 被拆成两个单错。
之前的错误做法是先编码再交织 —— 码字被打散,校验位对不上数据位,干净数据都报错。
"""
import numpy as np, sys; sys.path.insert(0,'.')
from fp16_ecc_fast import project
from decode_np import decode_groups
import os
#   ★仓库根从本文件位置推出来 —— 写死绝对路径(某台机器的家目录 + 仓库名)的话,
#     换一台机器或换个仓库名就跑不了。
_ROOT = os.path.abspath(os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", ".."))

def _bits(g):
    return np.array([(int(g[i//16])>>(i%16))&1 for i in range(256)],np.uint8)
def _unbits(b):
    g=np.zeros(16,np.uint16)
    for i in range(256):
        if b[i]: g[i//16]|=np.uint16(1<<(i%16))
    return g

def ilv(x,y):
    """把两组的位交叉:结果 a 拿偶数物理位,b 拿奇数物理位"""
    xb,yb=_bits(x),_bits(y); a=np.zeros(256,np.uint8); b=np.zeros(256,np.uint8)
    for i in range(128):
        a[2*i]=xb[2*i];   a[2*i+1]=yb[2*i]
        b[2*i]=xb[2*i+1]; b[2*i+1]=yb[2*i+1]
    return _unbits(a),_unbits(b)

def deilv(a,b):
    ab,bb=_bits(a),_bits(b); x=np.zeros(256,np.uint8); y=np.zeros(256,np.uint8)
    for i in range(128):
        x[2*i]=ab[2*i];   y[2*i]=ab[2*i+1]
        x[2*i+1]=bb[2*i]; y[2*i+1]=bb[2*i+1]
    return _unbits(x),_unbits(y)

if __name__=="__main__":
    np.random.seed(5)
    # 自检:交织/反交织互逆
    x=np.random.randint(0,65536,16).astype(np.uint16)
    y=np.random.randint(0,65536,16).astype(np.uint16)
    a,b=ilv(x,y); x2,y2=deilv(a,b)
    print("交织互逆:",np.array_equal(x,x2) and np.array_equal(y,y2))

    # 正确流程:先交织原始权重,再各自编码
    W=(np.random.randn(2*16)*0.1).astype(np.float16)
    R=W.view(np.uint16).reshape(2,16).copy()
    ra,rb=ilv(R[0],R[1])
    ca=project(ra.view(np.float16),16,2).view(np.uint16)
    cb=project(rb.view(np.float16),16,2).view(np.uint16)
    for nm,c in (("码字a",ca),("码字b",cb)):
        o,s,d=decode_groups(c[None,:],16,2)
        print(f"{nm}: sec={bool(s[0])} ded={bool(d[0])}  (干净应全 False)")

    # ---- 真实权重上的 MBU 对照 ----
    print("\n真实 LLM 权重,相邻双错(MBU) 20000 例:")
    d=np.load(os.path.join(_ROOT, "models", "tinystories8m_fp16.npz"))
    Wr=d['l0.wq'].astype(np.float16).ravel()[:16*4000]
    R=Wr.view(np.uint16).reshape(-1,16)
    np.random.seed(21)
    NP=len(R)//2
    for mode in ("无交织","交织deg2"):
        corr=det=sil=0
        for t in range(20000):
            p=np.random.randint(NP); x,y=R[2*p].copy(),R[2*p+1].copy()
            if mode=="无交织":
                ca=project(x.view(np.float16),16,2).view(np.uint16).copy()
                cb=project(y.view(np.float16),16,2).view(np.uint16).copy()
            else:
                ra,rb=ilv(x,y)
                ca=project(ra.view(np.float16),16,2).view(np.uint16).copy()
                cb=project(rb.view(np.float16),16,2).view(np.uint16).copy()
            # 相邻双错砸在【物理上同一个码字】的相邻两位
            w=np.random.randint(16); bpos=np.random.randint(0,15)
            ca[w]^=np.uint16(3<<bpos)
            oa,sa,da=decode_groups(ca[None,:],16,2)
            ob,sb,db=decode_groups(cb[None,:],16,2)
            if mode=="无交织":
                good=np.array_equal(oa[0]>>2,(project(x.view(np.float16),16,2).view(np.uint16))>>2)
            else:
                gx,gy=deilv(oa[0],ob[0])
                ra0,rb0=ilv(x,y)
                good=np.array_equal(oa[0]>>2, project(ra0.view(np.float16),16,2).view(np.uint16)>>2)
            if good: corr+=1
            elif da[0] or db[0]: det+=1
            else: sil+=1
        print(f"  {mode:8} 完全恢复 {corr/200:5.1f}%  仅检出 {det/200:5.1f}%  静默 {sil}")
