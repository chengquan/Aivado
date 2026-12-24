#!/usr/bin/env python3
# realign_blob_4k.py -- 把已打好的 VGP1 blob 里【13 个 conv 权重段】重新对齐到 4KB(4096),
#   其余段仍 64B 对齐。目的:权重 DMA 每笔 128 拍×32B=4096B=正好一页;段起始 4KB 对齐 → 每笔
#   burst 落在单页内、不跨 4KB 边界 → axi_rd_4kb_split 不用把它劈成两半 → 拿满 128 拍摊销。
#   仅搬动段位置+改写 header 偏移表,段【数据逐字节不变】→ 固件按 header 偏移读 → byte-exact 保持。
#   纯 stdlib,原生 Windows 可跑。用法: python realign_blob_4k.py in.bin out.bin
import sys, struct
IN  = sys.argv[1] if len(sys.argv) > 1 else "vgg16_pc_t32.bin"
OUT = sys.argv[2] if len(sys.argv) > 2 else "vgg16_pc_t32_4k.bin"
NSEG = 43            # 13 conv + 13 param + 4 tail + 13 ckpt
NCONV = 13           # 前 13 段 = conv 权重,需 4KB 对齐
def a64(n):  return (n + 63)   & ~63
def a4k(n):  return (n + 4095) & ~4095

raw = open(IN, "rb").read()
magic, N, NCLS, pad = struct.unpack_from("<4I", raw, 0)
assert magic == 0x56475031, f"not VGP1: {magic:#x}"
# 读旧偏移表,抽出每段【数据】(逐字节保留)
old = []
for i in range(NSEG):
    off, ln = struct.unpack_from("<2I", raw, 16 + i*8)
    old.append((off, ln, raw[off:off+ln]))
# 重算偏移:conv 权重 4KB 对齐,其余 64B 对齐(与原 pack 一致)
hdr_len = 16 + NSEG*8
off = a64(hdr_len); newoff = []
for i,(o,ln,data) in enumerate(old):
    off = a4k(off) if i < NCONV else a64(off)
    newoff.append(off); off = off + ln
total = a64(off)
buf = bytearray(total)
struct.pack_into("<4I", buf, 0, magic, N, NCLS, pad)
for i,(o,ln,data) in enumerate(old):
    struct.pack_into("<2I", buf, 16 + i*8, newoff[i], ln)
    buf[newoff[i]:newoff[i]+ln] = data
open(OUT, "wb").write(buf)
# 校验:conv 段全部 4KB 对齐?数据是否逐字节等于源?
bad = [i for i in range(NCONV) if newoff[i] % 4096 != 0]
same = all(buf[newoff[i]:newoff[i]+old[i][1]] == old[i][2] for i in range(NSEG))
print(f"{OUT}: {len(buf)/1e6:.2f} MB  (was {len(raw)/1e6:.2f} MB)")
print(f"  conv-seg 4KB-aligned: {'ALL OK' if not bad else f'BAD {bad}'}   data byte-identical: {same}")
print(f"  conv[0..12] new offsets: {[hex(newoff[i]) for i in range(NCONV)]}")
