#!/usr/bin/env python3
"""torch2net_cmp.py <导入器出的层表.json> <仓库里手写的层表.json>
核对 models/torch2net.py(aivado import-torch)用的:
去掉名字,逐层比 (type, cin, cout, h, w, ky, kx, stride, depthwise/groups)。先按次序比,次序不同再按多重集比。"""
import collections
import json
import sys

sys.stdout.reconfigure(encoding="utf-8")


def key(l):
    t = l["type"]
    if t == "fc":
        return (t, l.get("cin"), l.get("cout"))
    return (t, l.get("cin"), l.get("cout"), l.get("h"), l.get("w"), l.get("ky"), l.get("kx"), l.get("stride", 1),
            bool(l.get("depthwise")), l.get("groups", 1))


a = [key(l) for l in json.load(open(sys.argv[1], encoding="utf-8"))["layers"]]
b = [key(l) for l in json.load(open(sys.argv[2], encoding="utf-8"))["layers"]]
print("generated %d layers, hand-written %d layers" % (len(a), len(b)))
if a == b:
    print("IDENTICAL layer by layer (order included)")
    sys.exit(0)
ca, cb = collections.Counter(a), collections.Counter(b)
if ca == cb:
    first = next(i for i, (x, y) in enumerate(zip(a, b)) if x != y)
    print("SAME layers, different order; first difference at index %d: generated %s / hand-written %s" % (first, a[first], b[first]))
    sys.exit(0)
print("DIFFERENT")
for k, v in (ca - cb).items():
    print("  only in generated  x%d %s" % (v, k))
for k, v in (cb - ca).items():
    print("  only in hand-written x%d %s" % (v, k))
sys.exit(1)
