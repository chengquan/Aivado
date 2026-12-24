#!/usr/bin/env python3
# -----------------------------------------------------------------
# resnet50_ref.py -- integer reference forward for ResNet-50 INT8 (ImageNet), written to be
#   BIT-IDENTICAL to what the convint8 per-channel path + pool engine compute on the board:
#
#       acc[co]  = sum_over(ci,ky,kx) Wq * q_in                          (integer)
#       out[co]  = clamp_i8( relu? ( ((acc*mult + rnd) >>> shift) + bias ) )
#       rnd      = (shift==0) ? 0 : 1 << (shift-1)        >>> = arithmetic (floor) shift
#       residual = clamp_i8( out + res ), then max(.,0) when the add is followed by ReLU
#                  (CONV_REG_28[0] ResAdd_relu -- every bottleneck's last conv)
#       maxpool  = 3x3 stride 2, padding compared as 0 (the pool engine's rule; inputs are >= 0)
#       GAP      = (sum*ONE_DIV) >> 8, plus bit 7 of the product unless the bit is built
#                  POOL_AVG_FLOOR (the CNN bits built by build_cnn_from_src*.tcl round)
#
#   The op list is a flat graph: every op names the op that produces its input ("src") and, for
#   the last conv of a block, the op that produces the shortcut ("res_from").
#
#   The convolutions run through torch in float64. Every partial sum is an integer below 2^53
#   (|acc| <= 127*128*4608 < 2^27), so the float result is the exact integer.
#
#   usage: python3 resnet50_ref.py [n_eval]            FP32 vs INT8 on Imagenette val (1000-way head;
#                                                      0 = all 3,925; mostly ImageNet TRAIN images,
#                                                      so read it as INT8-vs-FP32 agreement)
#          python3 resnet50_ref.py --ilsvrc [n_calib]  top-1 on the ILSVRC2012 validation images
#                                                      inside Imagenette (500, minus calibration)
#          python3 resnet50_ref.py --sum [image=0]     per-layer full-byte sum32 (board -DDUMP_SUM)
#   data : AIVADO_MODEL_DIR (default: this directory) holds resnet50_pc.npz, the .pth and
#          imagenette2-320/.
# -----------------------------------------------------------------
import json
import os
import sys

import numpy as np

HERE = os.path.dirname(os.path.abspath(__file__))
DATA = os.environ.get("AIVADO_MODEL_DIR", HERE)
NPZ = os.environ.get("R50_NPZ", os.path.join(DATA, "resnet50_pc.npz"))   # R50_NPZ: e.g. the INT4-weight resnet50_pc_w4.npz
WPTH = os.path.join(DATA, "resnet50-0676ba61.pth")
IMNETTE = os.path.join(DATA, "imagenette2-320")
TOUT = 32
# imagenette folder order -> ImageNet class ids
IMAGENETTE = [0, 217, 482, 491, 497, 566, 569, 571, 574, 701]
X0_SEED = 1                      # image order shared by pack_resnet50_x0.py and --sum


def requant_pc(acc, mult, shift, bias, relu):
    """Exactly convi8pc_requantize mode1. acc: int64 [C,H,W]."""
    rnd = np.where(shift > 0, 1 << np.maximum(shift - 1, 0), 0).astype(np.int64)
    o = (acc * mult[:, None, None] + rnd[:, None, None]) >> shift[:, None, None]
    o = o + bias[:, None, None]
    if relu:
        o = np.maximum(o, 0)
    return np.clip(o, -128, 127).astype(np.int64)


def conv_int(feat, Wq, stride, pad):
    """Exact integer convolution via float64 (see banner)."""
    import torch
    x = torch.from_numpy(feat.astype(np.float64))[None]
    w = torch.from_numpy(Wq.astype(np.float64))
    y = torch.nn.functional.conv2d(x, w, stride=stride, padding=pad)[0].numpy()
    return np.rint(y).astype(np.int64)


def maxpool_int(feat, k, s, p):
    """KxK max pool, padding compared as 0 (pool engine: min/max padding = 0)."""
    C, H, W = feat.shape
    Ho = (H + 2 * p - k) // s + 1
    Wo = (W + 2 * p - k) // s + 1
    fp = np.zeros((C, H + 2 * p, W + 2 * p), np.int64)
    fp[:, p:p + H, p:p + W] = feat
    out = np.full((C, Ho, Wo), -(1 << 40), np.int64)
    for ky in range(k):
        for kx in range(k):
            out = np.maximum(out, fp[:, ky:ky + s * Ho:s, kx:kx + s * Wo:s])
    return out


