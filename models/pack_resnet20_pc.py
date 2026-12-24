#!/usr/bin/env python3
# ==============================================================================
# pack_resnet20_pc.py -- ResNet-20 (CIFAR-100) INT8 PER-CHANNEL on the ResNet firmware family
#   (family cnn_resnet, the generator / template ResNet-50 uses: every conv and residual add on the
#   convint8 per-channel path, the 8x8 global average pool on the pool engine, the FC as a 1x1 conv).
#   Consumes resnet20_pc.npz (resnet20_pc_ptq.py). Writes, into AIVADO_MODEL_DIR (default: this dir):
#     resnet20_pc.bin      weight blob: header (magic "R2PC", nseg, nlayer, pool_onediv, (off,len)*nseg),
#                          4 KB aligned segments, conv weights in pack_resnet50.pack_conv order,
#                          per-channel parameter rows of pack_pc_params
#     resnet20_pc_x0.bin   the first 20 CIFAR-100 test images (npz Xq), each in the accelerator's
#                          feature layout: channel groups of 32 (3 channels + zeros), 34 rows (one zero
#                          border row above and below), 32 columns x 32 lanes
#     models/fw_specs/resnet20_pc.json   the firmware spec (segment numbers come from this packing)
#   and prints the golden lines the firmware must print (integer reference resnet50_ref.forward).
#
#   usage: python3 pack_resnet20_pc.py [--tin 32|64] [--wt-cache BYTES]
#          python3 pack_resnet20_pc.py --sum <board log>   per-layer sum32 of all 20 images against
#              a -DTRACE_LAYER -DDUMP_SUM run (byte-exact criterion on every layer of every image)
#   The default tier is the 32x32 CNN bit with the per-channel fixes (zcu102_cnn_pso_p32.bit,
#   256 KB weight cache, 128 KB activation buffer).
# ==============================================================================
import argparse
import json
import os
import re
import struct
import sys

import numpy as np

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import pack_pc_params as P
import resnet50_ref as R
from pack_resnet50 import pack_conv, up

DATA = os.environ.get("AIVADO_MODEL_DIR", HERE)
NPZ = os.path.join(DATA, "resnet20_pc.npz")
NAME = "resnet20_pc"
ALIGN = 4096
TOUT = 32
MAGIC = "R2PC"
BUILD = "-DPROF -DCYC_PER_MS=100000 -DUART_BIT_DIV=99 -DNRUN=20"


def load():
    Z = np.load(NPZ, allow_pickle=True)
    return Z, json.loads(str(Z["meta"]))


def golden(Z, meta):
    """INT8 logits of every board image (integer reference), plus the per-layer dumps."""
    out = []
    for x in Z["Xq"]:
        dump = []
        lg = R.forward(None, Z, meta, dump=dump, h0=x.astype(np.int64))
        out.append((np.asarray(lg, np.int64), dump))
    return out


def logit_sum(lg):
    s = 0
    for v in lg.astype(np.uint8).tolist():
        s = (s * 31 + v) & 0xFFFFFFFF
    return s


