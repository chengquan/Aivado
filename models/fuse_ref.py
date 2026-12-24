#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""fuse_ref.py -- 在 Python 里钉死【融合后的计算顺序与逐层算的结果逐位相同】。

为什么需要:融合改的是"中间结果什么时候在哪儿",属于布局/时序类改动 ——
这类改动最容易【静默算错】(同类问题:stem im2col 的 (ky,kx,c) 顺序、
depthwise 的条带边界 Py/Hin)。规矩是:动 RTL 之前,先离线证明等价。

融合要做的事:逐层做法是
    扩张pw 整层算完 → 落 DRAM → dw 整层读回来算 → 落 DRAM → 投影pw 读回来
融合后是按【条带】流水:
    扩张pw 出一条 → 留片上 → dw 吃掉它(需要 k 行上下文)→ 出一条 → 留片上 → 投影pw 吃掉
本文件验证:**逐条带流水的结果 == 整层顺序算的结果**,逐位。

关键的正确性条件(写错就是静默错,和 depthwise 条带边界同一类):
  ① dw 需要 k 行上下文,所以扩张pw 必须【领先 dw 至少 (k-1)/2 行】,否则 dw 读到还没算出来的行;
  ② 图像第一行之上、最后一行之下才补零 —— 条带内部的上下文是真实数据(depthwise 条带边界的错误就在这一条);
  ③ 投影pw 需要【一个像素的全部通道】才能做通道归约,所以 dw 的输出要按整行缓冲齐所有通道组
     才能喂给它 —— 这决定片上缓冲要多大,本文件把它算出来。

