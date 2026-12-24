#!/usr/bin/env python3
def ceil_div(a,b): return (a+b-1)//b
T=8
# (name, token, wi, wo, trp, cyc)
DATA=[
 ("f2w_16",16,16,8,0,288),("f2w_24",24,24,8,0,335),("f2w_32",32,32,8,0,491),
 ("f2w_48",48,48,8,0,1104),("f2w_64",64,64,8,0,1717),("f2w_96",96,96,8,0,3716),
 ("trp_16",16,8,16,1,207),("trp_24",24,8,24,1,296),("trp_32",32,8,32,1,422),
 ("trp_48",48,8,48,1,869),("trp_64",64,8,64,1,1343),("trp_96",96,8,96,1,2791),
]
def F(r):
    nm,tok,wi,wo,trp,cyc=r
    H=tok; ci=ceil_div(wi,T); co=ceil_div(wo,T)
    return dict(H=H,ci=ci,co=co,Hcico=H*ci*co,tok2=tok*tok,mac=H*wi*wo)
def lstsq(A,y):
    n=len(A[0]);m=len(A)
    ATA=[[sum(A[k][i]*A[k][j] for k in range(m)) for j in range(n)] for i in range(n)]
    ATy=[sum(A[k][i]*y[k] for k in range(m)) for i in range(n)]
    M=[ATA[i][:]+[ATy[i]] for i in range(n)]
    for c in range(n):
        p=max(range(c,n),key=lambda r:abs(M[r][c])); M[c],M[p]=M[p],M[c]
        if abs(M[c][c])<1e-12: return None
        M[c]=[x/M[c][c] for x in M[c]]
        for r in range(n):
            if r!=c:
                f=M[r][c]; M[r]=[M[r][k]-f*M[c][k] for k in range(n+1)]
    return [M[i][n] for i in range(n)]
def run(feat,rows,label):
    def build(sub): return [[1.0]+[F(r)[f] for f in feat] for r in sub],[r[5] for r in sub]
    A,y=build(rows); c=lstsq(A,y)
    def pred(cc,r): return cc[0]+sum(cc[i+1]*F(r)[f] for i,f in enumerate(feat))
    fit=[abs(pred(c,r)-r[5])/r[5] for r in rows]
    loo=[]
    for i in range(len(rows)):
        tr=[rows[j] for j in range(len(rows)) if j!=i]
        A2,y2=build(tr); c2=lstsq(A2,y2)
        loo.append(abs(pred(c2,rows[i])-rows[i][5])/rows[i][5] if c2 else 9.9)
    terms=" + ".join(f"{c[i+1]:.4f}*{f}" for i,f in enumerate(feat))
    print(f"{label:24s} fit_avg={sum(fit)/len(fit)*100:4.1f}% fit_max={max(fit)*100:4.1f}% | LOO_max={max(loo)*100:4.1f}% LOO_avg={sum(loo)/len(loo)*100:4.1f}%")
    print(f"    cyc = {c[0]:.1f} + {terms}")
    return c
f2w=[r for r in DATA if r[4]==0]; trp=[r for r in DATA if r[4]==1]
print("=== 分族(每族 6 点)===")
cf=run(["Hcico"], f2w, "F2W  a*Hcico+b")
ct=run(["Hcico"], trp, "TRP  a*Hcico+b")
print("\n=== 统一(12 点)===")
cu=run(["Hcico"], DATA, "ALL  a*Hcico+b")
# 加 is_trp 哑变量看两族斜率差多少
print("\n各点 cyc/Hcico(看斜率是否随规模稳定):")
for r in DATA:
    f=F(r); print(f"  {r[0]:7s} Hcico={f['Hcico']:5d} cyc={r[5]:5d} 斜率={r[5]/f['Hcico']:.3f}")
# 大点(去掉最小的填充主导点)只看斜率
print("\n=== 去掉 token=16 小点后(填充开销占比大)===")
run(["Hcico"], [r for r in f2w if r[1]>16], "F2W(24+)")
run(["Hcico"], [r for r in trp if r[1]>16], "TRP(24+)")

print("\n=== F2W 用全 6 点公式,逐点看绝对/相对误差(诊断 LOO 大是不是小点artifact)===")
c=[146.9,3.0997]
for r in f2w:
    f=F(r); p=c[0]+c[1]*f['Hcico']
    print(f"  {r[0]:7s} 实测={r[5]:5d} 预测={p:6.0f} 误差={ (p-r[5])/r[5]*100:+5.1f}%  绝对={p-r[5]:+.0f}拍")
print("\n=== 试 max(线性, 地板) 或分段:小 token 单列?其实业务上 MVM 都是 token>=32(序列长)===")
print("MNIST 无 MVM;真实 transformer token 通常 >=32,f2w_16 是极端小点。")
print("→ 结论:F2W/TRP 各自线性公式,标注小token(<24)误差偏大。")
