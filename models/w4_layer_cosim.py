#!/usr/bin/env python3
"""w4_layer_cosim.py -- cut real layers of the W4 (INT4-weight) integer flows into the conv RTL testbench, so the
Python integer golden is checked against the RTL bit for bit (tb_convint8_pc.v with TB_DATA_DIR).

    python3 w4_layer_cosim.py vgg  <vgg16_pc_w4.npz>  <out dir>  <layer> [rows]
    python3 w4_layer_cosim.py r50  <resnet50_pc_w4.npz> <out dir> <op index> [rows]
    (a 7th argument co_max keeps only the first co_max output channels: the testbench issues one call)

ResNet-50 ops: a stride-1 conv without residual, the stem (op 0: run as the deployed 1x1 conv over the im2col'd image,
cin = 3*7*7 = 147, the same transform as stem_im2col / pack_resnet50_x0.py), or -1 = the FC (2048 -> 1000 on the pooled
vector, one pixel, no ReLU).

Writes <out dir>/{act,wt,mult,shift,bias,gold}.hex (one signed 32-bit value per line) and shape.txt with the testbench
macros (TB_CHIN, TB_CHOUT, TB_HIN, TB_WIN, TB_KX, TB_KY, TB_RELU). The slice: image 0 of the npz, the layer's real input
(computed by the same integer forward the golden uses), a few output rows / columns. The testbench has no padding
(PX = PY = 0), so for a padded layer the slice already contains the zero border; the result is the same convolution.
gold = the Python golden's output for that slice (pack_vgg16_pc.conv_pc / resnet50_ref.requant_pc on the same numbers).
"""
import json
import os
import sys

import numpy as np

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)


def write(d, name, arr):
    with open(os.path.join(d, name + ".hex"), "w") as f:
        for v in np.asarray(arr, np.int64).reshape(-1):
            f.write("%08x\n" % (int(v) & 0xFFFFFFFF))


def requant(acc, m, s, b, relu):
    """per-channel HW requant: ((acc*m + rnd) >> s) + b, relu, clamp to INT8 (arithmetic shift)."""
    rnd = np.where(s == 0, 0, np.left_shift(1, np.maximum(s - 1, 0)))
    v = ((acc * m[:, None, None] + rnd[:, None, None]) >> s[:, None, None]) + b[:, None, None]
    if relu:
        v = np.maximum(v, 0)
    return np.clip(v, -128, 127)


def conv_valid(x, W):
    """INT conv, no padding, stride 1. x [CI,H,W], W [CO,CI,KY,KX] -> acc [CO,HO,WO]."""
    CO, CI, KY, KX = W.shape
    _, H, Wd = x.shape
    HO, WO = H - KY + 1, Wd - KX + 1
    acc = np.zeros((CO, HO, WO), np.int64)
    for ky in range(KY):
        for kx in range(KX):
            acc += np.einsum("oc,chw->ohw", W[:, :, ky, kx], x[:, ky:ky + HO, kx:kx + WO])
    return acc


