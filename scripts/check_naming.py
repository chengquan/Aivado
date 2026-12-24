#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""check_naming.py —— 命名规范自检(只报告,不拦提交)。

    python scripts/check_naming.py               # 摘要 + 每条规则最多列 15 条
    python scripts/check_naming.py -v            # 全部列出
    python scripts/check_naming.py --rule header # 只看一条规则
    python scripts/check_naming.py --base origin/main   # 「新代码」= 相对这个提交新增的行

规则(规范全文见 docs/算子重构-模板与路线.md「命名」一节):
  rtl-module    RTL 文件名 == 文件里第一个 module 名
  rtl-dup       src/ 下没有两个同名 RTL 文件
  tb-name       testbench(module 名以 tb 开头)的文件名是 tb_<x>.v,且 module == 文件名
  script-name   .py/.sh/.c/.h/.json/.tcl 文件名是 小写字母数字 + 下划线
  header        文件头注释第一行若以文件名开头,那必须是它自己的名字(抓「抄来的头没改名」)
                另外统计「头注释第一行没写文件名」的个数(只是信息,不算违规)
  legacy-name   新增的行里不许出现 yokatta / qsoc;另报现存个数
  legacy-live   代码目录(LEGACY_STRICT)里不许出现 yokatta,登记过的例外(LEGACY_ALLOW)除外。代码目录是
                src/operator,旧名只允许出现在这几类地方:上游工程的文件名、GUI 认 B1 之前自定义算子的兼容代码、
                改名工具的对照示例、讲这条规则本身的文字。check_all 的 legacy-name 一项按它判(有一处就失败);docs 只计数。
  mx-macro      非归档代码里的 MX_TOUT_T* / MX_AXI_DAT_WIDTH(现名 MATRIX_*;旧名只许出现在
                认旧名的兼容正则里,即同一行也写了 MATRIX_TOUT 的地方)
  doc-date      docs 文件名里的日期只能在末尾;记录类(交接/会话记录/板级验证/实验/候选改法/改进清单)
                必须带日期,长期类(设计/台账/总账/指南/索引/规范/操作与配置)不许带

例外(不查):第三方 src/core src/dcache src/icache bootloader、archive/、deprecated/、formal/board/data-*、
docs 下的快照目录、aivado_acc_flat*.v(三个平铺顶层共用一个 module 名)、__init__.py、build-os/_*.sh、
Lean 文件、tools/openocd 的配置。

