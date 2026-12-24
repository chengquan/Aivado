#!/usr/bin/env python3
# -----------------------------------------------------------------
# mobilenetv2_ref.py -- integer reference forward for MobileNetV2 INT8, written to be
#   BIT-IDENTICAL to what the Aivado convint8 per-channel path computes on the board:
#
#       acc[co]  = sum_over(ci,ky,kx) Wq * q_in                     (int64)
#       out[co]  = clamp_i8( relu? ( ((acc*mult + rnd) >>> shift) + bias ) )
#       rnd      = (shift==0) ? 0 : 1 << (shift-1)     >>> = arithmetic (floor) shift
#       residual = clamp_i8( out + res )
#
#   Depthwise layers are computed here the way the board will run them: as C/TOUT independent
#   TOUTxTOUT DIAGONAL convolutions, so a mismatch in that mapping shows up off-board.
#
#   usage: python3 mobilenetv2_ref.py [n_eval]
# -----------------------------------------------------------------
import os, sys, json
import numpy as np

HERE = os.path.dirname(os.path.abspath(__file__))
NPZ  = os.path.join(HERE, "mobilenetv2_pc.npz")
TOUT = 32                                   # CNN array is 32x32 on zcu102_cnn_from_src_pc100.bit


def requant_pc(acc, mult, shift, bias, relu):
    """Exactly convi8pc_requantize mode1."""
    rnd = np.where(shift > 0, 1 << np.maximum(shift - 1, 0), 0).astype(np.int64)
    o = (acc * mult[:, None, None] + rnd[:, None, None]) >> shift[:, None, None]
    o = o + bias[:, None, None]
    if relu:
        o = np.maximum(o, 0)
    return np.clip(o, -128, 127).astype(np.int64)


def conv_int(feat, Wq, stride, pad, groups):
    """int64 convolution; groups==CI==CO is depthwise."""
    CI, H, W = feat.shape
    CO, CIg, KY, KX = Wq.shape
    Ho = (H + 2 * pad - KY) // stride + 1
    Wo = (W + 2 * pad - KX) // stride + 1
    fp = np.zeros((CI, H + 2 * pad, W + 2 * pad), np.int64)
    fp[:, pad:pad + H, pad:pad + W] = feat
    cols = np.empty((CI, KY, KX, Ho, Wo), np.int64)
    for ky in range(KY):
        for kx in range(KX):
            cols[:, ky, kx] = fp[:, ky:ky + stride * Ho:stride, kx:kx + stride * Wo:stride]
    if groups == 1:
        A = Wq.reshape(CO, CI * KY * KX).astype(np.int64)
        return (A @ cols.reshape(CI * KY * KX, Ho * Wo)).reshape(CO, Ho, Wo)
    # depthwise, run as the board does: TOUT-wide diagonal blocks.
    # A trailing partial group is fine -- the hardware pads CHIN/CHOUT up to TOUT anyway
    # (MobileNetV2's 144-channel depthwise layers end in a 16-channel group).
    assert groups == CI == CO, (groups, CI, CO)
    out = np.zeros((CO, Ho, Wo), np.int64)
    for g0 in range(0, CO, TOUT):
        g1 = min(g0 + TOUT, CO)
        n = g1 - g0
        blk = np.zeros((n, n, KY, KX), np.int64)
        for j in range(n):
            blk[j, j] = Wq[g0 + j, 0]                       # diagonal: each out ch sees only its own in ch
        A = blk.reshape(n, n * KY * KX)
        sub = cols[g0:g1].reshape(n * KY * KX, Ho * Wo)
        out[g0:g1] = (A @ sub).reshape(n, Ho, Wo)
    return out


def forward(x, Z, meta, dump=None):
    """x: float image (already normalised). Returns logits."""
    in_scale = float(Z["in_scale"])
    h = np.clip(np.round(x * in_scale), -128, 127).astype(np.int64)
    tensors = []
    for i, m in enumerate(meta):
        Wq = Z[f"W{i}"].astype(np.int64)
        acc = conv_int(h, Wq, m["stride"], m["pad"], m["groups"])
        o = requant_pc(acc, Z[f"M{i}"].astype(np.int64), Z[f"S{i}"].astype(np.int64),
                       Z[f"B{i}"].astype(np.int64), m["relu"])
        if m["res_from"] is not None:
            o = np.clip(o + tensors[m["res_from"]], -128, 127).astype(np.int64)
        tensors.append(o)
        h = o
        if dump is not None:
            dump.append((m["name"], o.copy()))
    # ---- head, exactly as the accelerator runs it ----
    # 1) pool engine: avg = (sum * ONE_DIV) >> 8, integer reciprocal, floor, saturated to int8
    K = int(Z["pool_k"]); ONE_DIV = int(Z["pool_onediv"])
    s = h.sum(axis=(1, 2))
    pooled = np.clip((s * ONE_DIV) >> 8, -128, 127).astype(np.int64)
    # 2) FC as a 1x1 convolution + per-channel requant (same requant unit as every conv)
    acc = Z["fc_q"].astype(np.int64) @ pooled
    logits = requant_pc(acc[:, None, None],
                        Z["fc_mult"].astype(np.int64), Z["fc_shift"].astype(np.int64),
                        Z["fc_bias"].astype(np.int64), relu=False)[:, 0, 0]
    return logits          # int8-ranged; only the ORDER matters, argmax is the one CPU op left


def main():
    import torch, torchvision
    from torchvision import transforms
    n_eval = int(sys.argv[1]) if len(sys.argv) > 1 else 50

    Z = np.load(NPZ, allow_pickle=True)
    meta = json.loads(str(Z["meta"]))

    net = torchvision.models.mobilenet_v2(weights=None)
    net.load_state_dict(torch.load(os.path.join(HERE, "mobilenet_v2-b0353104.pth"), map_location="cpu"))
    net.eval()

    tf = transforms.Compose([transforms.Resize(256), transforms.CenterCrop(224),
                             transforms.ToTensor(),
                             transforms.Normalize([0.485, 0.456, 0.406], [0.229, 0.224, 0.225])])
    ds = torchvision.datasets.ImageFolder(os.path.join(HERE, "imagenette2-320", "val"), tf)
    g = torch.Generator().manual_seed(1)
    idx = torch.randperm(len(ds), generator=g)[:n_eval]

    # imagenette folder order -> ImageNet class ids
    IMAGENETTE = [0, 217, 482, 491, 497, 566, 569, 571, 574, 701]

    agree = top1 = fp_top1 = 0
    for k, i in enumerate(idx):
        x, lbl = ds[int(i)]
        with torch.no_grad():
            fp = net(x[None]).numpy()[0]
        q = forward(x.numpy(), Z, meta)
        pf, pq = int(fp.argmax()), int(q.argmax())
        agree += (pf == pq)
        top1 += (pq == IMAGENETTE[lbl])
        fp_top1 += (pf == IMAGENETTE[lbl])
        if k < 8:
            print(f"  [{k}] fp32={pf:4d}  int8={pq:4d}  label={IMAGENETTE[lbl]:4d}  {'OK' if pf==pq else 'DIFF'}")
    n = len(idx)
    print(f"\n  int8 vs fp32 top-1 agreement : {agree}/{n} = {100*agree/n:.1f}%")
    print(f"  imagenette top-1  fp32       : {100*fp_top1/n:.1f}%")
    print(f"  imagenette top-1  int8       : {100*top1/n:.1f}%")


if __name__ == "__main__":
    main()
