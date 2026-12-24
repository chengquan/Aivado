#!/usr/bin/env python3
# blob_sum.py <blob> -- 32-bit additive checksum over every byte of a weight blob.
#
# Each SD copier (sd_copier_<model>.elf) computes the same sum over everything it writes and prints it
# as `sum32=`. Matching them covers 100% of the bytes, which is the point: the historical SD failure
# slipped past a check of three "signature words" that all happened to sit inside the copied prefix.
#
#   python fpga/zcu102_psddr/board/blob_sum.py models/qwen_hw.bin
import sys, os

if len(sys.argv) < 2:
    sys.exit("usage: blob_sum.py <blob> [more blobs...]")
for path in sys.argv[1:]:
    total = 0
    n = 0
    with open(path, "rb") as f:
        while True:
            b = f.read(1 << 20)
            if not b:
                break
            total = (total + sum(b)) & 0xFFFFFFFF
            n += len(b)
    with open(path, "rb") as f:
        w0 = int.from_bytes(f.read(4), "little")
        f.seek(n - 4)
        wend = int.from_bytes(f.read(4), "little")
    print(f"{os.path.basename(path):<24} bytes={n:<12,} sum32={total:08x}  w0={w0:08x} wEND={wend:08x}")
