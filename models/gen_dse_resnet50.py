#!/usr/bin/env python3
# gen_dse_resnet50.py -- emit the DSE layer table for ResNet-50 AS IT RUNS ON THE BOARD, from the
#   firmware spec that pack_resnet50.py wrote (models/fw_specs/resnet50.json), so the latency
#   estimate that is compared with the board measurement prices the network that was packed.
#
#   The one difference from the hand-written table models/nets/resnet50.json: the stem. There it
#   is the textbook 7x7 stride-2 convolution with 3 input channels (3/Tin of the array used, 49
#   reduction steps); on the board it is a 1x1 convolution over the im2col'd image (147 input
#   channels at 112x112), see pack_resnet50.py. Every other layer is identical.
#
#   usage: python3 gen_dse_resnet50.py [spec.json] [out.json]
#          default: models/fw_specs/resnet50.json -> models/nets/resnet50_im2col.json
import json
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
SPEC = sys.argv[1] if len(sys.argv) > 1 else os.path.join(HERE, "fw_specs", "resnet50.json")
OUT = sys.argv[2] if len(sys.argv) > 2 else os.path.join(HERE, "nets", "resnet50_im2col.json")

m = json.load(open(SPEC, encoding="utf-8"))
layers = []
for l in m["layers"]:
    d = {"name": l["n"], "type": "pool" if l["type"] == "pool" else ("convres" if l["res"] >= 0 else "conv"),
         "cin": l["cin"], "cout": l["cout"], "h": l["hin"], "w": l["hin"], "ky": l["k"], "kx": l["k"]}
    if l["s"] != 1:
        d["stride"] = l["s"]
    layers.append(d)
g, fc = m["head"]["gap"], m["head"]["fc"]
layers.append({"name": "gap", "type": "pool", "cin": g["ch"], "cout": g["ch"], "h": g["k"], "w": g["k"],
               "ky": g["k"], "kx": g["k"]})
layers.append({"name": "fc", "type": "fc", "cin": fc["cin"], "cout": fc["cout"]})
json.dump({"name": "ResNet-50-ImageNet-INT8 (as packed: stem = 1x1 over the im2col'd image)", "layers": layers},
          open(OUT, "w", encoding="utf-8", newline="\n"), ensure_ascii=False, indent=1)
print("%s: %d layers" % (OUT, len(layers)))
