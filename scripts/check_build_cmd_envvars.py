#!/usr/bin/env python3
# -*- coding: utf-8 -*-
r"""check_build_cmd_envvars.py —— build 脚本**必须带**的环境变量,所有调用它的命令里都得有。

为什么有这个守卫(踩坑总账 §9.60 六 / 二十六):
  有的 build 脚本靠**环境变量追加 define**,例如

      GELU_PIPE7=1 vivado -mode batch -source build_llm_from_src_mo.tcl   (示例脚本名)

  `GELU_PIPE7` 在 tcl 正文里看不见;不带它构建出来的是**另一颗、没有上板验证过的 bit**。
  清单(`models/deploy/*.json` 的 `bit_build`)是「该怎么建」的权威出处,它里面的命令
  少了这个变量时,后果不是报错,而是**静默建错一颗**。

  ⇒ 两层防护:① 脚本自己拦(不带就 `exit 1`;以前混合平台的 LLM 入口就这样拦 GELU_PIPE7,2026-12-09 随混合平台删了);
                ② 本守卫:**凡是脚本自己要拦的变量,所有调用它的命令里都必须出现**,
                   保证那条命令**在每一处被引用时**都是完整的。
  「必须带的环境变量」不能只写在文档里 —— 文档会被人跳过,`exit 1` 不会。

判据:
  ① 从 `fpga/**/build*.tcl` 里找出**自己会因为缺某个环境变量而退出**的脚本
     (形如 `if {![info exists env(X)] ...} { ... exit 1 }`)→ 得到 (脚本, 必需变量);
  ② 在所有跟踪的 `.md` / `.json` / `.py` / `.sh` 里找调用该脚本的命令
     (含 `-source <脚本名>` 的那一行/那个字符串);
  ③ 每条这样的命令里都必须出现 `X=`(值非 0)。缺一处就 FAIL 并指名文件与行。
  ⚠ 只认「脚本自己会退出」的变量。像 `build_llm_from_src_mo.tcl` 那种
     `foreach {ev mac} {...}` 的**可选**追加不算必需(它不带也能建,只是建出另一颗)——
     那种情况本守卫不管,靠文档和 §9.60 六 的记录。
"""
import io
import os
import re
import subprocess
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

#   ① 脚本里「缺这个变量就退出」的形状。Tcl 写法有几种,这里认两种常见的:
#      if {![info exists env(X)] || $env(X) eq "" ...} { ... exit 1 }
RE_REQ = re.compile(
    r"!\[info exists env\((\w+)\)\][^\n]*\n(?:[^\n]*\n){0,6}?[^\n]*exit 1", re.M)
EXTS = (".md", ".json", ".py", ".sh", ".ps1", ".tcl")


def tracked():
    try:
        out = subprocess.run(["git", "ls-files"], cwd=ROOT, capture_output=True,
                             text=True, encoding="utf-8", errors="replace")
        return [l.strip() for l in out.stdout.splitlines() if l.strip()]
    except Exception:
        return []


def scan_calls(need, texts):
    """need = {脚本基名: 必需变量集合};texts = [(文件, 行列表)]。返回 (漏带变量的调用点列表, 调用点个数)。"""
    bad, n_cite = [], 0
    for rel, lines in texts:
        for i, ln in enumerate(lines, 1):
            for script, vs in need.items():
                #   只看「真的在调用它」的行:要有 -source <script>
                if ("-source" not in ln) or (script not in ln):
                    continue
                #   脚本自己的头注里会写用法示例,那是说明不是调用点 —— 但写错了同样误导人,
                #   所以照样检查;唯一跳过的是脚本自己那行 `if {![info exists env(...)`。
                if "info exists env(" in ln:
                    continue
                n_cite += 1
                for v in sorted(vs):
                    if not re.search(re.escape(v) + r"\s*=\s*[^0\s]", ln):
                        bad.append((rel, i, script, v, ln.strip()[:150]))
    return bad, n_cite


def main():
    try:
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    except (AttributeError, ValueError):
        pass
    files = tracked()
    if not files:
        print("[ERR] git ls-files 拿不到文件清单 —— 判据失效")
        return 1

    #   ---- ① 哪些 build 脚本自己会拦 ----
    need = {}        # 脚本基名 -> 必需变量集合
    for rel in files:
        if not re.match(r"fpga/.*/build[^/]*\.tcl$", rel):
            continue
        p = os.path.join(ROOT, rel)
        try:
            s = io.open(p, encoding="utf-8", errors="replace").read()
        except Exception:
            continue
        vs = set(RE_REQ.findall(s))
        if vs:
            need[os.path.basename(rel)] = vs
            print("  必需变量: %-34s <- %s" % (os.path.basename(rel), ", ".join(sorted(vs))))
    #   自测(防永绿):现在仓库里没有一份 build 脚本自己拦环境变量(纯 PS 入口把宏写死在 DEFS 里),
    #     下面那段对仓库会「无事可查」;先拿样本证明 ① 认得出拦截、②③ 认得出漏带变量的调用点,再说 PASS。
    _smp = 'if {![info exists env(GELU_PIPE7)] || $env(GELU_PIPE7) eq ""} {\n    puts "ERROR"\n    exit 1\n}\n'
    _vs = set(RE_REQ.findall(_smp))
    _bad = scan_calls({"build_x.tcl": _vs}, [("doc.md", ["vivado -mode batch -source build_x.tcl",
                                                       "GELU_PIPE7=1 vivado -mode batch -source build_x.tcl"])])
    if _vs != {"GELU_PIPE7"} or [b[1] for b in _bad[0]] != [1]:
        print("[ERR] 自测不过:样本里的拦截 / 漏带变量的调用点没认出来(%r / %r)—— 判据失效" % (_vs, _bad))
        return 1
    print("  自测:样本脚本的拦截认出来了,漏带 GELU_PIPE7 的那条调用点报了、带了的不报")
    if not need:
        print("  (仓库里没有 build 脚本自己拦环境变量 —— 这一项对仓库无事可查;判据本身自测通过)")
        print("\n[PASS] 无需检查")
        return 0

    #   ---- ②③ 所有调用点都得带上 ----
    texts = []
    for rel in files:
        if not rel.endswith(EXTS):
            continue
        try:
            texts.append((rel, io.open(os.path.join(ROOT, rel), encoding="utf-8", errors="replace").read().split("\n")))
        except Exception:
            continue
    bad, n_cite = scan_calls(need, texts)

    print("  扫了 %d 个跟踪文件,找到 %d 处调用点" % (len(files), n_cite))
    if n_cite == 0:
        print("[ERR] 一个调用点都没找到 —— 正则与实际写法脱节,判据失效")
        return 1
    if bad:
        print("\n[FAIL] %d 处调用命令缺了必需的环境变量:" % len(bad))
        for rel, i, script, v, ln in bad:
            print("  - %s:%d 调用 %s 却没带 %s=" % (rel, i, script, v))
            print("      %s" % ln)
        print("\n  ⇒ 这类缺失**不会报错,会静默建出另一颗 bit**(踩坑总账 §9.60 六)。")
        print("     要么把变量写进命令,要么别在这里写那条命令。")
        return 1
    print("\n[PASS] 所有调用点都带齐了脚本自己要求的环境变量")
    return 0


if __name__ == "__main__":
    import aivado_io
    aivado_io.usage_if_help(__doc__, __file__)   # -h / --help:只印用法,不开跑
    sys.exit(main())