退出码恒为 0(报告用);--strict 时有违规则退出 1。
"""
import argparse
import collections
import os
import re
import subprocess
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

SKIP_PREFIX = ("src/core/", "src/dcache/", "src/icache/", "bootloader/", "formal/board/data-")
SKIP_PART = ("/archive/", "/deprecated/")
DOC_SNAPSHOT_DIRS = ("docs/per-channel-pc-bringup-snapshot/", "docs/datreuse-rtl-fix/", "docs/rtl-cleanup/",
                     "docs/rtl-rename/", "docs/analysis-scripts/")
# legacy-live:这些目录是活代码,出现 yokatta 就报(归档目录、板上原始抓取照旧跳过,见 skipped)
LEGACY_STRICT = ("src/", "scripts/", "sdk/", "gui/", "agent/", "models/", "fpga/", "tb/", "build-os/", "tools/")
#   允许的例外:(文件或目录前缀, 正则)。一行里的 yokatta 全被这些正则盖住才算允许。
LEGACY_ALLOW = (
    ("", r"upstream yokatta_soc_tb(\.sv)?"),                     # 上游工程(原 RTL 工程)的 tb 文件名:出处,不是本仓库的名字
    ("gui/export_project.py", r"Yokatta_acc(_[A-Za-z0-9_<>*{}]*)?(\.v)?"),   # 认 B1 之前注册的自定义算子壳名(只认不新写)
    ("fpga/zcu102_mbv2/README.md", r"Yokatta_acc_<op>\.v"),       # 那份导出是 B1 之前做的,README 说的是它当时的样子
    ("scripts/rtl_rename.py", r"u_yokatta_acc"),                  # 改名工具文件头的对照示例(旧名 -> 新名)
    ("scripts/check_rtl_forks.py", r"Yokatta_acc_conv 那一对"),    # 讲一次历史上的漂移
    ("scripts/check_naming.py", r"yokatta[\w /]*"),               # 本规则自己
    ("scripts/check_all.py", r"yokatta(/qsoc)?"),                 # check_all 对本规则的说明
    ("scripts/README.md", r"yokatta(/qsoc)?"),                    # scripts/README 对本规则的说明
)
RTL_EXT = (".v", ".sv")
SCRIPT_EXT = (".py", ".sh", ".c", ".h", ".json", ".tcl")
NAME_RE = re.compile(r"^[a-z0-9]+(_[a-z0-9]+)*$")
DATE_RE = re.compile(r"\d{4}-\d{2}-\d{2}")
RECORD_KW = ("交接", "会话记录", "板级验证", "实验", "候选改法", "改进清单")
LONG_KW = ("设计", "台账", "总账", "指南", "索引", "规范", "操作与配置")
FILE_TOKEN = re.compile(r"^[\s/#*\-\"']*([\w./-]+\.(?:v|sv|vh|c|h|py|tcl|sh|json|S|ld|txt|md))\b")


def tracked():
    r = subprocess.run(["git", "-c", "core.quotepath=off", "ls-files", "-z"], cwd=ROOT,
                       capture_output=True, check=True)
    return [p for p in r.stdout.decode("utf-8").split("\0") if p]


def skipped(p):
    if p.startswith(SKIP_PREFIX) or any(s in "/" + p for s in SKIP_PART) or p.startswith(("archive/", "deprecated/")):
        return True
    if p.startswith(DOC_SNAPSHOT_DIRS):
        return True
    return False


def read(p):
    try:
        with open(os.path.join(ROOT, p), encoding="utf-8", errors="replace") as f:
            return f.read()
    except OSError:
        return ""


def strip_comments_v(src):
    src = re.sub(r"/\*.*?\*/", " ", src, flags=re.S)
    return re.sub(r"//[^\n]*", "", src)


def first_module(src):
    m = re.search(r"^\s*(?:module|macromodule)\s+(\w+)", strip_comments_v(src), flags=re.M)
    return m.group(1) if m else None


def header_line(p, src):
    """文件头注释的第一行(去掉 shebang、coding、include、timescale、空行)。没有头注释返回 None。"""
    lines = src.splitlines()
    i = 0
    while i < len(lines):
        s = lines[i].strip()
        if (not s or s.startswith("#!") or "coding" in s[:30] and s.startswith("#")
                or s.startswith(("`include", "`timescale", "#include", "`default_nettype"))
                or re.fullmatch(r"[/#*;\-=~_+\s]+", s)):          # 分隔线 //-------- 不算头注释
            i += 1
            continue
        break
    if i >= len(lines):
        return None
    s = lines[i].strip()
    if s.startswith(('"""', "'''")):
        body = s[3:].strip()
        if not body and i + 1 < len(lines):
            body = lines[i + 1].strip()
        return body
    if s.startswith(("//", "#", "/*", "--", "*", ";")):
        return s
    return None


def rel_display(p):
    return p


