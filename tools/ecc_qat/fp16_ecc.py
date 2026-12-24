#!/usr/bin/env python3
"""FP16 权重内嵌 ECC —— 训练感知(ECC-aware)投影算子。

思路(与 INT8 那套的关键区别):
  INT8 量化权重高位是符号扩展,天然空闲 → 事后腾位,零精度损失。
  FP16 每一位都在编码数值,没有空闲 → 只能"占用"低位尾数放校验位,
  再让训练迭代去适应这个约束(网络学会在低位被写死的情况下工作)。

投影算子 Π(W):
  一组 n 个 FP16 权重,每个让出低 k 位尾数当校验位容器;
  用高位(数据位)算 SECDED,写回那 k*n 个容器位。
  前向用 Π(W);反向走 straight-through(与 QAT 处理取整同理)。
"""
import numpy as np

def _data_positions(d, r):
    """汉明码里数据位的位置(1-based),跳过 2 的幂(留给校验位)"""
    pos, p = [], 1
    while len(pos) < d:
        if p & (p - 1):
            pos.append(p)
        p += 1
    return pos

def _hamming(dat_bits, r, pos):
    chk = np.zeros(r, dtype=np.uint8)
    for b, p in zip(dat_bits, pos):
        for j in range(r):
            if (p >> j) & 1:
                chk[j] ^= b
    return chk

def project_group(w16, k):
    """w16: (n,) uint16 视图的一组 FP16 权重;k: 每权重让出的低位数
    返回:低位被改写成校验位之后的 uint16"""
    n = len(w16)
    cont = n * k                      # 容器总位数
    dat_w = 16 - k                    # 每权重的数据位
    d = n * dat_w

    # 汉明校验位数 r:2^r >= d + r + 1
    r = 1
    while (1 << r) < d + r + 1:
        r += 1
    assert r + 1 <= cont, f"容器 {cont} 位装不下 {r}+1 位校验(n={n},k={k})"

    # 数据位 = 每权重的高 dat_w 位
    dat = np.zeros(d, dtype=np.uint8)
    for i, w in enumerate(w16):
        hi = int(w) >> k
        for b in range(dat_w):
            dat[i * dat_w + b] = (hi >> b) & 1

    pos = _data_positions(d, r)
    chk = _hamming(dat, r, pos)
    par = int(dat.sum() + chk.sum()) & 1          # 总奇偶 → DED

    bits = np.concatenate([chk, [par]]).astype(np.uint8)   # r+1 位
    out = w16.copy()
    for idx in range(cont):
        wi, bi = idx // k, idx % k
        v = int(bits[idx]) if idx < len(bits) else 0
        out[wi] = (out[wi] & ~np.uint16(1 << bi)) | np.uint16(v << bi)
    return out

def project(arr_f16, n=16, k=2):
    """对整个权重张量施加 ECC 投影。arr_f16: float16 ndarray"""
    flat = arr_f16.astype(np.float16).ravel().view(np.uint16).copy()
    pad = (-len(flat)) % n
    if pad:
        flat = np.concatenate([flat, np.zeros(pad, dtype=np.uint16)])
    for i in range(0, len(flat), n):
        flat[i:i+n] = project_group(flat[i:i+n], k)
    if pad:
        flat = flat[:-pad]
    return flat.view(np.float16).reshape(arr_f16.shape)

if __name__ == "__main__":
    for n, k in ((16, 2), (16, 3), (32, 2)):
        d = n * (16 - k); r = 1
        while (1 << r) < d + r + 1: r += 1
        print(f"n={n:2d} k={k}: 数据 {d:3d} 位, 容器 {n*k:2d} 位, "
              f"需校验 {r+1:2d} 位 -> {'OK 余 %d' % (n*k-r-1) if n*k >= r+1 else '装不下'}")
