#!/usr/bin/env python3
"""FP16 权重内嵌 ECC 解码器(NumPy 参考模型,与 RTL 逐位对拍用)。"""
import numpy as np
from fp16_ecc_fast import _plan, _data_positions

def decode_groups(G, n=16, k=2):
    """G: (groups, n) uint16。返回 (纠正后的 G, sec, ded)"""
    dat_w, d, r, H = _plan(n, k)
    pos = _data_positions(d, r)
    hi = (G >> k).astype(np.uint16)
    bits = ((hi[:, :, None] >> np.arange(dat_w)[None, None, :]) & 1).astype(np.uint8)
    bits = bits.reshape(len(G), d)

    chk_calc = (bits @ H.T) & 1
    # ★总奇偶必须用【收到的】校验位,不能用重算的 —— 重算值会随数据位一起变,
    #   两处变化在模 2 下抵消,导致单错被误判成双错(实测 108/224 数据位受影响)。

    # 从容器位读回存的校验位/奇偶位
    chk_rx = np.zeros((len(G), r), np.uint8)
    for j in range(r):
        wi, bi = j // k, j % k
        chk_rx[:, j] = (G[:, wi] >> bi) & 1
    wi, bi = r // k, r % k
    par_rx = ((G[:, wi] >> bi) & 1).astype(np.uint8)

    par_calc = (bits.sum(1) + chk_rx.sum(1)) & 1
    syn = (((chk_calc ^ chk_rx) * (1 << np.arange(r))).sum(1)).astype(np.int64)
    pd  = (par_calc != par_rx)

    sec = (syn != 0) & pd
    ded = (syn != 0) & ~pd
    out = G.copy()
    # 单错纠正:syndrome 值 = 出错数据位的汉明位置
    idx = np.where(sec)[0]
    if len(idx):
        p2i = {int(p): i for i, p in enumerate(pos)}
        for gi in idx:
            di = p2i.get(int(syn[gi]))
            if di is None:            # 指向校验位自身,数据无恙
                continue
            wi2, bi2 = di // dat_w, di % dat_w
            out[gi, wi2] ^= np.uint16(1 << (bi2 + k))
    return out, sec, ded
