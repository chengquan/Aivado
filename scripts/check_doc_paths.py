#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""check_doc_paths.py —— 源码、脚本、清单、文档里以纯文本写的 `docs/….md` 路径都要真有这个文件。

为什么有这个守卫(改进清单 §22 第 6 条 / 第 11 节):
  `check_doc_links.py` 只管 Markdown 链接。可文档名还以纯文本出现在 RTL / 固件注释、部署清单的说明字段、
  `models/dse.py`(GUI 会显示)、构建脚本头注里 —— 文档一挪,这些引用不报错地失效。
  文档挪动、改名时,由这个守卫报出没跟着改的引用。

判据:被 git 管着的文本文件里,每个形如 `docs/<路径>.md` 的引用(前面不是字母数字,允许前缀 `../`),
  文件都存在。不查:`docs/archive/` 和 `docs/rtl-cleanup/` 里的记录本身(写的是当时的路径)、
  `docs/rtl-rename/`、`formal/board/data-*`(原样存的运行输出)、各个 `archive/` 目录。
退出码:0 = 全在;1 = 有找不到的(逐条列出)。
"""
import hashlib
import io
import os
import re
import subprocess
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
TEXT = (".md", ".py", ".v", ".vh", ".sv", ".c", ".h", ".tcl", ".sh", ".ps1", ".json", ".tmpl", ".lean", ".f", ".xdc")
SKIP = ("docs/archive/", "docs/rtl-cleanup/", "docs/rtl-rename/", "formal/board/data-",
        "scripts/public_release/")     # 生成公开版的工具:名单和 overlay/ 里写的是公开版里的路径
PAT = re.compile(r"(?<![A-Za-z0-9_])(?:\.\./)*(docs/[^\s`'\"()<>|,,;;:]+?\.md)")


def main():
    try:
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    except (AttributeError, ValueError):
        pass
    files = subprocess.run(["git", "-c", "core.quotepath=off", "ls-files"], cwd=ROOT,
                           stdout=subprocess.PIPE).stdout.decode("utf-8").split("\n")
    # 公开发行版里不带的开发记录(docs/NOT-IN-RELEASE.txt,由 scripts/public_release/make_public.py 生成;
    # 内部仓库没有这个文件):源码注释里还写着它们的路径,文件不在发行版里,单独计数,不算找不到。
    # 清单里每行是路径的 SHA-256 前 16 位(不把没带出来的文件名再列一遍)。
    absent = set()
    lst = os.path.join(ROOT, "docs", "NOT-IN-RELEASE.txt")
    if os.path.isfile(lst):
        absent = {l.strip() for l in io.open(lst, encoding="utf-8") if l.strip() and not l.startswith("#")}
    bad, n, n_absent = [], 0, 0
    for f in files:
        if not f.endswith(TEXT) or f.startswith(SKIP) or "/archive/" in f:
            continue
        p = os.path.join(ROOT, f)
        if not os.path.isfile(p):
            continue
        try:
            s = io.open(p, encoding="utf-8").read()
        except UnicodeDecodeError:
            continue
        for i, line in enumerate(s.split("\n"), 1):
            for m in PAT.finditer(line):
                if re.search(r"[*%…]|\.\.\.", m.group(1)):      # 通配 / 格式串 / 省略写法,不是具体文件
                    continue
                if re.search(r"https?://\S*$", line[:m.start()]):  # 外部网址里恰好带 docs/….md 的一段(别人仓库的文件),不是本仓库的路径
                    continue
                n += 1
                if not os.path.isfile(os.path.join(ROOT, m.group(1))):
                    if hashlib.sha256(m.group(1).encode("utf-8")).hexdigest()[:16] in absent:
                        n_absent += 1
                    else:
                        bad.append("%s:%d: %s" % (f, i, m.group(1)))
    print("纯文本的 docs/….md 引用 %d 处,找不到的 %d 处" % (n, len(bad))
          + (";另有 %d 处指向发行版里不带的开发记录(docs/NOT-IN-RELEASE.txt)" % n_absent if absent else ""))
    for b in bad[:60]:
        print("  ★" + b)
    print("FAIL" if bad else "PASS")
    return 1 if bad else 0


if __name__ == "__main__":
    import aivado_io
    aivado_io.usage_if_help(__doc__, __file__)   # -h / --help:只印用法,不开跑
    sys.exit(main())
