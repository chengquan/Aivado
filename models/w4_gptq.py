#!/usr/bin/env python3
"""w4_gptq.py -- INT4 conv weights for the INT8 conv's INT4 weight tier (CONV_WT_FMT_SET = 16'h0001), shared by the
per-channel PTQ flows (vgg16_pc_ptq.py, resnet50_pc_ptq.py; W4=1).

    Wint, s = gptq_int4(W_raw, X_int, stride=1, padding=1)

W_raw  float conv weight [CO, CI, KY, KX] (raw, BN not folded -- the flows keep BN in the per-channel requant);
X_int  the layer's INT8 input on the calibration images, exactly as the integer flow produces it (earlier layers
       already INT4), [N, CI, H, W];
Wint   int64 [CO, CI, KY, KX] in [-7, 7];  s  float [CO]: W_raw ~ Wint * s[:, None, None, None].
The flows fold s into the per-channel requant scale (mult / shift), so the hardware sees plain INT4 integers.
Method (models/cnn_ptq4.py, measured there): per-output-channel MSE-optimal clipping for s, then GPTQ with act-order and
1 % damping on the layer's input Gram matrix H = sum x x^T.
Also pack_nibbles(): the DRAM layout of the INT4 tier -- the INT8 flows' weight byte stream with two weights per byte,
weight 2k in the low nibble, 2k+1 in the high nibble (conv_dma_wt2buf splits a beat low bits first).
"""
import numpy as np
import torch
import torch.nn.functional as F

import cnn_ptq4 as P

QMAX = 7


def gram(X_int, kernel, stride, padding, bs=16):
    """H = sum over output positions of the unfolded input column x x^T (float64)."""
    K = X_int.shape[1] * kernel[0] * kernel[1]
    H = torch.zeros(K, K, dtype=torch.float64)
    for i in range(0, X_int.shape[0], bs):
        u = F.unfold(X_int[i:i + bs].double(), kernel, padding=padding, stride=stride)   # [B, K, L]
        u = u.permute(1, 0, 2).reshape(K, -1)
        H += u @ u.t()
    return H


def gptq_int4(W_raw, X_int, stride=1, padding=1):
    CO = W_raw.shape[0]
    W2 = W_raw.detach().reshape(CO, -1).float()
    s = P.scale_mse(W2)
    H = gram(X_int, tuple(W_raw.shape[2:]), stride, padding)
    Q = P.q_gptq(W2, H, s)
    Wint = torch.clamp(torch.round(Q / s[:, None]), -QMAX, QMAX).to(torch.int64)
    return Wint.reshape(W_raw.shape), s


def gptq_int4_H(W_raw, H):
    """Same as gptq_int4, from an already accumulated Gram matrix H (K = CI*KY*KX; a linear layer is a 1x1 conv)."""
    CO = W_raw.shape[0]
    W2 = W_raw.detach().reshape(CO, -1).float()
    s = P.scale_mse(W2)
    Q = P.q_gptq(W2, H, s)
    Wint = torch.clamp(torch.round(Q / s[:, None]), -QMAX, QMAX).to(torch.int64)
    return Wint.reshape(W_raw.shape), s


def pack_nibbles(stream):
    """INT8-layout weight stream (values in [-8, 7], even length) -> INT4 bytes, weight 2k low nibble."""
    a = np.asarray(stream, dtype=np.int64)
    assert a.size % 2 == 0 and a.min() >= -8 and a.max() <= 7, (a.size, a.min(), a.max())
    lo = a[0::2] & 0xF
    hi = a[1::2] & 0xF
    return (lo | (hi << 4)).astype(np.uint8)