def main_pack(a):
    Z, meta = load()
    segs, names, layers = [], [], []
    hw = {}
    for i, m in enumerate(meta):
        hin = 32 if m["src"] < 0 else hw[m["src"]]
        hout = (hin + 2 * m["pad"] - m["k"]) // m["stride"] + 1
        hw[i] = hout
        W = Z["W%d" % i].astype(np.int8)
        segs.append(pack_conv(W, a.tin).tobytes())
        names.append(m["name"] + ".w")
        segs.append(P.pack_group_rows(Z["M%d" % i], Z["S%d" % i], Z["B%d" % i], m["cout"], tout=TOUT))
        names.append(m["name"] + ".p")
        layers.append(dict(n=m["name"], type="conv", cin=m["cin"], cout=m["cout"], k=m["k"], s=m["stride"],
                           p=m["pad"], hin=hin, hout=hout, relu=int(m["relu"]), src=m["src"],
                           res=-1 if m["res_from"] is None else m["res_from"], res_relu=int(m["res_relu"]),
                           wseg=len(segs) - 2, pseg=len(segs) - 1))
    fc = Z["fc_q"].astype(np.int8)[:, :, None, None]           # [100, 64, 1, 1]
    segs.append(pack_conv(fc, a.tin).tobytes())
    names.append("fc.w")
    segs.append(P.pack_group_rows(Z["fc_mult"], Z["fc_shift"], Z["fc_bias"], fc.shape[0], tout=TOUT))
    names.append("fc.p")

    nseg = len(segs)
    off = up(4 * 4 + nseg * 8, ALIGN)
    table = []
    for sg in segs:
        table.append((off, len(sg)))
        off = up(off + len(sg), ALIGN)
    blob = bytearray(struct.pack("<4I", int.from_bytes(MAGIC.encode("ascii"), "little"), nseg, len(meta),
                                 int(Z["pool_onediv"])))
    for o, l in table:
        blob += struct.pack("<II", o, l)
    for sg, (o, l) in zip(segs, table):
        blob += b"\x00" * (o - len(blob))
        blob += sg
    blob += b"\x00" * (up(len(blob), ALIGN) - len(blob))
    out = os.path.join(DATA, NAME + ".bin")
    open(out, "wb").write(blob)
    print("%s: %d B, %d segments (%d convs x2 + fc x2)" % (out, len(blob), nseg, len(meta)))

    # input images: [group][row 0..33][col][lane], real rows 1..32
    Xq = Z["Xq"]
    C, H, W = Xq.shape[1:]
    ng = up(C, a.tin) // TOUT
    gs = (H + 2) * W * TOUT
    imgs = []
    for x in Xq:
        plane = np.zeros(ng * gs, np.int8)
        for c in range(C):
            lane = plane[(c // TOUT) * gs + (c % TOUT)::TOUT]
            lane[W:W + H * W] = x[c].reshape(-1)
        imgs.append(plane.tobytes())
    out = os.path.join(DATA, NAME + "_x0.bin")
    open(out, "wb").write(b"".join(imgs))
    print("%s: %d images x %d B" % (out, len(imgs), len(imgs[0])))

    spec = {
        "name": "ResNet-20 (CIFAR-100, INT8 per-channel PTQ, convint8 %dx%d + pool)" % (a.tin, TOUT),
        "family": "cnn_resnet",
        "blob_magic": MAGIC,
        "banner": "ResNet-20 INT8 per-channel all-accelerator",
        "hw": {"tin": a.tin, "tout": TOUT, "wt_dw": 8, "wt_cache_bytes": a.wt_cache, "dat_buf_bytes": a.dat_buf,
               "blob_base": "0x84100000",
               "buffers": {"H0": "0x82000000", "H1": "0x82400000", "R": "0x82800000",
                           "POOL": "0x82C00000", "LOGIT": "0x82C10000"}},
        "input": {"h": H, "w": W, "x0": "0x83000000", "n_images": len(imgs)},
        "layers": layers,
        "head": {"gap": {"k": int(Z["pool_k"]), "ch": int(fc.shape[1]), "onediv": int(Z["pool_onediv"])},
                 "fc": {"cin": int(fc.shape[1]), "cout": int(fc.shape[0]), "wseg": nseg - 2, "pseg": nseg - 1},
                 "ncls": int(fc.shape[0])},
        "op_specs": ["ops/resnet50.json"],
        "build": BUILD,
    }
    sp = os.path.join(HERE, "fw_specs", NAME + ".json")
    with open(sp, "w", encoding="utf-8", newline="\n") as f:
        json.dump(spec, f, indent=1, ensure_ascii=False)
        f.write("\n")
    print("%s: %d layers" % (sp, len(layers)))

    g = golden(Z, meta)
    Y = Z["Y"]
    print("golden (integer reference), labels %s:" % Y.tolist())
    for n, (lg, _) in enumerate(g):
        print("img %d: pred=%d logit=%d" % (n, int(lg.argmax()), int(lg.max())))
    print("logits sum=0x%08x (image %d)" % (logit_sum(g[-1][0]), len(g) - 1))
    print("correct: %d/%d" % (sum(int(lg.argmax()) == int(y) for (lg, _), y in zip(g, Y)), len(g)))


def main_sum(path):
    """Board log of a -DTRACE_LAYER -DDUMP_SUM -DNRUN=20 build vs the reference, every layer of every image."""
    Z, meta = load()
    g = golden(Z, meta)
    want = []
    for lg, dump in g:
        w = [R.sum32(o) for _, o in dump[:-2]]              # conv layers
        gap = dump[-2][1][:, 0, 0]
        s = 0
        for v in gap.astype(np.uint8).tolist():            # firmware: sum_bytes(POOL_BASE, GAP_CH)
            s = (s * 31 + v) & 0xFFFFFFFF
        w.append(s)
        fcp = np.zeros(up(len(lg), TOUT), np.int64)        # firmware: padded to whole channel groups
        fcp[:len(lg)] = lg
        s = 0
        for v in fcp.astype(np.uint8).tolist():
            s = (s * 31 + v) & 0xFFFFFFFF
        w.append(s)
        want.append(w)
    got = [int(h, 16) for h in re.findall(r"sum=0x([0-9a-f]{8})", open(path, encoding="utf-8", errors="replace").read())]
    per = len(want[0])
    if len(got) < per * len(want):
        sys.exit("log has %d sums, expected %d (%d images x %d)" % (len(got), per * len(want), len(want), per))
    bad = 0
    for n, w in enumerate(want):
        b = got[n * per:(n + 1) * per]
        mism = [i for i in range(per) if b[i] != w[i]]
        bad += len(mism)
        print("img %2d: %d/%d layer sums equal%s" % (n, per - len(mism), per, (" (first diff L%d)" % mism[0]) if mism else ""))
    print("TOTAL: %d/%d sums equal -> %s" % (per * len(want) - bad, per * len(want), "PASS" if bad == 0 else "FAIL"))
    return 0 if bad == 0 else 1


if __name__ == "__main__":
    ap = argparse.ArgumentParser()
    ap.add_argument("--tin", type=int, default=32, choices=(32, 64))
    ap.add_argument("--wt-cache", type=int, default=262144)
    ap.add_argument("--dat-buf", type=int, default=131072)
    ap.add_argument("--sum", default=None, help="board log of the per-layer sum build")
    a = ap.parse_args()
    if a.sum:
        sys.exit(main_sum(a.sum))
    main_pack(a)
