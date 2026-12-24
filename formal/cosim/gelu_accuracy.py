#!/usr/bin/env python3
# gelu_accuracy.py —— 量一下硬件的 GELU(gemm_gelu.v,与 Lean 模型 geluLane 逐位相同)离真正的 GELU 有多远。
#   输入是 i8ref gelu-vectors 写的 gelu_all.txt(全部 65536 个输入,每行  x y,十六进制的 FP16 位型):
#       python3 formal/cosim/gelu_accuracy.py /tmp/lean_cosim/gelu_vectors/gelu_all.txt
#   这是用双精度浮点数量的,不是证明。三个量:
#     硬件   = 文件里的 y
#     公式   = x·0.5·(1 + L(x/√2)),L(z) = sgn(z)·(α·(min(|z|, −β) + β)² + 1),用实数算(没有 FP16 的截断)
#     真值   = x·0.5·(1 + erf(x/√2))
#   「硬件 − 公式」是 FP16 运算截断带来的,「公式 − 真值」是二次多项式近似本身的。
import math, sys

ALPHA, BETA = -0.2888, -1.769

def f16(v):
    e = (v >> 10) & 31
    m = v & 1023
    mag = 0.0 if e == 0 else (1024 + m) * 2.0 ** (e - 25)
    return -mag if v & 0x8000 else mag

def gelu(x):
    return x * 0.5 * (1.0 + math.erf(x / math.sqrt(2.0)))

def formula(x):
    z = x / math.sqrt(2.0)
    lp = ALPHA * (min(abs(z), -BETA) + BETA) ** 2 + 1.0
    return x * 0.5 * (1.0 + (lp if z >= 0 else -lp))

rows = []
for line in open(sys.argv[1]):
    p = line.split()
    if len(p) == 2:
        xv, yv = int(p[0], 16), int(p[1], 16)
        if (xv >> 10) & 31 in (0, 31):
            continue            # 指数域 0(当 0)和 31(乘法器会饱和)不算
        rows.append((f16(xv), f16(yv), xv, yv))
rows.sort()
print(f"输入 {len(rows)} 个(指数域 1..30),|x| 从 {min(abs(r[0]) for r in rows):.3g} 到 {max(abs(r[0]) for r in rows):.6g}")

bands = [(-1e9, -4), (-4, -2.5), (-2.5, -2), (-2, -1), (-1, -0.5), (-0.5, -0.125), (-0.125, 0),
         (0, 0.125), (0.125, 0.5), (0.5, 1), (1, 2), (2, 2.5), (2.5, 4), (4, 1e9)]
print("| x 的范围 | 个数 | 硬件 − 真值(最大) | 出在 x = | 硬件 / 真值 − 1(最大) | 公式 − 真值(最大) | 硬件 − 公式(最大) |")
print("|---|---|---|---|---|---|---|")
worst = (0.0, 0.0)
for lo, hi in bands:
    sel = [r for r in rows if lo <= r[0] < hi]
    if not sel:
        continue
    e_ht = max(sel, key=lambda r: abs(r[1] - gelu(r[0])))
    e_ft = max(abs(formula(r[0]) - gelu(r[0])) for r in sel)
    e_hf = max(abs(r[1] - formula(r[0])) for r in sel)
    rel = max((abs(r[1] / gelu(r[0]) - 1.0) for r in sel if abs(gelu(r[0])) > 1e-30), default=0.0)
    a = abs(e_ht[1] - gelu(e_ht[0]))
    if a > worst[0]:
        worst = (a, e_ht[0])
    name = f"[{lo}, {hi})".replace("-1000000000.0", "−∞").replace("1000000000.0", "+∞")
    print(f"| {name} | {len(sel)} | {a:.5f} | {e_ht[0]:.4f} | {rel * 100:.2f}% | {e_ft:.5f} | {e_hf:.5f} |")
print(f"全部:硬件 − 真值 最大 {worst[0]:.5f}(x = {worst[1]:.4f})")

# 按标准正态分布加权的平均绝对误差(每个可表示的 x 管它两边各半格)
num = den = 0.0
for i, r in enumerate(rows):
    lo = rows[i - 1][0] if i > 0 else r[0]
    hi = rows[i + 1][0] if i + 1 < len(rows) else r[0]
    w = math.exp(-r[0] * r[0] / 2.0) * (hi - lo) / 2.0
    num += w * abs(r[1] - gelu(r[0]))
    den += w
print(f"x 服从标准正态分布时,|硬件 − 真值| 的平均:{num / den:.5f}")

# 单调性:真正的 GELU 在 x > −0.7518 上是增的
def ulp(v):                      # 这个位型的一个最低位值多少
    e = (v >> 10) & 31
    return 2.0 ** (max(e, 1) - 25)
drops = [(rows[i - 1][1] - rows[i][1]) / max(ulp(rows[i][3]), ulp(rows[i - 1][3]))
         for i in range(1, len(rows)) if rows[i][0] > -0.75 and rows[i - 1][0] > -0.75 and rows[i][1] < rows[i - 1][1]]
print(f"x > −0.75 上相邻两个可表示的输入、输出反而变小的:{len(drops)} 处,最多小了 {max(drops, default=0):.0f} 个输出的最低位")
neg = [r for r in rows if r[0] < 0]
mn = min(neg, key=lambda r: r[1])
print(f"负半轴上硬件输出的最小值 {mn[1]:.5f},出在 x = {mn[0]:.4f}(真正的 GELU 最小值 −0.16997,在 x = −0.7518)")