def gap_int(feat, onediv, floor=False):
    """Pool engine avg: product = sum*ONE_DIV (16 bit), out = product[15:8] (+ product[7])."""
    s = feat.sum(axis=(1, 2))
    p = s * onediv
    o = p >> 8
    if not floor:
        o = o + ((p >> 7) & 1)
    return np.clip(o, -128, 127).astype(np.int64)


def quantize_input(x, in_scale):
    return np.clip(np.round(x * in_scale), -128, 127).astype(np.int64)


def forward(x, Z, meta, dump=None, avg_floor=False, h0=None):
    """x: float image [3,224,224] (already normalised). Returns INT8-ranged logits [1000].
    h0: an already-quantised first-layer input instead of x (verify_pack_resnet50.py feeds the
    im2col'd image it unpacked from the x0 blob)."""
    if h0 is None:
        h0 = quantize_input(x, float(Z["in_scale"]))
    T = []
    for i, m in enumerate(meta):
        src = h0 if m["src"] < 0 else T[m["src"]]
        if m["type"] == "pool":
            o = maxpool_int(src, m["k"], m["stride"], m["pad"])
        else:
            acc = conv_int(src, Z[f"W{i}"], m["stride"], m["pad"])
            o = requant_pc(acc, Z[f"M{i}"].astype(np.int64), Z[f"S{i}"].astype(np.int64),
                           Z[f"B{i}"].astype(np.int64), m["relu"])
            if m["res_from"] is not None:
                o = np.clip(o + T[m["res_from"]], -128, 127)
                if m["res_relu"]:
                    o = np.maximum(o, 0)
        T.append(o)
        if dump is not None:
            dump.append((m["name"], o.copy()))
    pooled = gap_int(T[-1], int(Z["pool_onediv"]), floor=avg_floor)
    acc = Z["fc_q"].astype(np.int64) @ pooled
    logits = requant_pc(acc[:, None, None], Z["fc_mult"].astype(np.int64), Z["fc_shift"].astype(np.int64),
                        Z["fc_bias"].astype(np.int64), relu=False)[:, 0, 0]
    if dump is not None:
        dump.append(("gap", pooled[:, None, None].copy()))
        dump.append(("fc", logits[:, None, None].copy()))
    return logits


