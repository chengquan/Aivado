#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""verify_words.py —— 读权重 blob 的三个关键偏移各取一个 32-bit 字,肉眼核对权重灌没灌错。

    python models/verify_words.py                 # 默认查 models/qwen_hw.bin
    python models/verify_words.py <blob> [off...] # 指定文件/偏移(偏移写 0x… 或十进制)

  0x0 / 0x8000000 / 0x20000000 分别落在头部、中段、尾段 —— 全 0 或全 F 就说明那段没写进去。
  ⚠ 这只是【存在性】抽查,不是逐字节校验;逐字节看 sum32(见 docs 各模型部署文档)。

为什么不写 `open("qwen_hw.bin")`:这是**裸相对路径**,只有当你恰好 cd 到
  放着那个 blob 的目录时才跑得起来(仓库里 blob 在 models/ 下,从仓库根跑就 FileNotFoundError)。
  同一类毛病仓库里清过一轮(`scripts/check_portable_paths.py`),但那个守卫只盯 27 个上板脚本,
  盯不到这里。所以默认按【本文件所在目录】找,也可以直接传路径。
"""
import os
import struct
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
DEFAULT = os.path.join(HERE, "qwen_hw.bin")
DEFAULT_OFFS = (0x0, 0x8000000, 0x20000000)


def main(argv):
    try:
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    except (AttributeError, ValueError):
        pass
    path = argv[1] if len(argv) > 1 else DEFAULT
    offs = [int(a, 0) for a in argv[2:]] or list(DEFAULT_OFFS)
    if not os.path.exists(path):
        print("找不到 blob:%s" % path)
        print("  权重 blob 是生成物、按仓库政策不入库。先按对应模型的部署文档打包,")
        print("  或直接指过去:python models/verify_words.py <path-to-blob>")
        return 1
    size = os.path.getsize(path)
    print("blob %s  (%s 字节)" % (path, f"{size:,}"))
    bad = 0
    with open(path, "rb") as f:
        for off in offs:
            if off + 4 > size:
                print("  w@%#010x = (超出文件末尾,文件只有 %s 字节)" % (off, f"{size:,}"))
                bad += 1
                continue
            f.seek(off)
            w = struct.unpack("<I", f.read(4))[0]
            #   全 0 / 全 F 是"那段没写进去"的典型征兆 —— 明说出来,别让人自己盯十六进制
            hint = ""
            if w == 0:
                hint = "   ★全 0:这一段很可能没灌进去"
            elif w == 0xFFFFFFFF:
                hint = "   ★全 F:这一段很可能没灌进去"
            if hint:
                bad += 1
            print("  w@%#010x = %08x%s" % (off, w, hint))
    if bad:
        print("\n有 %d 个偏移可疑(全 0 / 全 F / 越界)。这只是抽查,逐字节请看 sum32。" % bad)
        return 1
    print("\n三个偏移都有非平凡数据。★这只是存在性抽查,不证明内容对;逐字节看 sum32。")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