def main():
    try:                                               # 输出编码要先设:--help 在 parse_args 里就打印,晚了在 cp1252 的管道上会报 UnicodeEncodeError
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    except (AttributeError, ValueError):
        pass
    ap = argparse.ArgumentParser(description="命名规范自检(只报告)")
    ap.add_argument("-v", "--verbose", action="store_true")
    ap.add_argument("--rule")
    ap.add_argument("--base", help="「新代码」相对的提交(默认 HEAD 与 origin/main 的分叉点;没有 origin/main 就只报现存个数)")
    ap.add_argument("--strict", action="store_true")
    a = ap.parse_args()
    try:
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    except (AttributeError, ValueError):
        pass

    files = tracked()
    hits = collections.OrderedDict((k, []) for k in (
        "rtl-module", "rtl-dup", "tb-name", "script-name", "header", "legacy-name", "legacy-live", "mx-macro", "doc-date"))
    info = collections.Counter()

    rtl_by_name = collections.defaultdict(list)
    legacy_count = collections.Counter()
    for p in files:
        if skipped(p) or p.startswith("docs/"):
            continue
        base = os.path.basename(p)
        stem, ext = os.path.splitext(base)
        src = None

        if ext in RTL_EXT:
            src = read(p)
            mod = first_module(src)
            if p.startswith("src/"):
                rtl_by_name[base].append(p)
            if mod and not base.startswith("aivado_acc_flat") and mod != stem:
                hits["rtl-module"].append("%s: module %s" % (p, mod))
            #   tb 检查看全部 module(tb_tmr.v 那种先写一个被测小模块、再写 module tb 的,第一个 module 不是 tb)
            #   规则:文件里有 tb 开头的 module 时,文件名要是 tb_<x>.v,且其中一个 module 恰好叫 tb_<x>
            #   (同文件里的辅助小模块如 tb_dbg_dummy 不算违规)
            tbms = re.findall(r"^\s*module\s+(tb\w*)", strip_comments_v(src), flags=re.M)
            if tbms and (not stem.startswith("tb_") or stem not in tbms):
                hits["tb-name"].append("%s: module %s" % (p, ", ".join(tbms)))

        if ext in SCRIPT_EXT:
            exempt = (base == "__init__.py" or (p.startswith("build-os/") and base.startswith("_"))
                      or p.startswith("tools/openocd/"))
            if not exempt and not NAME_RE.match(stem):
                hits["script-name"].append(p)

        if ext in RTL_EXT + SCRIPT_EXT + (".vh",) and ext != ".json":
            src = src if src is not None else read(p)
            hl = header_line(p, src)
            if hl is None:
                info["header-none"] += 1
            else:
                m = FILE_TOKEN.match(hl)
                if m:
                    named = os.path.basename(m.group(1))
                    if named != base:
                        hits["header"].append("%s: 头注释写的是 %s" % (p, named))
                else:
                    info["header-noname"] += 1

        if ext in RTL_EXT + SCRIPT_EXT + (".vh", ".md", ".txt", ".S", ".ld"):
            src = src if src is not None else read(p)
            low = src.lower()
            n = low.count("yokatta") + low.count("qsoc")
            if n:
                legacy_count[p] = n
            if "yokatta" in low and p.startswith(LEGACY_STRICT):
                allow = [re.compile(rx, re.I) for pre, rx in LEGACY_ALLOW if p.startswith(pre)]
                for i, ln in enumerate(src.splitlines(), 1):
                    rest = ln
                    for rx in allow:
                        rest = rx.sub("", rest)
                    if "yokatta" in rest.lower():
                        hits["legacy-live"].append("%s:%d: %s" % (p, i, ln.strip()[:100]))
            if ext in RTL_EXT + (".vh", ".tcl", ".py", ".sh") and p != "scripts/check_naming.py":   # 本文件自己讲这条规则
                #   不算的:同一行里也写了 MATRIX_TOUT 的兼容写法(GUI 认旧导出树的正则)。
                for ln in src.splitlines():
                    mm = re.search(r"MX_TOUT_T\w*|MX_AXI_DAT_WIDTH", ln)
                    if mm and "MATRIX_TOUT" not in ln:
                        hits["mx-macro"].append("%s: %s" % (p, mm.group(0)))
                        break

    for base, ps in sorted(rtl_by_name.items()):
        if len(ps) > 1 and not base.startswith("aivado_acc_flat"):
            hits["rtl-dup"].append("%s: %s" % (base, ", ".join(ps)))

    # 新增行里的 yokatta / qsoc
    base_ref = a.base
    if not base_ref:
        #   默认 = 本分支与 origin/main 的分叉点:只看本分支自己加的行,不把 main 上别人的改动算进来
        r = subprocess.run(["git", "merge-base", "HEAD", "origin/main"], cwd=ROOT, capture_output=True, text=True)
        base_ref = r.stdout.strip()[:10] if r.returncode == 0 and r.stdout.strip() else None
    if base_ref:
        r = subprocess.run(["git", "-c", "core.quotepath=off", "diff", "-U0", base_ref, "--", "."], cwd=ROOT,
                           capture_output=True)
        #   按文件算净增:新增行里的个数 - 删掉行里的个数 > 0 才报(改一行注释、旧词原样留着不算新增)。
        def n_legacy(text):
            low = text.lower()
            return low.count("yokatta") + low.count("qsoc")
        cur, net, sample = None, collections.Counter(), {}
        for ln in r.stdout.decode("utf-8", errors="replace").splitlines():
            if ln.startswith("+++ "):
                cur = ln[6:] if ln.startswith("+++ b/") else None
            elif ln.startswith("--- "):
                continue
            elif ln[:1] in "+-" and cur and not skipped(cur) and not cur.startswith("docs/") and "check_naming" not in cur:
                k = n_legacy(ln[1:])
                if "yokatta/qsoc" in ln.lower():      # 讲这条规则本身的文字
                    k = 0
                if k:
                    net[cur] += k if ln[0] == "+" else -k
                    if ln[0] == "+":
                        sample.setdefault(cur, ln[1:].strip()[:100])
        for f, k in sorted(net.items()):
            if k > 0:
                hits["legacy-name"].append("%s: 净增 %d 处,例: %s" % (f, k, sample.get(f, "")))

    # docs 文件名
    for p in files:
        if not p.startswith("docs/") or p.startswith(DOC_SNAPSHOT_DIRS):
            continue
        base = os.path.basename(p)
        stem, ext = os.path.splitext(base)
        if ext not in (".md", ".txt"):
            continue
        dates = list(DATE_RE.finditer(stem))
        if dates and dates[-1].end() != len(stem):
            hits["doc-date"].append("%s: 日期不在末尾" % p)
        is_rec = any(k in stem for k in RECORD_KW)
        is_long = (not is_rec) and any(k in stem for k in LONG_KW)
        if is_rec and not dates:
            hits["doc-date"].append("%s: 记录类文档没有日期" % p)
        if is_long and dates:
            hits["doc-date"].append("%s: 长期文档带了日期" % p)

    rules = [a.rule] if a.rule else list(hits)
    for k in rules:
        items = hits.get(k, [])
        print("== %-12s %d" % (k, len(items)))
        show = items if a.verbose else items[:15]
        for it in show:
            print("   " + it)
        if len(items) > len(show):
            print("   ...(另 %d 条,-v 全看)" % (len(items) - len(show)))
    print()
    print("摘要(只报告,不拦提交):")
    for k, items in hits.items():
        print("  %-12s %d" % (k, len(items)))
    print("  信息: 头注释第一行没写文件名 %d 个文件,没有头注释 %d 个文件" % (info["header-noname"], info["header-none"]))
    print("  信息: 现存 yokatta/qsoc 共 %d 处,分布在 %d 个文件(「新代码」基准: %s)" % (
        sum(legacy_count.values()), len(legacy_count), base_ref or "无"))
    #   --strict:有违规退出 1;和 --rule 一起用时只看那一条(check_all 的 legacy-name 就是 --rule legacy-live --strict)
    total = sum(len(hits.get(k, [])) for k in rules)
    return 1 if (a.strict and total) else 0


if __name__ == "__main__":
    sys.exit(main())
