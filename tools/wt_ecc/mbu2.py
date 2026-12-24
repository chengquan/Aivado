import random
from wt_ecc import _data_positions
random.seed(9)
B=5
# 按 RTL 真实布局:nw 个权重 × 5bit 数据 + r 汉明 + 1 奇偶
def enc(ws,nw,r):
    d=nw*B
    dat=[0]*d
    for i,w in enumerate(ws):
        for k in range(B): dat[i*B+k]=(w>>k)&1
    pos=_data_positions(d,r)
    chk=[0]*r
    for b,p in zip(dat,pos):
        for j in range(r):
            if (p>>j)&1: chk[j]^=b
    par=0
    for b in dat: par^=b
    for c in chk: par^=c
    w=0
    for i,b in enumerate(dat):
        if b: w|=1<<i
    for j,c in enumerate(chk):
        if c: w|=1<<(d+j)
    if par: w|=1<<(d+r)
    return w
def dec(word,nw,r):
    d=nw*B
    dat=[(word>>i)&1 for i in range(d)]
    chk=[(word>>(d+j))&1 for j in range(r)]
    povr=(word>>(d+r))&1
    pos=_data_positions(d,r)
    syn=0
    calc=[0]*r
    for b,p in zip(dat,pos):
        for j in range(r):
            if (p>>j)&1: calc[j]^=b
    for j in range(r):
        if calc[j]^chk[j]: syn|=1<<j
    pc=0
    for b in dat: pc^=b
    for c in chk: pc^=c
    pc^=povr
    if syn!=0 and pc:
        if syn in pos: dat[pos.index(syn)]^=1
        st="corrected"
    elif syn!=0 and not pc: st="detected"
    elif syn==0 and pc:     st="corrected"
    else: st="ok"
    ws=[]
    for i in range(nw):
        v=0
        for k in range(B): v|=dat[i*B+k]<<k
        if v>>(B-1): v-=(1<<B)
        ws.append(v)
    return ws,st

for nw,r in ((8,6),(16,7),(32,8)):     # 与 RTL wt_ecc40/80/160 一致
    d=nw*B; used=d+r+1
    lo,hi=-16,15
    det=sil=luck=0; tot=0
    for _ in range(20000):
        ws=[random.randint(lo,hi) for _ in range(nw)]
        w=enc(ws,nw,r)
        i=random.randrange(used-1)
        got,st=dec(w ^ (1<<i) ^ (1<<(i+1)), nw, r)
        tot+=1
        if st=="detected": det+=1
        elif got!=ws:      sil+=1
        else:              luck+=1
    print(f"wt_ecc{d}_dec (Tin={nw}): 相邻双错 {tot} 例 -> 检出 {det} ({100*det/tot:.1f}%) "
          f"★静默错误 {sil} ({100*sil/tot:.2f}%) 侥幸对 {luck}")
