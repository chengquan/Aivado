#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""生成 tb_isa28 对拍向量:真实 ELF 干净对 + 单位/双位翻转 + 随机噪声。
期望值由 Python 侧独立复算(与 RTL 同一数据通路语义),RTL 必须逐位一致。"""
import os, sys, random
_HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(_HERE, "..", "..", "tools", "isa28"))
from isa28 import (encode28, decode28, secded_encode, text_words,
                   _PHYS, _DATA_SLOTS)

#   Windows 控制台默认代码页(cp1252/936)装不下中文 -> print 直接抛
#     UnicodeEncodeError。本脚本在文档里是**按命令敲**的,所以它自己负责。
for _s in (sys.stdout, sys.stderr):
    try:
        _s.reconfigure(encoding="utf-8", errors="replace")
    except (AttributeError, ValueError):
        pass

def rtl_model(phys):
    """精确复刻 isa28_fetch_dec.v 的组合语义 → (inst64, corrected, fatal)"""
    lg = [(phys >> _PHYS[j]) & 1 for j in range(64)]
    syn = 0
    for j in range(1, 64):
        if lg[j]:
            syn ^= j
    par = 0
    for j in range(64):
        par ^= lg[j]
    fx = lg[:]
    if par:
        fx[syn & 63] ^= 1
    dbl = (not par) and syn != 0
    d = 0
    for i, s in enumerate(_DATA_SLOTS):
        d |= fx[s] << i
    bad = False
    insts = []
    for half in (d & ((1 << 28) - 1), d >> 28):
        try:
            insts.append(decode28(half))
        except ValueError:
            insts.append(0)
            bad = True
    fatal = dbl or fx[63] == 1 or bad
    inst64 = 0 if fatal else (insts[0] | (insts[1] << 32))
    return inst64, (1 if par else 0), (1 if fatal else 0)

rng = random.Random(996)
vec = []                                   # (raw64, exp_inst64, corrected, fatal)

#   向量源 = 真实固件的 .text(SECDED 编解码对任何真实指令流都该成立)。
#   不能只认这三个 ELF:它们是构建产物、**按政策不入库** ——
#     只认它们的话,干净机器上直接 `TypeError: NoneType has no len()`(text_words 静默返回 None),
#     整个 ISA28 仿真台跑不起来,真因完全看不出。所以:首选这三个,缺了就回退到
#     `sdk/baremetal/build/` 里**现有**的 ELF(取字节数最大的几个,指令流更有代表性),
#     并把实际用了哪些打出来 —— 向量源不同结果仍应全对,因为判据是编解码自洽。
PREFERRED = ("sdk/baremetal/build/tinystories_chat.elf",
             "sdk/baremetal/build/mnist_aw.elf",
             "sdk/baremetal/build/kv_full.elf")
_ROOT = os.path.join(_HERE, "..", "..")
srcs = [os.path.join(_ROOT, e) for e in PREFERRED if os.path.exists(os.path.join(_ROOT, e))]
if not srcs:
    import glob as _g
    cand = _g.glob(os.path.join(_ROOT, "sdk", "baremetal", "build", "*.elf"))
    srcs = sorted(cand, key=os.path.getsize, reverse=True)[:3]
    if srcs:
        print("[gen_vectors] 首选的三个 ELF 不在(构建产物,不入库),回退到现有的:")
else:
    print("[gen_vectors] 向量源:")
for _s in srcs:
    print("    %s (%s 字节)" % (os.path.relpath(_s, _ROOT), format(os.path.getsize(_s), ",")))

#   兜底:**一个 ELF 都没有**时(干净的 clone),合成"干净字"。
#     本台的判据是「SECDED 编解码 RTL == Python 模型,逐位」,**不需要真固件** ——
#     真 .text 只是让干净字更有代表性。所以随机搜 encode28 接受、且 decode28 往返一致的
#     32 位字(实测接受率 5.4%,取 4000 个不到一秒;种子固定,可重现)。
#     这样 `tb/regress_more.sh` 在干净 clone 上 isa28 也能过,而不是报成 FAIL ——
#     「这里跑不了」和「判据不成立」是两件事,不该混成同一个 FAIL。
def _synth_words(n):
    out, tried = [], 0
    r = random.Random(20260925)
    while len(out) < n and tried < n * 80:
        w = r.getrandbits(32)
        tried += 1
        try:
            a, _ = encode28(w)
            if decode28(a) == w:
                out.append(w)
        except Exception:
            pass
    if len(out) < n:
        sys.stderr.write("合成干净字不足(%d/%d)—— isa28.py 的编码接受集变窄了?\n" % (len(out), n))
        sys.exit(1)
    return out


pairs = []
if srcs:
    for elf in srcs:
        ws = text_words(elf)
        pairs += [(ws[i], ws[i + 1]) for i in range(0, len(ws) - 1, 2)]
else:
    print("[gen_vectors] 一个 sdk/baremetal/build/*.elf 都没有(构建产物,不入库)——"
          "改用【合成干净字】(随机 32 位字里 encode28 接受且 decode28 往返一致的)。")
    print("    判据不变:RTL 与 Python 模型逐位一致;真固件 .text 只是更有代表性而已。")
    ws = _synth_words(4000)
    pairs = [(ws[i], ws[i + 1]) for i in range(0, len(ws) - 1, 2)]
clean = []
for w0, w1 in pairs[:2000]:
    a, _ = encode28(w0)
    b, _ = encode28(w1)
    p0, p1 = secded_encode(a, b)
    clean.append(p0 | (p1 << 32))

for phys in clean:                          # ① 干净字
    vec.append((phys,) + rtl_model(phys))
for phys in clean[:50]:                     # ② 单位翻转 64 位置全扫
    for bit in range(64):
        f = phys ^ (1 << bit)
        vec.append((f,) + rtl_model(f))
for _ in range(2000):                       # ③ 随机双位翻转
    phys = rng.choice(clean)
    i, j = rng.sample(range(64), 2)
    f = phys ^ (1 << i) ^ (1 << j)
    vec.append((f,) + rtl_model(f))
for _ in range(500):                        # ④ 随机噪声字
    f = rng.getrandbits(64)
    vec.append((f,) + rtl_model(f))

with open(os.path.join(_HERE, "raw.hex"), "w") as fr, \
     open(os.path.join(_HERE, "exp_inst.hex"), "w") as fi, \
     open(os.path.join(_HERE, "exp_flag.hex"), "w") as ff:
    for raw, inst, cor, fat in vec:
        fr.write("%016x\n" % raw)
        fi.write("%016x\n" % inst)
        ff.write("%x\n" % (fat << 1 | cor))
n = len(vec)
nf = sum(1 for v in vec if v[3])
nc = sum(1 for v in vec if v[2] and not v[3])
print("向量 %d 条(干净 %d / 可纠 %d / fatal %d) → raw.hex/exp_inst.hex/exp_flag.hex"
      % (n, n - nf - nc, nc, nf))

#   额外产出向量条数:tb 不能靠"预填 64'hx 再数到第一个 X"自动判条数 —— 那依赖 4-state,
#     **Verilator 是 2-state,这个哨兵失效**,n 会被当成整个数组(MAX=32768),尾巴全算成不一致
#     (7700 条真向量全对也报 25068/32768 FAIL)。显式把条数写成一个 `define,与仿真器的 X 语义无关。
with open(os.path.join(_HERE, "nvec.vh"), "w") as _f:
    _f.write("// 自动生成(tb/tb_isa28/gen_vectors.py)—— 向量条数。别手改。\n")
    _f.write("`define ISA28_NVEC %d\n" % n)
print("向量条数 -> nvec.vh (`define ISA28_NVEC %d)" % n)