用法(不需要 torch):python3 models/fuse_ref.py
"""
import numpy as np

TOUT = 32


def requant(acc, mult, shift, bias, relu):
    """与 mobilenetv2_ref.requant_pc 同一套整数语义(逐位镜像 convi8pc_requantize mode1)。"""
    rnd = np.where(shift > 0, 1 << np.maximum(shift - 1, 0), 0).astype(np.int64)
    o = (acc * mult[:, None, None] + rnd[:, None, None]) >> shift[:, None, None]
    o = o + bias[:, None, None]
    if relu:
        o = np.maximum(o, 0)
    return np.clip(o, -128, 127).astype(np.int64)


def conv1x1(x, w, m, sh, b, relu):
    """1x1 卷积 + per-channel requant。x:[CI,H,W] w:[CO,CI]"""
    CI, H, W = x.shape
    acc = np.tensordot(w.astype(np.int64), x, axes=([1], [0]))      # [CO,H,W]
    return requant(acc, m, sh, b, relu)


def depthwise(x, w, m, sh, b, relu, stride, pad):
    """逐通道 3x3 + requant。x:[C,H,W] w:[C,k,k]"""
    C, H, W = x.shape
    k = w.shape[1]
    OH = (H + 2 * pad - k) // stride + 1
    OW = (W + 2 * pad - k) // stride + 1
    xp = np.zeros((C, H + 2 * pad, W + 2 * pad), np.int64)
    xp[:, pad:pad + H, pad:pad + W] = x
    acc = np.zeros((C, OH, OW), np.int64)
    for ky in range(k):
        for kx in range(k):
            acc += w[:, ky, kx][:, None, None] * xp[:, ky:ky + OH * stride:stride,
                                                       kx:kx + OW * stride:stride]
    return requant(acc, m, sh, b, relu)


def unfused(x, W1, P1, Wd, Pd, W2, P2, stride, pad):
    """逐层做法:三层各自整层算完、中间结果落 DRAM。"""
    a = conv1x1(x, W1, *P1, relu=True)
    b = depthwise(a, Wd, *Pd, relu=True, stride=stride, pad=pad)
    c = conv1x1(b, W2, *P2, relu=False)
    return a, b, c


def fused(x, W1, P1, Wd, Pd, W2, P2, stride, pad, strip):
    """融合后的做法:扩张pw 按条带出、dw 立刻吃掉、dw 输出按行攒齐通道再喂投影pw。
    ★这里【只改计算顺序,不改任何算术】—— 所以结果必须与 unfused 逐位相同。
    实现上用"按需算 a 的某几行"来模拟片上交接:dw 要第 r 行上下文时,a 的那几行必须已经算出。
    """
    CI, H, W = x.shape
    CO1 = W1.shape[0]
    k = Wd.shape[1]
    OH = (H + 2 * pad - k) // stride + 1
    a_rows = {}                       # 片上只保留少数几行 —— 这里记录同时存活的最大行数
    live_max = 0
    b_out = []
    for oy in range(OH):
        need = [oy * stride + ky - pad for ky in range(k)]          # dw 这一行要的 a 行号
        for r in need:
            if 0 <= r < H and r not in a_rows:
                # 只算 a 的第 r 行(扩张pw 是 1x1,逐像素独立,所以能单行算)
                a_rows[r] = conv1x1(x[:, r:r + 1, :], W1, *P1, relu=True)[:, 0, :]
        # 丢掉不会再用到的行(片上缓冲只需要滑动窗口)
        keep = set()
        for o2 in range(oy, OH):
            for ky in range(k):
                keep.add(o2 * stride + ky - pad)
            if (o2 * stride - pad) > max(need):
                break
        a_rows = {r: v for r, v in a_rows.items() if r in keep}
        live_max = max(live_max, len(a_rows))
        # 用这 k 行算 dw 的第 oy 行
        win = np.zeros((CO1, k, W + 2 * pad), np.int64)
        for j, r in enumerate(need):
            if 0 <= r < H:
                win[:, j, pad:pad + W] = a_rows[r]
        acc = np.zeros((CO1, 1, (W + 2 * pad - k) // stride + 1), np.int64)
        for ky in range(k):
            for kx in range(k):
                acc[:, 0, :] += Wd[:, ky, kx][:, None] * win[:, ky, kx::stride][:, :acc.shape[2]]
        b_out.append(requant(acc, *Pd, relu=True)[:, 0, :])
    b = np.stack(b_out, axis=1)                                      # [C,OH,OW]
    c = conv1x1(b, W2, *P2, relu=False)
    return b, c, live_max


if __name__ == "__main__":
    rng = np.random.default_rng(7)
    # 板上真实形状:L3(16->96,112x112)-> L4dw(96,k3 s2)-> L5(96->24,56x56)
    H = W = 16          # 缩小尺寸跑得快;算术与顺序逻辑与 112 完全一样
    CI, CE, CO = 16, 96, 24
    x  = rng.integers(-128, 128, (CI, H, W)).astype(np.int64)
    W1 = rng.integers(-64, 64, (CE, CI)).astype(np.int64)
    Wd = rng.integers(-64, 64, (CE, 3, 3)).astype(np.int64)
    W2 = rng.integers(-64, 64, (CO, CE)).astype(np.int64)
    def P(n): return (rng.integers(150, 200, n).astype(np.int64),
                      rng.integers(14, 17, n).astype(np.int64),
                      (rng.integers(0, 7, n) - 3).astype(np.int64))
    P1, Pd, P2 = P(CE), P(CE), P(CO)

    a_u, b_u, c_u = unfused(x, W1, P1, Wd, Pd, W2, P2, stride=2, pad=1)
    b_f, c_f, live = fused(x, W1, P1, Wd, Pd, W2, P2, stride=2, pad=1, strip=4)

    ok_b = np.array_equal(b_u, b_f)
    ok_c = np.array_equal(c_u, c_f)
    print("形状: x%s -> 扩张%s -> dw%s -> 投影%s" % (x.shape, a_u.shape, b_u.shape, c_u.shape))
    print("dw 输出逐位相同 :", ok_b)
    print("投影输出逐位相同:", ok_c)
    print("片上同时需要保留的【扩张pw 行数】最大 = %d 行(k=%d s=%d)" % (live, 3, 2))
    print("  → 112 宽、96 通道(补齐 96)时 = %d 行 x 112 x 96 = %.1f KB"
          % (live, live * 112 * 96 / 1024))
    print("  → dw 引擎现有行缓冲 8 行 x 128 列 x 32 通道 = 32 KB,"
          "按【一个通道组】流水时 %d 行 x 112 x 32 = %.1f KB,装得下"
          % (live, live * 112 * 32 / 1024))
    if not (ok_b and ok_c):
        d = np.argwhere(b_u != b_f)
        if len(d): print("  首个差异 @", d[0], b_u[tuple(d[0])], b_f[tuple(d[0])])
        raise SystemExit(1)
    print("===== 融合顺序等价性 PASS(只改顺序,算术逐位不变)=====")
