#!/usr/bin/env python3
# pack_mobilenetv2_x0.py -- packed input image(s) + golden for the on-board MobileNetV2 run.
#   x0  : the quantised 224x224 input in the accelerator's channel-group-major feature layout
#         (3 real channels padded to TOUT=32), loaded at the spec's X0_BASE.
#   gold: per-image predicted class + the INT8 logits the integer reference produces, so the board
#         result can be compared to something that is byte-exact by construction rather than to a
#         float model.
#   usage: python3 pack_mobilenetv2_x0.py [n_images]
import os, sys, json
import numpy as np

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import mobilenetv2_ref as R

TOUT = 32
N = int(sys.argv[1]) if len(sys.argv) > 1 else 4
Z = np.load(os.path.join(HERE, "mobilenetv2_pc.npz"), allow_pickle=True)
meta = json.loads(str(Z["meta"]))

import torch, torchvision
from torchvision import transforms
tf = transforms.Compose([transforms.Resize(256), transforms.CenterCrop(224), transforms.ToTensor(),
                         transforms.Normalize([0.485, 0.456, 0.406], [0.229, 0.224, 0.225])])
ds = torchvision.datasets.ImageFolder(os.path.join(HERE, "imagenette2-320", "val"), tf)
g = torch.Generator().manual_seed(1)
idx = torch.randperm(len(ds), generator=g)[:N]

H = W = 224
H2 = 112                                      # im2col 后的空间尺寸(stem 输出尺寸)
STEM_IM2COL = ("--stem-im2col" in sys.argv)
CPAD = TOUT                                   # 3 channels padded up to one TOUT group
# One zero row above and below (H+2 rows per channel group, real data in rows 1..H). The firmware
# runs each layer in row strips because the 128KB activation buffer cannot hold a 224x224 plane,
# and the RTL only has symmetric Py -- it cannot pad an interior strip correctly. Making the
# vertical padding part of the data lets every strip run with Py=0 and be cut anywhere.
imgs, golds, logs = [], [], []
for k in idx:
    x = ds[int(k)][0].numpy()
    q = np.clip(np.round(x * float(Z["in_scale"])), -128, 127).astype(np.int8)
    if STEM_IM2COL:
        # stem 按 cin=27 的 1x1 算:这里先把 3x3 窗口摊平成 27 个通道(im2col)。
        #   顺序必须和 models/stem_im2col.py 的 im2col_weight 完全一致 —— 这是整个
        #   变换唯一的约定,写错就是静默算错。等价性已在那里逐位验过。
        #   板上收益:stem 134,504 拍 -> 约 15k;x0 也从 1.62MB/图 缩到 0.41MB/图。
        import stem_im2col as IM2COL
        xc = IM2COL.im2col_input(q, 3, 2, 1)                   # [27, 112, 112]
        C2, OH, OW = xc.shape
        plane = np.zeros((H2 + 2) * OW * TOUT, np.int8)     # 一个通道组,上下各一行零边界
        for c in range(C2):
            lane = plane[(c % TOUT)::TOUT]
            lane[OW:OW + OH * OW] = xc[c].reshape(-1)       # 跳过第 0 行,填 1..OH
        imgs.append(plane.tobytes())
    else:
        plane = np.zeros((CPAD // TOUT) * (H + 2) * W * TOUT, np.int8)
        for c in range(3):
            lane = plane[(c % TOUT)::TOUT]                  # this channel's pixels, row-major
            lane[W:W + H * W] = q[c].reshape(-1)            # skip row 0, fill rows 1..H
        imgs.append(plane.tobytes())
    lg = R.forward(x, Z, meta)
    logs.append(np.asarray(lg, np.int64).astype(np.int8).tobytes())
    golds.append(int(np.asarray(lg).argmax()))

open(os.path.join(HERE, "mobilenetv2_x0.bin"), "wb").write(b"".join(imgs))
open(os.path.join(HERE, "mobilenetv2_gold.bin"), "wb").write(b"".join(logs))
print(f"mobilenetv2_x0.bin   : {N} images x {len(imgs[0])} B = {N*len(imgs[0])/1e6:.2f} MB")
print(f"mobilenetv2_gold.bin : {N} x 1000 INT8 logits")
print(f"golden predictions   : {golds}")
