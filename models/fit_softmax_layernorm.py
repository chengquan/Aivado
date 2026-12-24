#!/usr/bin/env python3
# fit_softmax_layernorm.py -- 用脚本里抄好的实测拍数(T=8),给 Softmax 和 LayerNorm 各试几种拍数公式,
#   打印最小二乘拟合误差和留一法(LOO)误差,用来挑 DSE 里这两个算子的周期模型。
#   用法: python3 models/fit_softmax_layernorm.py(数据写在脚本里,不读文件)
#   原名 fit_smln.py(sm = softmax,ln = layernorm);与 fit_mvm.py 是一对。
def ceil_div(a,b): return (a+b-1)//b
T=8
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
def fit(rows, featfn, label):
    def build(sub): return [[1.0]+featfn(r) for r in sub],[r[-1] for r in sub]
    A,y=build(rows); c=lstsq(A,y)
    def pred(cc,r): return cc[0]+sum(cc[i+1]*f for i,f in enumerate(featfn(r)))
    fit=[abs(pred(c,r)-r[-1])/r[-1] for r in rows]
    loo=[]
    for i in range(len(rows)):
        tr=[rows[j] for j in range(len(rows)) if j!=i]
        A2,y2=build(tr); c2=lstsq(A2,y2)
        loo.append(abs(pred(c2,rows[i])-rows[i][-1])/rows[i][-1] if c2 else 9.9)
    print(f"{label:28s} fit_avg={sum(fit)/len(fit)*100:4.1f}% fit_max={max(fit)*100:4.1f}% | LOO_max={max(loo)*100:4.1f}% LOO_avg={sum(loo)/len(loo)*100:4.1f}%")
    print(f"    coef b0={c[0]:.1f} " + " ".join(f"b{i+1}={c[i+1]:.4f}" for i in range(len(c)-1)))
    return c

# ===== Softmax:(token, cyc) =====
SM=[("sm",16,298),("sm",32,825),("sm",48,2017),("sm",64,3185),("sm",96,7106),("sm",128,12608)]
print("=== SOFTMAX ===")
for r in SM:
    tok=r[1]; cdt=ceil_div(tok,T)
    print(f"  token={tok:3d} cyc={r[2]:6d}  tok^2={tok*tok:6d} tok*cdt={tok*cdt:5d} cyc/tok^2={r[2]/(tok*tok):.4f}")
fit(SM, lambda r:[r[1]*r[1]], "SM  a*tok^2")
fit(SM, lambda r:[r[1]*ceil_div(r[1],T)], "SM  a*tok*cdt")
fit(SM, lambda r:[r[1]*ceil_div(r[1],T), r[1]], "SM  a*tok*cdt + b*tok")
fit(SM, lambda r:[r[1]*r[1], r[1]], "SM  a*tok^2 + b*tok")

# ===== LayerNorm:(token, chin, cyc) =====
LN=[("ln",16,32,435),("ln",32,32,600),("ln",64,32,1193),("ln",128,32,2365),
    ("ln",64,16,666),("ln",64,64,2247),("ln",64,128,4361)]
print("\n=== LAYERNORM ===")
for r in LN:
    tok,ch=r[1],r[2]; cdt=ceil_div(ch,T)
    print(f"  token={tok:3d} chin={ch:3d} cyc={r[3]:5d}  tok*cdt={tok*cdt:5d} tok*ch={tok*ch:6d}")
fit(LN, lambda r:[r[1]*ceil_div(r[2],T)], "LN  a*tok*cdt")
fit(LN, lambda r:[r[1]*r[2]], "LN  a*tok*chin")
fit(LN, lambda r:[r[1]*ceil_div(r[2],T), r[1]], "LN  a*tok*cdt + b*tok")
fit(LN, lambda r:[r[1]*r[2], r[1]], "LN  a*tok*chin + b*tok")
