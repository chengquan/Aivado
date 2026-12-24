#!/usr/bin/env python3
# gen_dse_mobilenetv2.py -- emit the DSE layer table for MobileNetV2 from the quantised model, so
#   the architecture exploration sees exactly the network that was packed and run, not a hand copy.
#
#   Depthwise layers are marked so the DSE can price them honestly: on a Tin x Tout array a
#   depthwise convolution has no cross-channel reduction, so it occupies a full pass while using
#   only Tout of the Tin*Tout multipliers. Emitting them as plain convs would let the search
#   believe MobileNetV2 is 300M MAC of well-shaped work, which is exactly the wrong conclusion.
#
#   usage: python3 gen_dse_mobilenetv2.py [out.json]
import os, sys, json
import numpy as np

HERE = os.path.dirname(os.path.abspath(__file__))
# 默认写进 models/nets/ —— 那里是全部 10 个模型 spec 的规范位置(DSE/codegen 统一入口)。
#   曾默认写在 models/ 根,于是同一份内容在仓库里存了两处。
OUT = sys.argv[1] if len(sys.argv) > 1 else os.path.join(HERE, "nets", "mobilenetv2.json")

Z = np.load(os.path.join(HERE, "mobilenetv2_pc.npz"), allow_pickle=True)
meta = json.loads(str(Z["meta"]))

layers = []
h = 224                                   # meta carries no spatial dims; walk them like the packer
for m in meta:
    l = {"name": m["name"], "type": "conv",
         "cin": m["cin"], "cout": m["cout"],
         "h": h, "w": h,
         "ky": m["k"], "kx": m["k"]}
    h = (h + 2 * m["pad"] - m["k"]) // m["stride"] + 1
    if m["groups"] > 1:
        # depthwise: groups == channels. Kept as a conv with cin=1 per output channel so the cost
        # model sees the true reduction depth (1), which is what makes it array-inefficient.
        l["cin"] = 1
        l["groups"] = m["groups"]
        l["depthwise"] = True
    if m["stride"] != 1:
        l["stride"] = m["stride"]
    layers.append(l)

# head: global average pool then the classifier as a 1x1 convolution (that is how it runs)
layers.append({"name": "gap", "type": "pool", "cin": 1280, "cout": 1280, "h": 7, "w": 7,
               "ky": 7, "kx": 7})
layers.append({"name": "classifier", "type": "fc", "cin": 1280, "cout": 1000})

model = {"name": "MobileNetV2-ImageNet-INT8", "layers": layers}
json.dump(model, open(OUT, "w", encoding="utf-8"), ensure_ascii=False, indent=1)
dw = sum(1 for m in meta if m["groups"] > 1)
print(f"{OUT}: {len(layers)} layers ({dw} depthwise, {len(meta)-dw} normal, + pool + fc)")
