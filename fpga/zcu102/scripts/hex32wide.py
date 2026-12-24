#!/usr/bin/env python3
"""hex32wide.py —— 把 make_hex.py 的 32 位字 @格式 hex 转成 N 位宽 BRAM 的初始化格式。

用法: hex32wide.py in32.hex out.hex [宽度bit,默认128]
  (N 位条目 = N/32 个 32 位字小端拼接:word0 在最低 32 位;@ 下标 = 32 位字下标 // (N/32))

为什么不用 genesys2/scripts/hex32to256.py:那个把宽度写死成 256(Genesys2 的 DDR3
  MIG 是 256bit AXI)。ZCU102 的 PL DDR4 是 x16 颗粒 → 原生 AXI 128bit,boot ROM
  也就跟着做 128bit,故这里做成宽度可配的通用版。
"""
import sys

#   Windows 控制台默认代码页(cp1252/936)装不下中文 -> print 直接抛
#     UnicodeEncodeError,而这是上板路径上的工具,会崩在「还没碰到板子」的位置
#     (send_image.py 第一行 print 就会崩)。
for _s in (sys.stdout, sys.stderr):
    try:
        _s.reconfigure(encoding="utf-8", errors="replace")
    except (AttributeError, ValueError):
        pass

if len(sys.argv) < 3:
    sys.exit(__doc__)
inp, outp = sys.argv[1], sys.argv[2]
bits = int(sys.argv[3]) if len(sys.argv) > 3 else 128
if bits % 32 or bits < 32:
    sys.exit("宽度必须是 32 的整数倍且 >=32")
lanes = bits // 32
nibbles = bits // 4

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
    g, lane = divmod(w_idx, lanes)
    groups.setdefault(g, 0)
    groups[g] |= val << (lane * 32)

with open(outp, "w") as f:
    f.write("// %d-bit packed from %s\n" % (bits, inp))
    prev = None
    for g in sorted(groups):
        if g != prev:
            f.write("@%x\n" % g)
        f.write("%0*x\n" % (nibbles, groups[g]))
        prev = g + 1
print("OK: %d 个 32b 字 → %d 个 %db 条目" % (len(words), len(groups), bits))
