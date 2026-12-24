#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""check_split_mo_copy.py —— src/soc/axi_rd_4kb_split_mo.v 的逻辑和 axi_rd_4kb_split.v 里 `ifdef SPLIT_MULTI_OUTSTANDING 那一支逐行相同。

    python scripts/check_split_mo_copy.py

为什么要有这个:卷积权重宽读口(conv_shell 的 g_wt_wide)要多笔在途的拆分器,而那一支由全局宏选、CNN 的 bit 不能开,
  所以照抄成单独的模块 axi_rd_4kb_split_mo(docs/rtl-cleanup/2026-12-09-conv-rd512.md §12)。两份以后改了一份忘了另一份,
  仿真照样过(各自的台只测自己那一份),这里拦住。
比什么:① 参数和端口表(module 头到右括号)逐行相同;② 那一支的逻辑行和副本 LB 之后的逻辑行逐行相同。
  逻辑行 = 去掉 // 注释、去掉行尾空白、去掉空行,并去掉带 mark_debug 的探针行(副本不要探针)。注释不比(副本的文件头不一样)。
退出码:0 = 相同,1 = 不同(打出第一处不同)。
"""
import io
import os
import re
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
ORIG = os.path.join(ROOT, "src", "soc", "axi_rd_4kb_split.v")
COPY = os.path.join(ROOT, "src", "soc", "axi_rd_4kb_split_mo.v")


def logic(lines):
    out = []
    for l in lines:
        l = re.sub(r"//.*$", "", l).rstrip()
        if l.strip() and "mark_debug" not in l:
            out.append(l)
    return out


def header(lines):
    a = next(i for i, l in enumerate(lines) if l.startswith("module "))
    b = next(i for i in range(a, len(lines)) if lines[i].startswith(");"))
    return logic(lines[a + 1:b + 1])


def main():
    o = io.open(ORIG, encoding="utf-8").read().split("\n")
    c = io.open(COPY, encoding="utf-8").read().split("\n")
    bad = 0
    if header(o) != header(c):
        print("  ★错 参数 / 端口表不同"); bad = 1
    a = next(i for i, l in enumerate(o) if l.startswith("`ifdef SPLIT_MULTI_OUTSTANDING"))
    b = next(i for i in range(a, len(o)) if o[i].startswith("`else"))
    lb = next(i for i, l in enumerate(c) if l.startswith("localparam integer LB"))
    e = next(i for i in range(lb, len(c)) if c[i].startswith("endmodule"))
    lo, lc = logic(o[a + 1:b]), logic(c[lb + 1:e])
    if lo != lc:
        bad = 1
        k = next((i for i in range(min(len(lo), len(lc))) if lo[i] != lc[i]), min(len(lo), len(lc)))
        print("  ★错 逻辑不同,第 %d 条逻辑行:\n    原:%s\n    副本:%s" % (k + 1, lo[k] if k < len(lo) else "(没有)", lc[k] if k < len(lc) else "(没有)"))
    if not bad:
        print("  ok   axi_rd_4kb_split_mo.v 和 axi_rd_4kb_split.v 的多笔在途那一支逻辑逐行相同(%d 行),端口表相同" % len(lo))
    return bad


if __name__ == "__main__":
    import aivado_io
    aivado_io.usage_if_help(__doc__, __file__)   # -h / --help:只印用法,不开跑
    sys.exit(main())
