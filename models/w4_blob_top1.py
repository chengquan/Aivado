#!/usr/bin/env python3
"""w4_blob_top1.py -- top-1 of the INT4-weight (W4A8) CNNs computed from the PACKED blobs, not from the npz.

The board runs whatever bytes the blob holds. This script decodes the blob back (nibble weights in the convint8 DMA order,
per-channel mult / shift / bias rows of pack_pc_params), checks the decoded numbers equal the npz the packer read, and runs
the bit-exact integer forward (the same requant as convi8pc_requantize) on the full test set with the decoded numbers.

    python3 w4_blob_top1.py vgg  --npz vgg16_pc_w4.npz --tin 64 <vgg16_pc_t64_w4.bin> [--tin 32 <blob>] [--n 10000]
    python3 w4_blob_top1.py r50  --npz resnet50_pc_w4.npz --spec fw_specs/resnet50_w4.json <resnet50_w4.bin>
                                 [--start 0 --count 0]     (count 0 = all 3925 Imagenette val images, order of resnet50_ref)
    python3 w4_blob_top1.py r50  ... --decode-only         (only the blob == npz check)

VGG-16: CIFAR-100 test set (~/cifar_data), conv stack on the hardware path, float 3-layer head on the host (as deployed,
vgg16_pc_ptq.py). ResNet-50: Imagenette val through resnet50_ref.forward (AIVADO_MODEL_DIR holds imagenette2-320/), all 54
convs + global pool + FC on the hardware path. Both blobs carry INT8 activations; only the weights are 4-bit.
"""
import argparse
import json
import os
import struct
import sys

import numpy as np

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
TOUT = 32
MULT_DW, BIAS_DW, SHFT_DW = 18, 16, 5


def unpack_nibbles(b):
    """INT4 bytes (weight 2k in the low nibble) -> signed weights in [-8, 7]."""
    a = np.frombuffer(b, np.uint8).astype(np.int64)
    out = np.empty(a.size * 2, np.int64)
    out[0::2] = a & 0xF
    out[1::2] = a >> 4
    return np.where(out >= 8, out - 16, out)


def sext(v, w):
    return v - (1 << w) if v >= (1 << (w - 1)) else v