def vgg(npz, layer, rows):
    d = np.load(npz)
    POOL_AFTER = {1, 3, 6, 9, 12}
    W = [d["W_%d" % i].astype(np.int64) for i in range(13)]
    M = [d["M_%d" % i].astype(np.int64) for i in range(13)]
    S = [d["S_%d" % i].astype(np.int64) for i in range(13)]
    B = [d["B_%d" % i].astype(np.int64) for i in range(13)]
    h = d["Xq"][0].astype(np.int64)
    for i in range(layer):                     # the golden's own forward up to this layer's input
        hp = np.pad(h, ((0, 0), (1, 1), (1, 1)))
        h = requant(conv_valid(hp, W[i]), M[i], S[i], B[i], True)
        if i in POOL_AFTER:
            C, H, Wd = h.shape
            h = h.reshape(C, H // 2, 2, Wd // 2, 2).max(axis=(2, 4))
    hp = np.pad(h, ((0, 0), (1, 1), (1, 1)))     # padded input, take `rows` output rows/cols from the top-left
    r = min(rows, h.shape[1])
    x = hp[:, :r + 2, :r + 2]
    gold = requant(conv_valid(x, W[layer]), M[layer], S[layer], B[layer], True)
    return x, W[layer], M[layer], S[layer], B[layer], gold, 1


def r50(npz, op, rows):
    os.environ["R50_NPZ"] = npz
    import resnet50_ref as R
    Z, meta = R.load()
    ds, idx = R.x0_indices(1)
    x0, _ = ds[int(idx[0])]
    dump = []
    R.forward(x0.numpy(), Z, meta, dump=dump)
    if op < 0:                                  # FC: the pooled 2048-vector as a 1x1 image, weights [1000, 2048, 1, 1]
        x = dump[-2][1].astype(np.int64)        # ("gap", [2048, 1, 1])
        W = Z["fc_q"].astype(np.int64)[:, :, None, None]
        Mv, Sv, Bv = (Z["fc_mult"].astype(np.int64), Z["fc_shift"].astype(np.int64), Z["fc_bias"].astype(np.int64))
        gold = requant(conv_valid(x, W), Mv, Sv, Bv, False)
        assert (gold[:, 0, 0] == dump[-1][1].astype(np.int64)[:, 0, 0]).all(), "slice golden != resnet50_ref FC"
        return x, W, Mv, Sv, Bv, gold, 0
    m = meta[op]
    if m["src"] < 0:                            # stem: the deployed 1x1 conv over the im2col'd INT8 image
        import stem_im2col as IM2COL
        h0 = R.quantize_input(x0.numpy(), float(Z["in_scale"]))
        r = rows
        x = IM2COL.im2col_input(h0, m["k"], m["stride"], m["pad"])[:, :r, :r]
        W = IM2COL.im2col_weight(Z["W%d" % op].astype(np.int64), m["k"])
        Mv, Sv, Bv = (Z["M%d" % op].astype(np.int64), Z["S%d" % op].astype(np.int64), Z["B%d" % op].astype(np.int64))
        gold = requant(conv_valid(x, W), Mv, Sv, Bv, bool(m["relu"]))
        assert (gold == dump[op][1].astype(np.int64)[:, :r, :r]).all(), "slice golden != resnet50_ref stem"
        return x, W, Mv, Sv, Bv, gold, int(m["relu"])
    assert m["type"] == "conv" and m["stride"] == 1 and m["res_from"] is None, "pick a stride-1 conv without residual"
    src = dump[m["src"]][1].astype(np.int64)    # this conv's input = its source op's output
    p = m["pad"]
    xp = np.pad(src, ((0, 0), (p, p), (p, p)))
    r = min(rows, src.shape[1])
    k = m["k"]
    x = xp[:, :r + k - 1, :r + k - 1]
    W = Z["W%d" % op].astype(np.int64)
    Mv, Sv, Bv = (Z["M%d" % op].astype(np.int64), Z["S%d" % op].astype(np.int64), Z["B%d" % op].astype(np.int64))
    gold = requant(conv_valid(x, W), Mv, Sv, Bv, bool(m["relu"]))
    ref = dump[op][1].astype(np.int64)[:, :r, :r]          # the golden's own output for the same pixels
    assert (gold == ref).all(), "slice golden != resnet50_ref forward"
    return x, W, Mv, Sv, Bv, gold, int(m["relu"])


def main():
    kind, npz, out, li = sys.argv[1], sys.argv[2], sys.argv[3], int(sys.argv[4])
    rows = int(sys.argv[5]) if len(sys.argv) > 5 else 4
    co_max = int(sys.argv[6]) if len(sys.argv) > 6 else 0
    os.makedirs(out, exist_ok=True)
    x, W, Mv, Sv, Bv, gold, relu = (vgg if kind == "vgg" else r50)(npz, li, rows)
    if co_max:   # one firmware batch: the testbench issues ONE call, so the slice's weights must fit the weight buffer
        W, Mv, Sv, Bv, gold = W[:co_max], Mv[:co_max], Sv[:co_max], Bv[:co_max], gold[:co_max]
    assert W.min() >= -8 and W.max() <= 7, "not INT4 weights"
    for n, a in (("act", x), ("wt", W), ("mult", Mv), ("shift", Sv), ("bias", Bv), ("gold", gold)):
        write(out, n, a)
    CO, CI, KY, KX = W.shape
    with open(os.path.join(out, "shape.txt"), "w") as f:
        f.write("-DTB_CHIN=%d -DTB_CHOUT=%d -DTB_HIN=%d -DTB_WIN=%d -DTB_KX=%d -DTB_KY=%d -DTB_RELU=%d\n"
                % (CI, CO, x.shape[1], x.shape[2], KX, KY, relu))
    print("%s layer %d: CI %d CO %d in %dx%d k %d -> %d outputs, weights in [%d, %d]"
          % (kind, li, CI, CO, x.shape[1], x.shape[2], KX, gold.size, W.min(), W.max()))


if __name__ == "__main__":
    main()
