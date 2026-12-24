#!/usr/bin/env python3
"""离线权重编码:把 INT8 权重打包成带内嵌 SECDED 的 64/128/256 位字。

用法:
  python3 encode_weights.py <in.npz> <out.npz> [--tin 8|16|32]

硬件侧只需解码器(common_misc_wt_ecc40_dec.v),不需要 encoder —— 校验位在这里生成,
藏进量化权重的空闲高位,存储与 DMA 带宽零增加。
"""
import numpy as np, sys, argparse
sys.path.insert(0, __file__.rsplit('/',1)[0])
from wt_ecc import encode, decode, layout

B = 5

def encode_tensor(arr, nw):
    flat = arr.astype(np.int32).ravel()
    lo, hi = -(1 << (B-1)), (1 << (B-1)) - 1
    clipped = int(((flat < lo) | (flat > hi)).sum())
    flat = np.clip(flat, lo, hi)
    pad = (-len(flat)) % nw
    padded = np.concatenate([flat, np.zeros(pad, dtype=np.int32)])
    words = [encode([int(x) for x in padded[i:i+nw]], B)
             for i in range(0, len(padded), nw)]
    return words, len(flat), clipped

if __name__ == "__main__":
    ap = argparse.ArgumentParser()
    ap.add_argument("src"); ap.add_argument("dst")
    ap.add_argument("--tin", type=int, default=16, choices=(8,16,32))
    a = ap.parse_args()
    nw = a.tin
    d = np.load(a.src)
    out = {}; tot = 0; clip = 0
    for k in d.files:
        arr = d[k]
        if arr.ndim < 2 or not k.startswith("W_"):
            out[k] = arr; continue          # 只编码卷积权重
        words, n, c = encode_tensor(arr, nw)
        nbytes = (nw*B + 16) // 8 + 1
        out[k] = np.array([[(w >> (8*i)) & 0xFF for i in range(nbytes)]
                           for w in words], dtype=np.uint8)
        out[k + "__shape"] = np.array(arr.shape)
        tot += n; clip += c
    np.savez(a.dst, **out)
    print(f"编码完成 tin={nw}: {tot} 个权重, 裁剪 {clip} ({100*clip/max(tot,1):.3f}%)")
    print(f"  -> {a.dst}")
