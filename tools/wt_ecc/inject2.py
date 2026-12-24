# inject2.py -- 权重 ECC 的【双位】注错实验:看 SECDED 能否检出(纠不了双位,只应检出)。
#   结论见 docs/权重ECC跨组交织-抗MBU.md。
import numpy as np, random
from wt_ecc import encode, decode, layout
from pack import pack_plain, unpack_plain
import os
#   ★仓库根从本文件位置推出来 —— 写死绝对路径(某台机器的家目录 + 仓库名)的话,
#     换一台机器或换个仓库名就跑不了。
_ROOT = os.path.abspath(os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", ".."))
random.seed(42)
d=np.load(os.path.join(_ROOT, "models", "resnet20_int8.npz"))
a=d['W_l3b1_c1'].astype(np.int32).ravel()
B=5; dd,nn=layout(B); used=dd+nn
groups=[[int(x) for x in a[i:i+8]] for i in range(0,len(a)-7,8)]
N=20000
# RAD_OFF
silent=0
for _ in range(N):
    g=random.choice(groups); w=pack_plain(g)
    bad=w ^ (1<<random.randrange(64))
    if unpack_plain(bad)!=g: silent+=1
print(f"RAD_OFF (无保护): 静默权重污染 {silent}/{N} = {100*silent/N:.1f}%")
# RAD_ON
cor=0; det=0; sil=0
for _ in range(N):
    g=random.choice(groups); w=encode(g,B)
    bad=w ^ (1<<random.randrange(used))
    got,st=decode(bad,B)
    if st=="corrected": cor+=1
    elif st=="detected": det+=1
    if got!=g: sil+=1
print(f"RAD_ON  (内嵌SECDED): 纠正 {cor}/{N}  检出 {det}/{N}  静默污染 {sil}/{N}")
