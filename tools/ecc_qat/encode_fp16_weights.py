#!/usr/bin/env python3
"""离线编码:把 FP16 权重打上内嵌 SECDED,供 common_misc_wt_ecc_fp16_dec 解码。

用法:
  python3 encode_fp16_weights.py <in.npz> <out.npz> [--k 2] [--n 16]

硬件侧只需解码器 —— 校验位在这里生成,占用每个 FP16 的低 k 位尾数。
存储与 DMA 带宽零增加;代价是尾数有效位从 10 降到 10-k。
实测(TinyStories 全部权重张量):k=2 时权重相对误差 0.128%。
"""
import numpy as np, argparse, sys, os
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from fp16_ecc_fast import project

if __name__ == "__main__":
    ap = argparse.ArgumentParser()
    ap.add_argument("src"); ap.add_argument("dst")
    ap.add_argument("--n", type=int, default=16)
    ap.add_argument("--k", type=int, default=2)
    a = ap.parse_args()

    d = np.load(a.src)
    out = {}; tot = 0; err_acc = 0.0
    for key in d.files:
        arr = d[key]
        if arr.dtype != np.float16 or arr.ndim < 2:
            out[key] = arr; continue
        p = project(arr, n=a.n, k=a.k)
        f0, f1 = arr.astype(np.float32), p.astype(np.float32)
        den = np.linalg.norm(f0)
        if den > 0:
            err_acc += (np.linalg.norm(f0 - f1) / den) * arr.size
        tot += arr.size
        out[key] = p
    np.savez(a.dst, **out)
    print(f"编码完成 n={a.n} k={a.k}: {tot} 个 FP16 权重")
    print(f"  加权平均相对误差 {100*err_acc/max(tot,1):.4f}%")
    print(f"  -> {a.dst}")
