#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""check_doc_links.py —— 守卫:markdown 里指向仓库内文件的链接不能是死链。

    python scripts/check_doc_links.py           # 有死链就非零退出
    python scripts/check_doc_links.py --list    # 连同统计一起列出所有被链接的目标

为什么有这个守卫:docs/ 有 109 个 markdown、互相引用很密,
  文件改名/清理时很容易留下死链。典型几类:指向已删除或改名的文件;相对层级少一级
  (`../../../../docs/...` 实际指到 `fpga/docs/`);`seg[30+i](非阻塞,…)` 这种文字被 markdown
  当成链接渲染(不是链接,但在网页上会变成坏链接)。
  死链本身不影响跑,但它是「文档已经开始腐烂」的第一个可机械检测的信号。

第二条判据:**check_all.py 里注册的每一项自检,scripts/README.md 都要提到**。
  表是照 check_all 读的,缺一行 = 文档落后于代码,而且没有任何东西会报;最容易漏的是
  不在 `scripts/` 下的项(如 `models/deploy/check_manifests.py`)。
  反向不查:README 提到而 check_all 里没有的是**合法的**(`check_ifdef_port.py` 要传参、
  reference 在交付树里,所以故意不进一键入口 —— README 自己写明了)。

判定口径:
  - 只查仓库内相对链接;http/https/mailto/纯锚点(#...)跳过。
  - 链接里的 `#anchor` 去掉后再查文件是否存在(不校验锚点本身)。
  - 百分号转义(中文文件名常见)会还原。
  - 目标是目录也算存在(docs 里有指向目录的链接)。
"""
import argparse
import io
import os
import re
import subprocess
import sys
import urllib.parse

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
LINK = re.compile(r"\[[^\]]*\]\(([^)]+)\)")
SKIP_PREFIX = ("http://", "https://", "mailto:", "#", "<")


def main():
    try:                                               # 输出编码要先设:--help 在 parse_args 里就打印,晚了在 cp1252 的管道上会报 UnicodeEncodeError
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    except (AttributeError, ValueError):
        pass
    ap = argparse.ArgumentParser(description="markdown 内部链接死链守卫")
    ap.add_argument("--list", action="store_true", help="列出所有被链接的仓库内目标")
    a = ap.parse_args()
    try:
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    except (AttributeError, ValueError):
        pass

    os.chdir(ROOT)
    out = subprocess.run(["git", "ls-files", "*.md"], capture_output=True, text=True)
    #   scripts/public_release/ 是生成公开版的工具:它的名单、改写表和 overlay/ 里的文档写的是公开版里的路径,不是本仓库的,不在这里查。
    files = [f for f in out.stdout.splitlines() if f.strip() and not f.startswith("scripts/public_release/overlay/")]
    bad, seen = [], set()
    for f in files:
        d = os.path.dirname(f)
        try:
            s = io.open(f, encoding="utf-8", errors="replace").read()
        except OSError:
            continue
        for m in LINK.finditer(s):
            t = m.group(1).strip()
            if t.startswith(SKIP_PREFIX) or not t:
                continue
            t = urllib.parse.unquote(t.split("#")[0].strip())
            if not t:
                continue
            p = os.path.normpath(os.path.join(d, t)).replace(os.sep, "/")
            seen.add(p)
            if not os.path.exists(p):
                bad.append((f, t))

    print("markdown %d 个,仓库内链接目标 %d 个,死链 %d 条" % (len(files), len(seen), len(bad)))
    if a.list:
        for p in sorted(seen):
            print("    %s %s" % ("OK " if os.path.exists(p) else "MISS", p))
    for f, t in bad:
        print("  死链: %-56s -> %s" % (f, t))
    #   bad 是死链列表;第二条判据只需要一个计数,单独算总
    n_undoc = check_checks_documented()
    fail = bool(bad) or n_undoc > 0
    print("PASS" if not fail else "FAIL")
    return 0 if not fail else 1


def check_checks_documented():
    """第二条判据:check_all.py 注册的每一项,scripts/README.md 都得提到(按脚本文件名)。"""
    import importlib.util
    ca_path = os.path.join(ROOT, "scripts", "check_all.py")
    spec = importlib.util.spec_from_file_location("_ca", ca_path)
    ca = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(ca)
    rd = io.open(os.path.join(ROOT, "scripts", "README.md"),
                 encoding="utf-8", errors="replace").read()
    miss = []
    for name, cmd, _desc in ca.CHECKS:
        base = os.path.basename(cmd[1])
        if base not in rd:
            miss.append((name, cmd[1]))
    print("\ncheck_all 注册 %d 项;scripts/README 未提到 %d 项" % (len(ca.CHECKS), len(miss)))
    for name, path in miss:
        print("  ★%-14s %s —— scripts/README.md 的自检表里没有它(表是照 check_all 读的)" % (name, path))
    if miss:
        print("  -> 给它补一行,写清它断言什么(不在 scripts/ 下的也要写,注明路径)。")
    return len(miss)


if __name__ == "__main__":
    sys.exit(main())
