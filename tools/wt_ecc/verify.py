# verify.py -- 权重 ECC 编解码往返 + 单位注错纠正验证。
#   结论见 docs/权重ECC跨组交织-抗MBU.md。
import random
from wt_ecc import encode, decode, layout
random.seed(1)
for B in (5,6,7):
    d,n = layout(B); lo,hi = -(1<<(B-1)), (1<<(B-1))-1
    # round-trip
    bad=0
    for _ in range(5000):
        ws=[random.randint(lo,hi) for _ in range(8)]
        got,st = decode(encode(ws,B),B)
        if got!=ws or st!="ok": bad+=1
    # 单错
    f1=0;n1=0
    for _ in range(3000):
        ws=[random.randint(lo,hi) for _ in range(8)]
        w=encode(ws,B)
        i=random.randrange(d+n)
        got,st = decode(w ^ (1<<i), B); n1+=1
        if got!=ws or st!="corrected": f1+=1
    # 双错
    f2=0;n2=0
    for _ in range(3000):
        ws=[random.randint(lo,hi) for _ in range(8)]
        w=encode(ws,B)
        i,j=random.sample(range(d+n),2)
        got,st = decode(w ^ (1<<i) ^ (1<<j), B); n2+=1
        if st!="detected": f2+=1
    print(f"B={B}: round-trip 失败 {bad}/5000 | 单错纠正失败 {f1}/{n1} | 双错漏检 {f2}/{n2}")