def sum32(o):
    """Firmware DUMP_SUM: channel group -> real output row -> (column, lane); s = s*31 + byte."""
    C, H, W = o.shape
    CP = (C + TOUT - 1) // TOUT * TOUT
    p = np.zeros((CP, H, W), np.int64)
    p[:C] = o
    b = p.reshape(CP // TOUT, TOUT, H, W).transpose(0, 2, 3, 1).reshape(-1).astype(np.uint8)
    s = 0
    for v in b.tolist():
        s = (s * 31 + v) & 0xFFFFFFFF
    return s


def load():
    Z = np.load(NPZ, allow_pickle=True)
    return Z, json.loads(str(Z["meta"]))


def dataset(split="val"):
    import torchvision
    from torchvision import transforms
    tf = transforms.Compose([transforms.Resize(256), transforms.CenterCrop(224), transforms.ToTensor(),
                             transforms.Normalize([0.485, 0.456, 0.406], [0.229, 0.224, 0.225])])
    return torchvision.datasets.ImageFolder(os.path.join(IMNETTE, split), tf)


def x0_indices(n):
    import torch
    ds = dataset("val")
    g = torch.Generator().manual_seed(X0_SEED)
    return ds, torch.randperm(len(ds), generator=g)[:n]


def calib_indices(n):
    """The Imagenette TRAIN images resnet50_pc_ptq.py calibrates on (fixed seed)."""
    import torch
    ds = dataset("train")
    g = torch.Generator().manual_seed(0)
    return ds, torch.randperm(len(ds), generator=g)[:n]


def fp32_model():
    import torch
    import torchvision
    net = torchvision.models.resnet50(weights=None)
    net.load_state_dict(torch.load(WPTH, map_location="cpu"))
    net.eval()
    return net


def main_sum(which):
    Z, meta = load()
    ds, idx = x0_indices(max(4, which + 1))
    x, _ = ds[int(idx[which])]
    dump = []
    logits = forward(x.numpy(), Z, meta, dump=dump)
    for i, (name, o) in enumerate(dump):
        print("L%d %s sum=0x%08x" % (i, name, sum32(o)))
    s = 0                                   # the firmware's last line: the 1000 logits, unpadded
    for v in logits.astype(np.uint8).tolist():
        s = (s * 31 + v) & 0xFFFFFFFF
    print("LOGITS sum=0x%08x" % s)
    print("PRED pred=%d logit=%d" % (int(logits.argmax()), int(logits.max())))


def main_eval(n_eval, start=0):
    import torch
    Z, meta = load()
    net = fp32_model()
    ds = dataset("val")
    g = torch.Generator().manual_seed(7)
    order = torch.randperm(len(ds), generator=g)
    idx = order[start:start + n_eval] if n_eval > 0 else order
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
        if (k + 1) % 100 == 0 or k + 1 == len(idx):
            n = k + 1
            print("  [%d] fp32 top-1 %.2f%%  int8 top-1 %.2f%%  agree %.2f%%"
                  % (n, 100 * fp_top1 / n, 100 * top1 / n, 100 * agree / n), flush=True)
    n = len(idx)
    print("\n  images                         : %d (Imagenette val, 10 classes, scored with the 1000-way head)" % n)
    print("  int8 vs fp32 top-1 agreement   : %d/%d = %.2f%%" % (agree, n, 100 * agree / n))
    print("  top-1  fp32                    : %d/%d = %.2f%%" % (fp_top1, n, 100 * fp_top1 / n))
    print("  top-1  int8 (integer reference): %d/%d = %.2f%%" % (top1, n, 100 * top1 / n))


def main_ilsvrc(n_calib):
    """Top-1 on the genuine ImageNet validation images that Imagenette contains.

    Imagenette is a 10-class subset of ImageNet whose own train/val split mixes ImageNet's train
    and validation images; the ones that come from ImageNet's validation set keep their file name
    (ILSVRC2012_val_*.JPEG): 50 per class, 500 in all, spread over both Imagenette splits. Those
    500 were never seen in training, so top-1 on them is a real (if small, 10-class) validation
    number. Images that the quantisation was calibrated on are left out."""
    import torch
    Z, meta = load()
    net = fp32_model()
    tr, cal = calib_indices(n_calib)
    used = {os.path.basename(tr.samples[int(i)][0]) for i in cal}
    va = dataset("val")
    items = [(p, l) for ds in (tr, va) for p, l in ds.samples if os.path.basename(p).startswith("ILSVRC2012_val_")]
    left = sum(1 for p, _ in items if os.path.basename(p) in used)
    items = [(p, l) for p, l in items if os.path.basename(p) not in used]
    agree = top1 = fp_top1 = 0
    for k, (p, lbl) in enumerate(items):
        x = va.transform(va.loader(p))
        with torch.no_grad():
            fp = net(x[None]).numpy()[0]
        q = forward(x.numpy(), Z, meta)
        pf, pq = int(fp.argmax()), int(q.argmax())
        agree += (pf == pq)
        top1 += (pq == IMAGENETTE[lbl])
        fp_top1 += (pf == IMAGENETTE[lbl])
        if (k + 1) % 100 == 0:
            print("  [%d] fp32 %.2f%%  int8 %.2f%%" % (k + 1, 100 * fp_top1 / (k + 1), 100 * top1 / (k + 1)), flush=True)
    n = len(items)
    print()
    print("  images                         : %d ILSVRC2012 validation images of the 10 Imagenette classes" % n)
    print("                                   (%d more were used for calibration and are left out); 1000-way head" % left)
    print("  int8 vs fp32 top-1 agreement   : %d/%d = %.2f%%" % (agree, n, 100 * agree / n))
    print("  top-1  fp32                    : %d/%d = %.2f%%" % (fp_top1, n, 100 * fp_top1 / n))
    print("  top-1  int8 (integer reference): %d/%d = %.2f%%" % (top1, n, 100 * top1 / n))


if __name__ == "__main__":
    if len(sys.argv) > 1 and sys.argv[1] == "--sum":
        main_sum(int(sys.argv[2]) if len(sys.argv) > 2 else 0)
    elif len(sys.argv) > 1 and sys.argv[1] == "--ilsvrc":
        main_ilsvrc(int(sys.argv[2]) if len(sys.argv) > 2 else 256)
    else:
        main_eval(int(sys.argv[1]) if len(sys.argv) > 1 else 200,
                  int(sys.argv[2]) if len(sys.argv) > 2 else 0)
