#!/usr/bin/env python3
# check_fw_windows.py -- 固件里不许再写死加速器的 CSR 窗口号。
#
#   窗口号(S_AXI_ADDR[20:18] 选哪个算子)是硬件契约,唯一来源是 models/gen_addr_map.py 生成的
#   sdk/baremetal/examples/acc_addr_map.h(交付 SoC 的默认表;导出工程放它自己那份,窗口按实际例化的
#   算子紧排)。Linux 用户态那边是 sdk/linux/acc_operator.h 的 ACC_WIN_*。
#   固件里写死 (1u<<18) / (4u<<18) 之类时,在交付 SoC 上没事,编给导出工程(convint8=0、pool=1)
#   就把卷积的 CSR 写进 pool 的窗口 —— 板上 `L1 conv MISS` / `[pool TIMEOUT]`,编译器一声不吭
#   (docs/性能优化与问题定位-台账.md §2)。
#
#   判据(只看代码,注释剥掉以后):
#     ① `<数字>u << 18` —— 窗口位的手写形式
#     ② 0x96xx_xxxx 里除 CSR 基址 0x9600_0000 以外、按窗口跨度对齐的字面地址 —— 窗口基址的手写形式
#     ③ acc_addr_map.h 以外的 `#define ACC_WIN_<算子> <数字>` —— 把窗口号钉死(命令行 -D 不算,那是有意的)
#   扫 sdk/baremetal 和 sdk/linux 下全部 .c / .h(build/ 产物除外)。
#   有意保留的写在 ALLOW 里,并写明为什么。
#   用法:python scripts/check_fw_windows.py      退出码 0 = 没有写死的;1 = 有
import os, re, sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SCAN = [os.path.join(ROOT, "sdk", "baremetal"), os.path.join(ROOT, "sdk", "linux")]
#   相对 ROOT 的路径 -> 理由
ALLOW = {
    "sdk/baremetal/examples/acc_addr_map.h": "它就是唯一来源(models/gen_addr_map.py 生成)",
}
SPAN = 0x40000
OPS = r"(?:CONV|CONVINT8|CONVDW|ELEM|MATRIX|POOL|MX|DEPTHWISE|CI8)"
R_SHIFT = re.compile(r"\b(\d+)[uU]?\s*<<\s*18\b")
R_ADDR = re.compile(r"\b0[xX]96([0-9a-fA-F]{6})[uU]?\b")
R_PIN = re.compile(r"^\s*#\s*define\s+ACC_WIN_%s\s+\(?\s*\d" % OPS, re.M)


def strip_comments(t):
    #   保留换行,行号才对得上
    t = re.sub(r"/\*.*?\*/", lambda m: "\n" * m.group(0).count("\n"), t, flags=re.S)
    return re.sub(r"//[^\n]*", "", t)


def scan(path):
    t = strip_comments(open(path, encoding="utf-8", errors="replace").read())
    hits = []
    for i, ln in enumerate(t.split("\n"), 1):
        for m in R_SHIFT.finditer(ln):
            hits.append((i, "窗口位写死 %s" % m.group(0)))
        for m in R_ADDR.finditer(ln):
            off = int(m.group(1), 16)
            if off and off % SPAN == 0:
                hits.append((i, "窗口基址写死 %s" % m.group(0)))
    for m in R_PIN.finditer(t):
        hits.append((t.count("\n", 0, m.start()) + 1, "窗口号钉死 %s" % m.group(0).strip()))
    return hits


def main():
    try:   # Windows 控制台默认 cp1252 / 936,打印中文或 ★ 会抛 UnicodeEncodeError
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    except (AttributeError, ValueError):
        pass
    bad, n = [], 0
    for top in SCAN:
        for d, dirs, files in os.walk(top):
            dirs[:] = [x for x in dirs if x != "build" and not x.startswith(".")]
            for fn in files:
                if not fn.endswith((".c", ".h")):
                    continue
                p = os.path.join(d, fn)
                rel = os.path.relpath(p, ROOT).replace(os.sep, "/")
                n += 1
                if rel in ALLOW:
                    continue
                for ln, what in scan(p):
                    bad.append("%s:%d  %s" % (rel, ln, what))
    print("扫了 %d 个固件源文件(sdk/baremetal + sdk/linux),写死的窗口 %d 处" % (n, len(bad)))
    for b in bad:
        print("  ★" + b)
    if bad:
        print("  -> 改成 (ACC_WIN_<算子>*ACC_WIN_SPAN),#include \"acc_addr_map.h\"(Linux 用户态用 ../acc_operator.h 的 ACC_WIN_*);"
              "交付 SoC 的默认值不变,固件 md5 不变(scripts/check_firmware_md5.py 会核)。")
        print("FAIL")
        return 1
    print("PASS")
    return 0


if __name__ == "__main__":
    import aivado_io
    aivado_io.usage_if_help(__doc__, __file__)   # -h / --help:只印用法,不开跑
    sys.exit(main())