def unpack_params(b, chout, tout=TOUT):
    """pack_pc_params.pack_group_rows inverse -> (mult, shift, bias) int64 [chout]."""
    row_b = 5 * tout
    m, s, bi = np.zeros(chout, np.int64), np.zeros(chout, np.int64), np.zeros(chout, np.int64)
    for g in range((chout + tout - 1) // tout):
        r = int.from_bytes(b[g * row_b:(g + 1) * row_b], "little")
        for l in range(tout):
            co = g * tout + l
            if co >= chout:
                break
            s[co] = (r >> (SHFT_DW * l)) & ((1 << SHFT_DW) - 1)
            bi[co] = sext((r >> (tout * SHFT_DW + BIAS_DW * l)) & ((1 << BIAS_DW) - 1), BIAS_DW)
            m[co] = sext((r >> (tout * (SHFT_DW + BIAS_DW) + MULT_DW * l)) & ((1 << MULT_DW) - 1), MULT_DW)
    return m, s, bi


def requant(acc, m, s, b, relu):
    rnd = np.where(s == 0, 0, np.left_shift(1, np.maximum(s - 1, 0)))
    v = ((acc * m[:, None, None] + rnd[:, None, None]) >> s[:, None, None]) + b[:, None, None]
    if relu:
        v = np.maximum(v, 0)
    return np.clip(v, -128, 127)


# ------------------------------------------------------------------ VGG-16
VGG_WIDTHS = [64, 64, 128, 128, 256, 256, 256, 512, 512, 512, 512, 512, 512]
VGG_POOL = {1, 3, 6, 9, 12}


def vgg_decode(path, tin):
    raw = open(path, "rb").read()
    magic, N, NCLS, pad = struct.unpack_from("<4I", raw, 0)
    assert magic == 0x56475031, "not a VGP1 blob"
    assert pad == 4, "header pad word %d: not an INT4-weight blob" % pad
    seg = [struct.unpack_from("<II", raw, 16 + 8 * i) for i in range(43)]
    W, M, S, B = [], [], [], []
    cin = 3
    for i in range(13):
        o, l = seg[i]
        st = unpack_nibbles(raw[o:o + l])
        ci = tin if i == 0 else cin                     # layer 0 was packed from W padded to TIN input channels
        co = VGG_WIDTHS[i]
        ci_pad = ((ci + tin - 1) // tin) * tin
        a = st.reshape(co // TOUT, ci_pad // tin, 3, 3, TOUT, tin // TOUT, TOUT)
        w = a.transpose(0, 4, 1, 5, 6, 2, 3).reshape(co, ci_pad, 3, 3)
        W.append(w[:, :3] if i == 0 else w[:, :cin])
        o, l = seg[13 + i]
        m, s, b = unpack_params(raw[o:o + l], co)
        M.append(m); S.append(s); B.append(b)
        cin = co
    return dict(W=W, M=M, S=S, B=B, N=N)


def vgg_main(a):
    d = np.load(a.npz)
    ref = dict(W=[d["W_%d" % i].astype(np.int64) for i in range(13)], M=[d["M_%d" % i].astype(np.int64) for i in range(13)],
               S=[d["S_%d" % i].astype(np.int64) for i in range(13)], B=[d["B_%d" % i].astype(np.int64) for i in range(13)])
    dec = None
    for tin, path in a.blob:
        z = vgg_decode(path, int(tin))
        same = all((np.array_equal(z[k][i], ref[k][i]) for k in "WMSB" for i in range(13)))
        print("%s (Tin %s): decoded weights / mult / shift / bias == npz: %s; INT4 range [%d, %d]"
              % (os.path.basename(path), tin, same, min(w.min() for w in z["W"]), max(w.max() for w in z["W"])))
        assert same, "blob does not hold the npz numbers"
        dec = dec or z
    if a.decode_only:
        return
    import torch
    import torch.nn.functional as F
    from torchvision import datasets, transforms
    torch.set_num_threads(int(os.environ.get("OMP_NUM_THREADS", "4")))
    MEAN = (0.5071, 0.4865, 0.4409); STD = (0.2673, 0.2564, 0.2762)
    te = transforms.Compose([transforms.ToTensor(), transforms.Normalize(MEAN, STD)])
    ds = datasets.CIFAR100(os.path.expanduser("~/cifar_data"), False, download=False, transform=te)
    dl = torch.utils.data.DataLoader(ds, batch_size=250, num_workers=2)
    Wt = [torch.from_numpy(w.astype(np.float64)) for w in dec["W"]]
    cw = [d["cls_w%d" % j].astype(np.float64) for j in range(3)]
    cb = [d["cls_b%d" % j].astype(np.float64) for j in range(3)]
    a13 = float(d["a_in13"])
    correct = t = 0
    with torch.no_grad():
        for xb, yb in dl:
            h = torch.clamp(torch.round(xb * 32.0), -128, 127).double()       # IN_SCALE 32, as vgg16_pc_ptq.py
            for i in range(13):
                acc = F.conv2d(h, Wt[i], padding=1).round().long().numpy()    # float64: exact for these sums
                o = np.stack([requant(acc[n], dec["M"][i], dec["S"][i], dec["B"][i], True) for n in range(acc.shape[0])])
                h = torch.from_numpy(o).double()
                if i in VGG_POOL:
                    h = F.max_pool2d(h, 2)
            feat = h.flatten(1).numpy() * a13
            x = np.maximum(feat @ cw[0].T + cb[0], 0); x = np.maximum(x @ cw[1].T + cb[1], 0); lg = x @ cw[2].T + cb[2]
            correct += int((lg.argmax(1) == yb.numpy()).sum()); t += yb.size(0)
            if t >= a.n:
                break
    print("VGG-16 W4A8 from the packed blob: top-1 %.2f%% (%d/%d) on the CIFAR-100 test set" % (100.0 * correct / t, correct, t))


# ------------------------------------------------------------------ ResNet-50
def r50_unpack_conv(st, co, ci, k, tin):
    co_pad, ci_pad = ((co + TOUT - 1) // TOUT) * TOUT, ((ci + tin - 1) // tin) * tin
    a = st[:co_pad * ci_pad * k * k].reshape(co_pad // TOUT, ci_pad // tin, k, k, TOUT, tin // TOUT, TOUT)
    #   pack order (0,2,5,6,1,3,4) of [co/T][T][ci/tin][tin/T][T][ky][kx]; invert it
    w = a.transpose(0, 4, 1, 5, 6, 2, 3).reshape(co_pad, ci_pad, k, k)
    return w[:co, :ci]


def r50_decode(path, spec, w4=True):
    raw = open(path, "rb").read()
    magic, nseg, nlay, onediv = struct.unpack_from("<4I", raw, 0)
    assert magic == (0x42343552 if w4 else 0x42303552), "blob magic 0x%08x" % magic
    seg = [struct.unpack_from("<II", raw, 16 + 8 * i) for i in range(nseg)]
    tin = int(spec["hw"]["tin"])
    get = (lambda i: unpack_nibbles(raw[seg[i][0]:seg[i][0] + seg[i][1]])) if w4 else \
          (lambda i: np.frombuffer(raw[seg[i][0]:seg[i][0] + seg[i][1]], np.int8).astype(np.int64))
    out = {}
    import stem_im2col as IM2COL
    for i, L in enumerate(spec["layers"]):
        if L["type"] != "conv":
            continue
        w = r50_unpack_conv(get(L["wseg"]), L["cout"], L["cin"], L["k"], tin)
        if L["src"] < 0:                       # stem: packed as the im2col'd 1x1; back to [64, 3, 7, 7]
            k = int(spec["input"]["stem_im2col"]["k"])
            C = L["cin"] // (k * k)
            w7 = np.zeros((L["cout"], C, k, k), np.int64)
            for ky in range(k):
                for kx in range(k):
                    for c in range(C):
                        w7[:, c, ky, kx] = w[:, (ky * k + kx) * C + c, 0, 0]
            assert np.array_equal(IM2COL.im2col_weight(w7, k), w)
            w = w7
        out["W%d" % i] = w
        p = raw[seg[L["pseg"]][0]:seg[L["pseg"]][0] + seg[L["pseg"]][1]]
        out["M%d" % i], out["S%d" % i], out["B%d" % i] = unpack_params(p, L["cout"])
    fc = spec["head"]["fc"]
    out["fc_q"] = r50_unpack_conv(get(fc["wseg"]), fc["cout"], fc["cin"], 1, tin)[:, :, 0, 0]
    p = raw[seg[fc["pseg"]][0]:seg[fc["pseg"]][0] + seg[fc["pseg"]][1]]
    out["fc_mult"], out["fc_shift"], out["fc_bias"] = unpack_params(p, fc["cout"])
    out["pool_onediv"] = np.int64(onediv)
    return out


def r50_main(a):
    os.environ["R50_NPZ"] = a.npz
    import resnet50_ref as R
    Z, meta = R.load()
    spec = json.load(open(a.spec, encoding="utf-8"))
    dec = r50_decode(a.blob[0][1], spec, w4=int(spec["hw"]["wt_dw"]) == 4)
    bad = [k for k, v in dec.items() if not np.array_equal(np.asarray(v, np.int64), np.asarray(Z[k], np.int64))]
    print("%s: %d decoded arrays (53 convs x W/M/S/B, FC x 4, pool) == npz: %s%s"
          % (os.path.basename(a.blob[0][1]), len(dec), not bad, "" if not bad else " (differ: %s)" % bad[:8]))
    assert not bad
    if a.decode_only:
        return
    import torch
    torch.set_num_threads(int(os.environ.get("OMP_NUM_THREADS", "4")))
    Zd = {k: Z[k] for k in Z.files}
    Zd.update(dec)                           # every number the forward reads now comes from the blob (in_scale: the x0 blob)
    ds = R.dataset("val")
    g = torch.Generator().manual_seed(7)
    order = torch.randperm(len(ds), generator=g)
    idx = order[a.start:a.start + a.count] if a.count > 0 else order[a.start:]
    top1 = 0
    for k, i in enumerate(idx):
        x, lbl = ds[int(i)]
        q = R.forward(x.numpy(), Zd, meta)
        top1 += int(int(q.argmax()) == R.IMAGENETTE[lbl])
        if (k + 1) % 100 == 0:
            print("  [%d] %d" % (k + 1, top1), flush=True)
    print("R50 W4A8 from the packed blob: images %d..%d: top-1 %d/%d = %.2f%%"
          % (a.start, a.start + len(idx) - 1, top1, len(idx), 100.0 * top1 / max(1, len(idx))))


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("kind", choices=("vgg", "r50"))
    ap.add_argument("--npz", required=True)
    ap.add_argument("--spec", default=None)
    ap.add_argument("--tin", action="append", default=[])
    ap.add_argument("blobs", nargs="+")
    ap.add_argument("--n", type=int, default=10000)
    ap.add_argument("--start", type=int, default=0)
    ap.add_argument("--count", type=int, default=0)
    ap.add_argument("--decode-only", action="store_true")
    a = ap.parse_intermixed_args()
    tins = a.tin or ["64"] * len(a.blobs)
    a.blob = list(zip(tins, a.blobs))
    (vgg_main if a.kind == "vgg" else r50_main)(a)


if __name__ == "__main__":
    main()
