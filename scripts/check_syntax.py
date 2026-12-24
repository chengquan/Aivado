#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""check_syntax.py —— 守卫:所有跟踪的 .py 能被解析,所有跟踪的 .sh 能过 `bash -n`。

    python scripts/check_syntax.py

为什么值得有:仓库里大量 .py/.sh 是不常跑的工具脚本,没人会定期执行它们;
  一次重命名或一次手改就可能留下语法错,而错误要等到下一个人真的去用那条路径时才暴露
  (那时候往往是在板子前面)。解析/`bash -n` 是最便宜的一层网:秒级、零副作用。
  ⚠ 它只证明"能解析",不证明"能跑对"。
"""
import ast
import io
import os
import shutil
import subprocess
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


def tracked(pattern):
    r = subprocess.run(["git", "ls-files", pattern], capture_output=True, text=True, cwd=ROOT)
    return [f for f in r.stdout.splitlines() if f.strip()]


def main():
    try:
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    except (AttributeError, ValueError):
        pass
    os.chdir(ROOT)
    bad = []

    pys = tracked("*.py")
    for f in pys:
        try:
            ast.parse(io.open(f, encoding="utf-8", errors="replace").read(), filename=f)
        except SyntaxError as e:
            bad.append("%s:%s: %s" % (f, e.lineno, e.msg))
    print("python: %d 个,语法错 %d 个" % (len(pys), len(bad)))

    nbad_py = len(bad)
    shs = tracked("*.sh")
    bash = shutil.which("bash")
    if bash:
        for f in shs:
            r = subprocess.run([bash, "-n", f], capture_output=True, text=True)
            if r.returncode != 0:
                bad.append("%s: %s" % (f, (r.stderr or "").strip().splitlines()[:1]))
        print("shell : %d 个,语法错 %d 个" % (len(shs), len(bad) - nbad_py))
    else:
        print("shell : 跳过(本机没有 bash)")

    #   ---- PowerShell:含非 ASCII 的 .ps1 必须带 UTF-8 BOM ----
    #   现象:无 BOM 的 .ps1 里写一段带中文字符串的 Write-Host,
    #     Windows PowerShell 5.1 报一串 `Unexpected token 'ä¸å¼€ä¸²å£'`。
    #     原因 = **没有 BOM** → PS 5.1 按系统 ANSI(如 cp1252)解码 →
    #     `打` 的 UTF-8 字节 E6 89 93 里那个 **0x93 在 cp1252 是左弯双引号 “**,
    #     而 **PowerShell 把弯引号也当字符串分隔符** → 字符串在错的地方断开。
    #     同一份内容对照:无 BOM+LF 8 错 / 无 BOM+CRLF 8 错 / **有 BOM 0 错**
    #     ⇒ 与行尾无关,只由 BOM 决定。危险字节 = 0x91–0x94(cp1252 的 ‘ ’ “ ”)。
    #   为什么按「含非 ASCII」判而不是按「含 0x91–0x94」判:后者是**埋着的雷**的判据,
    #     不是**雷本身**。无 BOM 的 .ps1 含 0x94 也可能照样能解析 ——
    #     只要那些字节都在注释里(`#` 到行尾,弯引号无害)。谁第一次把这类汉字写进
    #     **字符串字面量**,文件立刻不解析。所以判据要拦在「无 BOM + 有非 ASCII」这一步,
    #     而不是等它真的炸(炸出来的报错也完全不提 encoding,极难查)。
    #   纯 ASCII 的 .ps1 不要求 BOM(没有这个风险,不制造无谓改动)。
    ps1s = tracked("*.ps1")
    nbad_sh = len(bad)
    n_nonascii = 0
    for f in ps1s:
        raw = open(f, "rb").read()
        has_bom = raw[:3] == b"\xef\xbb\xbf"
        body = raw[3:] if has_bom else raw
        if not any(b > 0x7F for b in body):
            continue                                # 纯 ASCII:跳过
        n_nonascii += 1
        if not has_bom:
            hot = sorted({b for b in body if b in (0x91, 0x92, 0x93, 0x94)})
            bad.append("%s: 含非 ASCII 但**没有 UTF-8 BOM** —— PowerShell 5.1 会按 ANSI 解码,"
                       "0x91-0x94 会变成弯引号并被当字符串分隔符%s"
                       % (f, ("(本文件已含 %s,目前只因为它们在注释里才没炸)"
                              % " ".join(hex(h) for h in hot)) if hot else ""))
    print("ps1   : %d 个(其中 %d 个含非 ASCII,须带 BOM),缺 BOM %d 个"
          % (len(ps1s), n_nonascii, len(bad) - nbad_sh))

    for b in bad:
        print("  " + b)
    print("PASS" if not bad else "FAIL")
    return 0 if not bad else 1


if __name__ == "__main__":
    import aivado_io
    aivado_io.usage_if_help(__doc__, __file__)   # -h / --help:只印用法,不开跑
    sys.exit(main())
