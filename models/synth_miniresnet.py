#!/usr/bin/env python3
# synth_miniresnet.py -- write a SYNTHETIC miniresnet_int8.npz (numpy only, no torch/dataset)
#   with realistic INT8 magnitudes, so pack_miniresnet.py can build a blob + golden and we can
#   validate the whole mini-resnet HARDWARE pipeline (stem->conv1->conv2+res_add->GAP->FC)
#   bit-exact on silicon NOW, while CIFAR-100 downloads. Real weights just swap in later.
import sys, os
import numpy as np
out = sys.argv[1] if len(sys.argv) > 1 else os.path.join(os.path.dirname(os.path.abspath(__file__)), "miniresnet_synth.npz")
C, N = 16, 8
rng = np.random.default_rng(7)
Ws  = rng.integers(-8, 9, size=(C, 3, 3, 3)).astype(np.int8)
W1  = rng.integers(-8, 9, size=(C, C, 3, 3)).astype(np.int8)
W2  = rng.integers(-8, 9, size=(C, C, 3, 3)).astype(np.int8)
Wfc = rng.integers(-127, 128, size=(100, C)).astype(np.int8)
Xq  = rng.integers(0, 65, size=(N, 3, 32, 32)).astype(np.int8)   # like x*64 quantized inputs
Y   = rng.integers(0, 100, size=(N,)).astype(np.int32)
np.savez(out, Ws=Ws, W1=W1, W2=W2, Wfc=Wfc, Xq=Xq, Y=Y, acc=0.0, C=C, s_stem=8, s1=8, s2=8)
print(f"wrote {out} (synthetic, C={C}, N={N}, shifts=8,8,8)")
