#!/usr/bin/env python3
"""elf2regions.py —— 把 ELF 按 PT_LOAD 段切成若干 bin(跳过空洞),配 send_image.py 多段发送。
用法: elf2regions.py in.elf outdir/prefix   → 生成 prefix_N_0xADDR.bin + 打印 --load 参数"""
import struct, sys, os

#   ★Windows 控制台默认代码页(cp1252/936)装不下中文 -> print 直接抛
#     UnicodeEncodeError,而这是上板路径上的工具,崩在「还没碰到板子」的位置。
#     (2026-10-02 实测:send_image.py 第一行 print 就崩。)
for _s in (sys.stdout, sys.stderr):
    try:
        _s.reconfigure(encoding="utf-8", errors="replace")
    except (AttributeError, ValueError):
        pass

elf, prefix = sys.argv[1], sys.argv[2]
d = open(elf, "rb").read()
assert d[:4] == b"\x7fELF" and d[4] == 1, "要 32 位 ELF"
e_phoff, = struct.unpack_from("<I", d, 28)
e_phentsize, e_phnum = struct.unpack_from("<HH", d, 42)
args = []
n = 0
for i in range(e_phnum):
    off = e_phoff + i * e_phentsize
    p_type, p_offset, p_vaddr, p_paddr, p_filesz = struct.unpack_from("<IIIII", d, off)
    if p_type != 1 or p_filesz == 0:   # PT_LOAD 且有文件内容
        continue
    path = "%s_%d_0x%08X.bin" % (prefix, n, p_paddr)
    open(path, "wb").write(d[p_offset:p_offset + p_filesz])
    args.append("--load %s@0x%08X" % (os.path.basename(path), p_paddr))
    print("段 %d: 0x%08X  %d 字节 → %s" % (n, p_paddr, p_filesz, path))
    n += 1
print("\nsend_image.py 参数: " + " ".join(args))
