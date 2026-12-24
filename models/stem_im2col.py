#!/usr/bin/env python3
"""stem_im2col.py -- 把 MobileNetV2 的 stem(3x3 s2 p1, cin=3)改写成 1x1 卷积。

为什么:板上差分实测stem 单层要 134,504 拍 = 1.35ms = 总时间的 7.3%。
  原因是阵列的 Tin 维是【通道归约】维,而 stem 只有 3 个输入通道 —— 补齐到 32 之后
  利用率只有 3/32 = 9.4%,补齐后要算 115.6M MAC,而真正有用的只有 10.8M(浪费 10.67x)。
  它一个层就吃掉全部 pointwise 补齐浪费的 27%。

怎么做:把 3x3x3 = 27 个输入值摊平进 Tin 维(im2col),当成 cin=27 的 1x1 卷积。
  利用率 3/32 → 27/32 = 84%,阵列拍数 112,891 → 12,544。
  不需要改 RTL —— 同一个 run_ci8_pc,只是 k=1、cin=27。

副作用(好的):x0 从 226x224x32 = 1.62MB/图 变成 114x112x32 = 0.41MB/图,小 4 倍,
  板上串口加载也快 4 倍。

本文件只做【数学等价性验证】:im2col 重排后的 1x1 卷积必须和原 3x3 卷积逐位相同。
先在这里验通过,再动打包器和固件 —— 布局类改动最容易静默算错,先离线钉死。
"""
import numpy as np

TOUT = 32


def im2col_input(x, k=3, s=2, p=1):
    """[C,H,W] -> [k*k*C, OH, OW],窗口内的值按 (ky,kx,c) 顺序摊平进通道维。

    ★顺序必须和 im2col_weight 用的一致 —— 这是整个变换唯一的约定,写错就是静默错。
    """
    C, H, W = x.shape
    OH = (H + 2 * p - k) // s + 1
    OW = (W + 2 * p - k) // s + 1
    xp = np.zeros((C, H + 2 * p, W + 2 * p), x.dtype)
    xp[:, p:p + H, p:p + W] = x
    out = np.zeros((k * k * C, OH, OW), x.dtype)
    for ky in range(k):
        for kx in range(k):
            for c in range(C):
                out[(ky * k + kx) * C + c] = xp[c, ky:ky + OH * s:s, kx:kx + OW * s:s]
    return out


def im2col_weight(w, k=3):
    """[CO,C,k,k] -> [CO, k*k*C, 1, 1],与 im2col_input 同一个 (ky,kx,c) 顺序。"""
    CO, C = w.shape[0], w.shape[1]
    o = np.zeros((CO, k * k * C, 1, 1), w.dtype)
    for ky in range(k):
        for kx in range(k):
            for c in range(C):
                o[:, (ky * k + kx) * C + c, 0, 0] = w[:, c, ky, kx]
    return o


def conv_ref(x, w, s, p):
    """整数参考卷积(不做 requant,只比累加值)。"""
    CO, C, KY, KX = w.shape
    H, W = x.shape[1], x.shape[2]
    OH = (H + 2 * p - KY) // s + 1
    OW = (W + 2 * p - KX) // s + 1
    xp = np.zeros((C, H + 2 * p, W + 2 * p), np.int64)
    xp[:, p:p + H, p:p + W] = x
    o = np.zeros((CO, OH, OW), np.int64)
    for co in range(CO):
        for ky in range(KY):
            for kx in range(KX):
                for c in range(C):
                    o[co] += int(w[co, c, ky, kx]) * xp[c, ky:ky + OH * s:s, kx:kx + OW * s:s]
    return o


if __name__ == "__main__":
    rng = np.random.default_rng(0)
    # 用板上真实形状:224x224x3 -> 112x112x32,3x3 s2 p1
    x = rng.integers(-128, 128, size=(3, 224, 224), dtype=np.int64).astype(np.int8)
    w = rng.integers(-64, 64, size=(32, 3, 3, 3), dtype=np.int64).astype(np.int8)

    ref = conv_ref(x, w, s=2, p=1)                       # 原始 3x3 s2 p1
    xc = im2col_input(x, 3, 2, 1)                        # [27,112,112]
    wc = im2col_weight(w, 3)                             # [32,27,1,1]
    got = conv_ref(xc, wc, s=1, p=0)                     # 变成 1x1 s1 p0

    same = np.array_equal(ref, got)
    print("im2col 形状: 输入 %s -> %s,权重 %s -> %s" % (x.shape, xc.shape, w.shape, wc.shape))
    print("阵列拍数: 原 %d(cin=3 补到 32)-> 现 %d(cin=27 补到 32)"
          % (32 * 32 * 3 * 3 * 112 * 112 // 1024, 32 * 32 * 112 * 112 // 1024))
    print("逐位相同:", same)
    if not same:
        d = np.argwhere(ref != got)
        print("  首个差异 @", d[0], ref[tuple(d[0])], got[tuple(d[0])])
        raise SystemExit(1)
    print("===== STEM IM2COL 等价性 PASS =====")
