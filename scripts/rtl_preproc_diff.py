#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""rtl_preproc_diff.py —— RTL 重构的验收工具:证明「改了文件组织,预处理后的文本一个字节没变」。

    python scripts/rtl_preproc_diff.py snapshot rtl_base.json -f a.v,b.v
    <改 RTL 的组织方式>
    python scripts/rtl_preproc_diff.py compare  rtl_base.json

它解决的是什么
  RTL 里有「按变体 fork」的近似副本(典型:两份各约 980 行、只差 40 行的寄存器文件)。
  想把共享体抽成一份 include,难点不是改,是**怎么证明没改坏** ——
  RTL 没有「产物逐字节相同」这种判据,文本必然变。

判据:**预处理之后**的文本。
  抽 include 是纯预处理层面的搬家:`` `include `` 展开后应当与原来**逐字节相同**。
  相同就意味着综合器看到的输入一模一样 ⇒ 面积/时序/网表不可能变。
  这比「跑仿真过了」强得多,也比「跑一次 synth 对资源」便宜得多(秒级 vs 40 分钟)。
  ⚠ 反过来不成立:预处理文本变了**不等于**改坏了(比如真的参数化掉了一段)。
    那种情况这个工具只负责如实报出来,该不该接受由人判断,然后重存基线。

它不证明什么(两条)
  1) 只证明预处理文本没变。**真正改了逻辑**的重构它管不了 —— 那要跑 tb/ 下的算子台
     (Verilator,`tb/regress_all.sh`,11 个台 20~60 分钟)和综合。
  2) ⚠**它对注释是盲的**。预处理会把注释整个剥掉,所以往 .v 里加一行注释,这个判据照样 PASS。
     好处是重排/改写注释不会被它误报;代价是**抽 include 时注释搬丢了、搬错位了,
     它一个字都不会说**。而这个仓库的 RTL 注释恰恰是资产(记着每处为什么这么写),
     所以注释必须**人眼过一遍 diff**,不能指望这个工具。

Verilator 的两个坑
  · 包含目录要写 `+incdir+dir`,不是 `-I dir`;
  · 本机 verilator 在 nix store 里、不在 PATH,别说"没装"。本脚本会自己找。
"""
import argparse
import hashlib
import io
import json
import os
import subprocess
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SRC = os.path.join(ROOT, "src")


def _wsl(cmd):
    """Windows 上 verilator 住在 WSL 里;Linux 上直接跑。"""
    if sys.platform.startswith("win"):
        return ["wsl", "-e", "bash", "-lc", cmd]
    return ["bash", "-lc", cmd]


def _find_verilator():
    probe = ("command -v verilator 2>/dev/null || "
             "ls /nix/store/*verilator*/bin/verilator 2>/dev/null | head -1")
    r = subprocess.run(_wsl(probe), stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
    out = r.stdout.decode("utf-8", "replace").strip().splitlines()
    return out[0].strip() if out else None


def _incdirs():
    """所有含 .vh 的目录都当包含目录 —— 各算子 include 自己那份 defines。"""
    dirs = set()
    for dp, _, fns in os.walk(SRC):
        if any(f.endswith(".vh") for f in fns):
            dirs.add(os.path.relpath(dp, ROOT).replace(os.sep, "/"))
    return sorted(dirs)


def _wsl_path(p):
    """Windows 路径 → WSL 里的 /mnt/<盘>/…(仓库在哪个工作副本就是哪个,不写死某一台机器的目录)。"""
    p = os.path.abspath(p).replace("\\", "/")
    if len(p) > 1 and p[1] == ":":
        return "/mnt/%s%s" % (p[0].lower(), p[2:])
    return p


def _preprocess(vl, rel, incs):
    """返回预处理后的文本(去掉 verilator 自己插的 `line 标记和空行 —— 它们带绝对路径,
       跟着工作目录变,会制造假差异)。"""
    cmd = "cd '%s' && %s -E %s '%s' 2>/dev/null" % (
        _wsl_path(ROOT) if sys.platform.startswith("win") else ROOT,
        vl, " ".join("+incdir+" + d for d in incs), rel)
    r = subprocess.run(_wsl(cmd), stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
    txt = r.stdout.decode("utf-8", "replace")
    keep = [l.rstrip() for l in txt.split("\n")
            if l.strip() and not l.lstrip().startswith("`line")]
    return "\n".join(keep)


def _snap(files):
    vl = _find_verilator()
    if not vl:
        raise SystemExit("★找不到 verilator。本机它在 nix store 里、不在 PATH;"
                         "见 memory `verilator-only-sim`。")
    incs = _incdirs()
    out = {}
    for rel in files:
        if not os.path.exists(os.path.join(ROOT, rel)):
            raise SystemExit("★没有这个文件:%s" % rel)
        txt = _preprocess(vl, rel, incs)
        if len(txt) < 200:
            raise SystemExit("★%s 预处理只出来 %d 字符 —— 多半是 include 没找到,"
                             "判据会变成空转,先查这里。" % (rel, len(txt)))
        out[rel] = {"sha256": hashlib.sha256(txt.encode("utf-8")).hexdigest(),
                    "lines": len(txt.split("\n"))}
        print("  %-54s %5d 行  %s" % (rel[-54:], out[rel]["lines"], out[rel]["sha256"][:12]))
    return out


def cmd_snapshot(a):
    print("预处理并存基线(%d 个文件)…" % len(a.files))
    snap = _snap(a.files)
    io.open(a.out, "w", encoding="utf-8", newline="\n").write(
        json.dumps({"files": a.files, "pp": snap}, indent=1, sort_keys=True) + "\n")
    print("基线写到 %s" % a.out)
    return 0


def cmd_compare(a):
    base = json.load(io.open(a.out, encoding="utf-8"))
    print("重新预处理并比对(%d 个文件)…" % len(base["files"]))
    now = _snap(base["files"])
    bad = 0
    print()
    for rel in base["files"]:
        w, g = base["pp"].get(rel, {}), now.get(rel, {})
        if w.get("sha256") == g.get("sha256"):
            print("  OK   %-54s 预处理后逐字节相同(%d 行)" % (rel[-54:], g.get("lines", 0)))
        else:
            bad += 1
            print("  ★变了 %-54s %d 行 -> %d 行" % (rel[-54:], w.get("lines", 0), g.get("lines", 0)))
    print()
    if bad:
        print("%d / %d 个文件预处理后变了。" % (bad, len(base["files"])))
        print("  抽 include 这类纯搬家**不该**改变预处理文本。若是有意改的(比如真参数化掉一段),")
        print("  重存基线、并在 commit 里说清为什么,然后必须补跑算子台与一次 synth 对资源。")
        print("FAIL")
        return 1
    print("全部逐字节相同 ⇒ 综合器看到的输入没变,面积/时序/网表不可能变。")
    print("★注意:它只证明预处理文本没变,不证明逻辑对 —— 那归 tb/ 下的算子台和综合。")
    print("PASS")
    return 0


def main():
    try:                                               # 输出编码要先设:--help 在 parse_args 里就打印,晚了在 cp1252 的管道上会报 UnicodeEncodeError
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    except (AttributeError, ValueError):
        pass
    ap = argparse.ArgumentParser(description="RTL 预处理文本逐字节比对(重构安全网)")
    sub = ap.add_subparsers(dest="cmd", required=True)
    for name, fn in (("snapshot", cmd_snapshot), ("compare", cmd_compare)):
        p = sub.add_parser(name)
        p.add_argument("out", help="基线 json 路径")
        p.add_argument("-f", "--files", default="", help="逗号分隔的 RTL 路径(相对仓库根)")
        p.set_defaults(func=fn)
    a = ap.parse_args()
    a.files = [x.strip().replace("\\", "/") for x in a.files.split(",") if x.strip()]
    try:
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    except (AttributeError, ValueError):
        pass
    if a.cmd == "snapshot" and not a.files:
        raise SystemExit("★snapshot 要用 -f 指定文件")
    return a.func(a)


if __name__ == "__main__":
    sys.exit(main())
