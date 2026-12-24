#!/usr/bin/env python3
"""pack_flash.py —— 组 flash 镜像:stub(8K 对齐) + 段表 'QFB1' + 段数据。
用法: pack_flash.py flashboot.bin out.bin seg1.bin@0xADDR [seg2.bin@0xADDR ...] --entry 0x80000000
输出 out.bin(裸 flash 内容)与 out.hdr.bin(前缀 'QFW1'+len,给 flash_writer 用)。"""
import struct, sys

args = sys.argv[1:]
entry = 0x80000000
if "--entry" in args:
    i = args.index("--entry"); entry = int(args[i + 1], 0); del args[i:i + 2]
stub_path, out_path, segs = args[0], args[1], args[2:]

stub = open(stub_path, "rb").read()
assert len(stub) <= 8192, "stub 超 8KB"
stub = stub.ljust(8192, b"\xff")

blobs = [(open(p.rsplit("@", 1)[0], "rb").read(), int(p.rsplit("@", 1)[1], 0)) for p in segs]
tab_len = 8 + 12 * len(blobs) + 4
data_off = 8192 + ((tab_len + 255) & ~255)     # 段数据 256 对齐,好看

table = struct.pack("<II", 0x31424651, len(blobs))
cur = data_off
for blob, dest in blobs:
    table += struct.pack("<III", cur, dest, len(blob))
    cur += (len(blob) + 255) & ~255
table += struct.pack("<I", entry)
table = table.ljust(data_off - 8192, b"\xff")

img = stub + table
for blob, _ in blobs:
    img += blob.ljust((len(blob) + 255) & ~255, b"\xff")

open(out_path, "wb").write(img)
open(out_path.replace(".bin", ".hdr.bin"), "wb").write(struct.pack("<II", 0x31574651, len(img)) + img)
print("flash 镜像 %s: %d 字节(%.1f MB);写入命令见 flash_writer.c 头注" % (out_path, len(img), len(img) / 1048576))
for i, (blob, dest) in enumerate(blobs):
    print("  seg%d: dest=0x%08X len=%d" % (i, dest, len(blob)))
print("  entry=0x%08X" % entry)
