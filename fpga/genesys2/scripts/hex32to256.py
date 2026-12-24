#!/usr/bin/env python3
"""hex32to256.py —— 把 make_hex.py 的 32 位字 @格式 hex 转成 256 位宽 BRAM 的初始化格式。
用法: hex32to256.py in32.hex out256.hex
(256 位条目 = 8 个 32 位字小端拼接:word0 在最低 32 位;@ 下标 = 32 位字下标 // 8)"""
import sys

inp, outp = sys.argv[1], sys.argv[2]
words = {}
idx = 0
for line in open(inp):
    line = line.strip()
    if not line or line.startswith("//"):
        continue
    if line.startswith("@"):
        idx = int(line[1:], 16)
    else:
        words[idx] = int(line, 16)
        idx += 1

groups = {}
for w_idx, val in words.items():
    g, lane = divmod(w_idx, 8)
    groups.setdefault(g, 0)
    groups[g] |= val << (lane * 32)

with open(outp, "w") as f:
    f.write("// 256-bit packed from %s\n" % inp)
    prev = None
    for g in sorted(groups):
        if g != prev:
            f.write("@%x\n" % g)
        f.write("%064x\n" % groups[g])
        prev = g + 1
print("OK: %d 个 32b 字 → %d 个 256b 条目" % (len(words), len(groups)))
