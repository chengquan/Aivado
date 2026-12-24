#!/usr/bin/env python3
"""flip_in_image.py <vmlinux> <needle_elf> <needle_foff> <bit> <hex_in> <hex_out>
在 DRAM 镜像 hex 里翻转"needle_elf 中文件偏移 needle_foff 处的字节所在词"的一个 bit。
定位链:needle 字节串 → vmlinux 文件偏移 → 程序头映射到虚地址 → 物理地址
(0x80400000 + vaddr - 0xc0000000) → hex 的 @100000 段词行。
"""
import re, struct, subprocess, sys
def _readelf():
    """按 riscv_env.sh 同一套优先级找 readelf（RV= 可覆盖）。"""
    import glob
    import os
    import shutil
    rv = os.environ.get("RV")
    if rv and shutil.which(rv + "readelf"):
        return rv + "readelf"
    for t in ("riscv64-unknown-elf", "riscv-none-elf", "riscv64-elf", "riscv32-unknown-elf"):
        if shutil.which(t + "-readelf"):
            return t + "-readelf"
    for d in (os.path.expanduser("~/opt/xpack-riscv-none-elf-gcc-*/bin"),
              "/opt/xpack-riscv-none-elf-gcc-*/bin"):
        for hit in sorted(glob.glob(os.path.join(d, "riscv-none-elf-readelf"))):
            return hit
    raise SystemExit("找不到 riscv*-readelf。装裸机工具链，"
                     "或 RV=/path/to/riscv-none-elf- 指过来"
                     "（优先级同 sdk/baremetal/riscv_env.sh）。")

vml, needle_elf, foff, bit, hin, hout = sys.argv[1:7]
foff, bit = int(foff, 0), int(bit, 0)

needle_all = open(needle_elf, "rb").read()
probe = needle_all[foff:foff + 48]            # 目标处 48 字节做指纹
vm = open(vml, "rb").read()
i = vm.find(probe)
assert i >= 0, "指纹没在 vmlinux 里找到(压缩没关?)"
assert vm.find(probe, i + 1) < 0, "指纹不唯一,加长 probe"

# vmlinux 文件偏移 → 虚地址(按 PT_LOAD)
#   readelf 也别写死三元组 —— 装 xPack 的机器上没有 riscv64-unknown-elf-*。
#     用与 sdk/baremetal/riscv_env.sh 同一套优先级找，RV= 可覆盖。
out = subprocess.run([_readelf(), "-l", vml],
                     capture_output=True, text=True).stdout
vaddr = None
for m in re.finditer(r'LOAD\s+0x([0-9a-f]+)\s+0x([0-9a-f]+)\s+0x[0-9a-f]+\s+0x([0-9a-f]+)', out):
    o, v, fsz = (int(m.group(k), 16) for k in (1, 2, 3))
    if o <= i < o + fsz:
        vaddr = v + (i - o)
        break
assert vaddr is not None, "偏移不在任何 LOAD 段"
phys = 0x80400000 + (vaddr - 0xC0000000)
word_off = (phys - 0x80400000) // 4
bit_in_word = (phys % 4) * 8 + bit            # 目标字节在词内的位位置
print(f"目标: {needle_elf}+0x{foff:x} → vmlinux@0x{i:x} → 虚 0x{vaddr:x} → 物 0x{phys:x}"
      f" → @100000 段词 0x{word_off:x} bit{bit_in_word}")

lines = open(hin).read().splitlines()
inseg, off = False, -1
for j, ln in enumerate(lines):
    t = ln.strip()
    if t.startswith("@"):
        inseg = (t == "@100000")
        continue
    if inseg and re.fullmatch(r'[0-9a-fA-F]{8}', t):
        off += 1
        if off == word_off:
            w = int(t, 16)
            lines[j] = "%08x" % (w ^ (1 << bit_in_word))
            print(f"翻转: {w:08x} -> {w ^ (1 << bit_in_word):08x}")
            break
else:
    sys.exit("没找到目标词行")
open(hout, "w").write("\n".join(lines) + "\n")
