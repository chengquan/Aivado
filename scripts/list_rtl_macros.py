#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""list_rtl_macros.py —— 报告:src/operator 的 RTL 里,哪些 `ifdef 开关【没有任何人会打开】。

    python scripts/list_rtl_macros.py          # 打印报告(只读,不改任何文件)

它回答什么
  RTL 里大量行为是靠 `ifdef 选的,而其中大部分宏只能从命令行传(`define 不在任何 RTL 文件里)。
  于是「一颗 bit 里到底有哪些分支」从源码看不出来,得去翻构建脚本。本脚本把三层都数出来:
    ① 门控代码的宏一共多少个;
    ② 其中多少个在 RTL 里从不 `define(只能靠命令行 / 构建脚本传);
    ③ 其中又有多少个连构建脚本、tcl、json、python、shell、C 里都没人提 —— 也就是
       **按仓库现状,没有任何一条路径会把它打开**。它们门控的分支在所有交付产物里都是关的。
  第 ③ 类里有调试探针(*_PROBE,关着正常),也有注释里写着「这是修复」的开关 ——
  后者值得人来确认一次:那个修复到底在不在交付的 bit 里。

它与 check_dead_defines.py 是反方向的两件事
  那个守卫查的是「构建脚本传了、RTL 里没人读」;这个报告查的是「RTL 里在读、没人传」。
  这里只报告、不判 PASS/FAIL:哪些该留(探针)、哪些该清,需要人判断,机器判不了。

它看不见什么
  · 只扫 src/operator(不含 tb/ 与仿真用的 tasks 头);
  · 「没人提」= 在入库的 tcl/sh/py/json/.f/C/ps1/xdc/Makefile 里按整词搜不到。
    某颗 bit 若是手敲命令行带的宏、或者构建脚本没入库,这里看不出来 —— 那正是要人确认的原因。
"""
import io
import os
import re
import subprocess
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
ACC = os.path.join(ROOT, "src", "operator")
ELSEWHERE = ["*.tcl", "*.sh", "*.py", "*.json", "*.f", "*.c", "*.h", "*.ps1", "*.xdc", "Makefile"]


def _strip_comments(t):
    t = re.sub(r"/\*.*?\*/", "", t, flags=re.S)
    return re.sub(r"//[^\n]*", "", t)


def scan():
    defs, hdr, tests = set(), {}, {}
    for dp, dns, fns in os.walk(ACC):
        dns[:] = sorted(d for d in dns if d != "tb")
        for fn in sorted(fns):
            if not fn.endswith((".v", ".sv", ".vh")) or fn.startswith(("tb_", "tasks_", "basic_tasks")):
                continue
            rel = os.path.relpath(os.path.join(dp, fn), ACC).replace(os.sep, "/")
            t = _strip_comments(io.open(os.path.join(dp, fn), encoding="utf-8", errors="replace").read())
            for m in re.finditer(r"`define\s+(\w+)", t):
                defs.add(m.group(1))
                if fn.endswith(".vh"):
                    hdr.setdefault(m.group(1), set()).add(rel)
            for m in re.finditer(r"`(?:ifdef|ifndef|elsif)\s+(\w+)", t):
                tests.setdefault(m.group(1), set()).add(rel)
    return defs, hdr, tests


def main():
    try:
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    except (AttributeError, ValueError):
        pass
    defs, hdr, tests = scan()
    if len(tests) < 20:
        print("★只扫到 %d 个门控宏 —— 路径变了?这个报告多半在空转。" % len(tests))
        return 1
    cmdline_only = sorted(m for m in tests if m not in defs)
    out = subprocess.run(["git", "-C", ROOT, "grep", "-I", "-h", "-o", "-w", "-E", "|".join(cmdline_only),
                          "--"] + ELSEWHERE, stdout=subprocess.PIPE).stdout.decode("utf-8", "replace")
    mentioned = set(out.split())
    orphan = [m for m in cmdline_only if m not in mentioned]

    print("src/operator 的 `ifdef 开关:")
    print("  ① 门控代码的宏(ifdef / ifndef / elsif)        %3d 个" % len(tests))
    print("  ② 其中在 RTL 里从不 `define(只能靠命令行传)    %3d 个" % len(cmdline_only))
    print("  ③ 其中连构建脚本/tcl/json/py/sh/C 里都没人提   %3d 个  ← 按仓库现状,没有任何路径会打开它" % len(orphan))
    shared = {k: v for k, v in hdr.items() if len(v) >= 2}
    print("  另:%d 个宏名在 2 个以上的 *_defines.vh 里各定义一次(最多的:%s)"
          % (len(shared), "、".join("%s×%d" % (k, len(v)) for k, v in
                                    sorted(shared.items(), key=lambda kv: (-len(kv[1]), kv[0]))[:5])))
    print("\n第 ③ 类明细(宏名 —— 在哪些文件里被测试):")
    for m in orphan:
        fs = sorted(tests[m])
        print("  %-34s %s%s" % (m, ", ".join(fs[:3]), " …(共 %d 个文件)" % len(fs) if len(fs) > 3 else ""))
    return 0


if __name__ == "__main__":
    sys.exit(main())
