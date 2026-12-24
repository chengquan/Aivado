#!/usr/bin/env python3
# pack_resnet50_x0.py -- packed input image(s) + golden for the on-board ResNet-50 run.
#   x0  : the quantised 224x224 input, already im2col'd for the stem (7x7 stride 2 pad 3 ->
#         147 channels at 112x112, same (ky,kx,c) order as the weights in pack_resnet50.py), in
#         the accelerator's feature layout: channel groups of 32, one zero row above and below
#         each group (114 rows, real data in rows 1..112). Loaded at the spec's input.x0.
#   gold: per image the INT8 logits of the integer reference (resnet50_ref.py), so the board is
#         compared with something byte-exact by construction, not with a float model.
#   usage: python3 pack_resnet50_x0.py [n_images=2] [--tin 64|32] [--name N]
#          (--tin 64, the default, writes resnet50_x0.bin; --tin 32 writes resnet50_t32_x0.bin --
#           the two differ only in how many zero channel groups pad the 147 channels up to Tin)
#   data : AIVADO_MODEL_DIR (default: this directory).
import argparse
import json
import os
import sys

import numpy as np

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import resnet50_ref as R
import stem_im2col as IM2COL

TOUT = 32
ap = argparse.ArgumentParser()
ap.add_argument("n", nargs="?", type=int, default=2)
ap.add_argument("--tin", type=int, default=64, choices=(64, 32))
ap.add_argument("--name", default=None)
a = ap.parse_args()
name = a.name or ("resnet50" if a.tin == 64 else "resnet50_t32")

Z, meta = R.load()
ds, idx = R.x0_indices(max(a.n, 4))
idx = idx[:a.n]
imgs, logs, golds, labels = [], [], [], []
for k in idx:
    x, lbl = ds[int(k)]
    x = x.numpy()
    q = R.quantize_input(x, float(Z["in_scale"])).astype(np.int8)
    xc = IM2COL.im2col_input(q, 7, 2, 3)                       # [147, 112, 112]
    C2, OH, OW = xc.shape
    ng = ((C2 + a.tin - 1) // a.tin * a.tin) // TOUT        # groups the conv reads (CHIN padded to Tin)
    gs = (OH + 2) * OW * TOUT
    plane = np.zeros(ng * gs, np.int8)
    for c in range(C2):
        lane = plane[(c // TOUT) * gs + (c % TOUT)::TOUT]
        lane[OW:OW + OH * OW] = xc[c].reshape(-1)           # skip the border row, fill rows 1..OH
    imgs.append(plane.tobytes())
    lg = R.forward(x, Z, meta)
    logs.append(np.asarray(lg, np.int64).astype(np.int8).tobytes())
    golds.append(int(np.asarray(lg).argmax()))
    labels.append(R.IMAGENETTE[lbl])

open(os.path.join(R.DATA, name + "_x0.bin"), "wb").write(b"".join(imgs))
open(os.path.join(R.DATA, name + "_gold.bin"), "wb").write(b"".join(logs))
json.dump({"pred": golds, "label": labels, "bytes_per_image": len(imgs[0])},
          open(os.path.join(R.DATA, name + "_gold.json"), "w"))
print("%s_x0.bin   : %d images x %d B = %.2f MB" % (name, a.n, len(imgs[0]), a.n * len(imgs[0]) / 1e6))
print("%s_gold.bin : %d x 1000 INT8 logits" % (name, a.n))
print("golden predictions : %s   (labels %s)" % (golds, labels))
