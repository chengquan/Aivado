# mbu.py -- 多位翻转(MBU)注错实验:验证跨组交织能把相邻多位打散到不同码字。
#   random.seed(9) 固定,结果可复现;结论见 docs/权重ECC跨组交织-抗MBU.md。
import random
from wt_ecc import encode, decode, layout
random.seed(9)
B=5
for nw in (8,16):
    d,n=layout(nw); used=d+n
    lo,hi=-(1<<(B-1)),(1<<(B-1))-1
    det=0; sil=0; mis=0; tot=0
    for _ in range(20000):
        ws=[random.randint(lo,hi) for _ in range(nw)]
        w=encode(ws,B)
        i=random.randrange(used-1)          # 相邻两位
        bad=w ^ (1<<i) ^ (1<<(i+1))
        got,st=decode(bad,B); tot+=1
        if st=="detected": det+=1
        elif got!=ws:      sil+=1            # 静默错误:最危险
        else:              mis+=1            # 恰好还原对了
    print(f"Tin={nw:2d} 相邻双错 {tot} 例: 检出 {det} ({100*det/tot:.1f}%) "
          f"静默错误 {sil} ({100*sil/tot:.2f}%) 侥幸正确 {mis}")
