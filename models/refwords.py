#!/usr/bin/env python3
# refwords.py -- 抽查 gpt2_hw.bin 权重 blob 的布局:打印文件大小 + 几个关键偏移处的 32-bit 字。
#   用法: cd models && python3 refwords.py   (读同目录的 gpt2_hw.bin)
#
# 用途:灌 327MB GPT-2 权重到 PS-DDR 后,最小的「这几个字对不对」抽查手段。无代码引用。
#   ⚠「看几个字的指纹」不可靠:验权重只信固件真实 token 输出,不信 mrd 指纹。
#     所以这个脚本只适合【定位 blob 是否整体错位】,不能当权重正确性的判据。
import struct
data=open("gpt2_hw.bin","rb").read(); n=len(data)
print("filesize =", n, "=", hex(n), " last word byte-off =", hex(n-4))
for o in [0, 0x08000000, 0x10000000, 0x13000000, n-4]:
    w=struct.unpack_from("<I", data, o)[0]
    print("  byte 0x%08X: word = 0x%08X" % (o, w))
