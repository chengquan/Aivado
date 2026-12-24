#!/usr/bin/env python3
"""FP16 权重内嵌 ECC —— 向量化投影(与 fp16_ecc.py 等价,但可跑大张量)。"""
import numpy as np

def _data_positions(d, r):
    pos, p = [], 1
    while len(pos) < d:
        if p & (p - 1): pos.append(p)
        p += 1
    return np.array(pos)

def _plan(n, k):
    dat_w = 16 - k
    d = n * dat_w
    r = 1
    while (1 << r) < d + r + 1: r += 1
    assert r + 1 <= n * k, f"容器不足: n={n} k={k}"
    pos = _data_positions(d, r)
    # H[j, i] = 位置 pos[i] 的第 j 位  → 校验位 j 覆盖哪些数据位
    H = ((pos[None, :] >> np.arange(r)[:, None]) & 1).astype(np.uint8)
    return dat_w, d, r, H

def project(arr_f16, n=16, k=2):
    dat_w, d, r, H = _plan(n, k)
    flat = arr_f16.astype(np.float16).ravel().view(np.uint16).copy()
    pad = (-len(flat)) % n
    if pad: flat = np.concatenate([flat, np.zeros(pad, np.uint16)])
    G = flat.reshape(-1, n)                      # (groups, n)

    hi = (G >> k).astype(np.uint16)              # 数据位:每权重高 dat_w 位
    # 展开成比特 (groups, d)
    bits = ((hi[:, :, None] >> np.arange(dat_w)[None, None, :]) & 1).astype(np.uint8)
    bits = bits.reshape(len(G), d)

    chk = (bits @ H.T) & 1                       # (groups, r) GF(2) 矩阵乘
    par = (bits.sum(1) + chk.sum(1)) & 1         # 总奇偶
    payload = np.concatenate([chk, par[:, None]], 1).astype(np.uint16)  # (groups, r+1)

    out = G.copy()
    mask_lo = np.uint16((1 << k) - 1)
    out &= ~mask_lo                              # 先清空所有容器位
    for idx in range(r + 1):
        wi, bi = idx // k, idx % k
        out[:, wi] |= (payload[:, idx] << bi).astype(np.uint16)
    flat = out.ravel()
    if pad: flat = flat[:-pad]
    return flat.view(np.float16).reshape(arr_f16.shape)
