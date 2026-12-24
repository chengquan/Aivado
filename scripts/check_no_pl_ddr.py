#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""check_no_pl_ddr.py —— PL DDR4 平台(只有 PL DDR4 的板级顶层 + 混合平台)2026-12-09 删了;别让它不声不响地回来。

    python scripts/check_no_pl_ddr.py          # 0 = 通过,1 = 有不对的
    python scripts/check_no_pl_ddr.py -v       # 另外列出被放过的行(带退役说明 / 白名单)

为什么要有这个:交付早就全在纯 PS 平台上(fpga/zcu102_psddr/build_*_pso*.tcl,zcu102_top_psonly),PL DDR4 那几套
  (fpga/zcu102_cnn/、混合平台 zcu102_top_psddr + axi_router3 + ddr4_0、导出器的 MEM=pl、GUI 的 mem_board、bigwt 脚本)
  2026-12-09 一起删了(tracker 26,记录 docs/rtl-cleanup/2026-12-09-pl-ddr-rm.md)。删干净之后最容易回来的方式是:
  从旧提交里抄一段构建脚本 / 一句文档 / 一个 GUI 选项,里面带着已经不存在的文件名,看着能用、一跑就断。

查什么:
  ① 跟踪的文本文件(历史记录除外,见 HISTORY)里不出现 PL DDR4 平台的标记(TOKENS:板级顶层 / 路由 / MIG IP / 约束 /
     删掉的入口脚本 / 目录 / MEM=pl / mem_board / bigwt)。同一行带退役说明(RETIRED_WORDS:删、以前、历史 ……)的放过 ——
     「以前有 X,2026-12-09 删了」这种话要留着给人看;整份文件放过的只有 ALLOW 里那几份,每份写了理由。
  ② 删掉的路径不在(DELETED_PATHS),仓库里没有名字带 bigwt 的文件。
  ③ fpga/zcu102_psddr/build_ps_common.tcl 只认 PLAT only(别的一律 exit 1);入口脚本 build_*_pso*.tcl 不设别的 PLAT。
  ④ 部署清单(models/deploy/*.json)的 bit 全是 fpga/zcu102_psddr/ 下的纯 PS bit(名字带 _pso),bit_build 指向纯 PS 入口。
  ⑤ 导出器 export() 没有 mem 参数,GUI 的 DRAM 节点没有 mem_board。
  ⑥ 反向对照:往样本里塞一个标记 / 一个混合分支 / 一份 PL 清单,上面几条都要报;带退役说明的那行要放过。
看不见什么:换了名字的 PL DDR4 顶层(比如新写一份不叫这些名字的 MIG 顶层)—— 那要靠评审。
"""
import io
import json
import os
import re
import subprocess
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SELF = "scripts/check_no_pl_ddr.py"

#   PL DDR4 平台的标记(正则)。改这张表要同时改记录 docs/rtl-cleanup/2026-12-09-pl-ddr-rm.md 的「守卫」一节。
TOKENS = [
    (r"zcu102_top_ddr\b", "只有 PL DDR4 的板级顶层"),
    (r"zcu102_top_psddr\b", "混合平台的板级顶层"),
    (r"axi_router3\b", "混合平台的三路地址路由"),
    (r"\bddr4_0\b", "PL DDR4 的 MIG IP"),
    (r"zcu102_stage2\.xdc", "PL DDR4 顶层的约束"),
    (r"soc100", "混合平台的入口脚本 / bit(*_soc100*)"),
    (r"\bMEM=pl\b", "导出器的 MEM=pl"),
    (r"\bmem_board\b", "GUI DRAM 节点的板级内存选项"),
    (r"build_llm_mx\.tcl|build_llm_t8\.tcl|build_deit_t8\.tcl", "混合平台的入口脚本"),
    (r"bigwt", "bigwt 脚本 / bit"),
    (r"fpga/zcu102_cnn\b|zcu102_cnn/", "PL DDR4 的 CNN 平台目录"),
    (r"build_stage2_ps\.tcl", "导出器以前从 PL 版派生的纯 PS 脚本"),
    (r"zcu102_linux\.bit", "只有 PL DDR4 的 Linux bit"),
    (r"build_stage2_ts\.tcl|run_stage2_ts\.sh|zcu102_ts\.bit", "PL DDR4 的 TinyStories 构建"),
]
#   同一行带这些词之一 = 在说「以前有 / 删了」,放过
RETIRED_WORDS = ("删", "退役", "以前", "历史", "旧提交", "已不存在", "不存在了", "搬到", "改成", "换成",
                 "removed", "deleted", "retired", "formerly", "history", "historical", "used to", "old commit", "no longer")
#   历史记录:写的是当时的事实,不改(路径前缀 / 文件)
HISTORY = ("docs/archive/", "docs/rtl-cleanup/", "docs/rtl-rename/", "formal/board/data-",
           "docs/性能优化与问题定位-台账.md", "docs/踩坑总账-开发教训汇总.md", "docs/改进清单-2026-12-01.md",
           "formal/Lean形式化-台账.md", "docs/datreuse-rtl-fix/", "docs/per-channel-pc-bringup-snapshot/", "CHANGELOG")
#   文件开头 40 行里写了这个标记的 = 自己声明是历史记录(写于 PL DDR4 平台还在的时候,bit / 脚本名照当时的写),整份放过。
#     标记那一行要说清楚现在去哪看,例:
#     > 历史记录(PL-DDR-HISTORY):本文写于 PL DDR4 平台还在的时候,里面的 bit / 脚本名照当时的写;2026-12-09 起只有纯 PS 平台,
#     >   见 docs/rtl-cleanup/2026-12-09-pl-ddr-rm.md。
HISTORY_MARK = "PL-DDR-HISTORY"
#   整份放过的文件(每份写理由)
ALLOW = {
    SELF: "本守卫自己的标记表",
    "scripts/check_export_hp_ports.py": "它的第 ④ 节就是「MEM=pl / mem_board / ddr4_0 都没了」的检查,样本里要写这些名字",
    ".gitignore": "忽略规则:老工作区留下的生成物目录名(删了反而会让旧生成物进 git status)",
    "models/verify_hwcost.py": "FULL 表是 2026-09 在 PL DDR4 平台上量的资源数(校准锚点,纯 PS 平台上重量之前不改;记录里写了)",
    "scripts/netlist_sig_baseline/README.md": "基线是对旧提交做的(git archive <旧提交> … fpga/zcu102_cnn),命令照当时写",
}
DELETED_PATHS = [
    "fpga/zcu102_cnn",
    "fpga/zcu102/rtl/zcu102_top_ddr.v",
    "fpga/zcu102/constrs/zcu102_stage2.xdc",
    "fpga/zcu102/scripts/run_stage2.sh",
    "fpga/zcu102/scripts/gen_ips.sh",
    "fpga/zcu102/scripts/tinystories",
    "fpga/zcu102_psddr/fpga_rtl/zcu102_top_psddr.v",
    "fpga/zcu102_psddr/fpga_rtl/axi_router3.v",
    "fpga/zcu102_psddr/zcu102_stage2.xdc",
    "fpga/zcu102_psddr/ip_repo/ddr4_0",
    "fpga/zcu102_psddr/build_llm_soc100_clean.tcl",
    "fpga/zcu102_psddr/build_gpt2_soc100.tcl",
    "fpga/zcu102_psddr/build_deit_soc100_clean.tcl",
    "fpga/zcu102_psddr/build_llm_mx.tcl",
    "fpga/zcu102_psddr/build_llm_t8.tcl",
    "fpga/zcu102_psddr/build_deit_t8.tcl",
]
TEXT_EXT = (".py", ".tcl", ".sh", ".ps1", ".md", ".v", ".vh", ".sv", ".c", ".h", ".S", ".ld", ".json", ".txt", ".xdc",
            ".cfg", ".tmpl", ".lean", ".yml", ".yaml", ".toml", ".ini", ".f", ".mk", ".bat", ".tex", ".csv", "")
BAD = []


def bad(msg):
    BAD.append(msg)
    print("  ★错 " + msg)


def ok(msg):
    print("  ok   " + msg)


def is_history(path):
    return any(path.startswith(h) or ("/" + h) in path for h in HISTORY) or "/archive/" in path


def scan_text(path, text):
    """一份文件里没被放过的标记:[(行号, 标记说明, 行)];被放过的:[(行号, 行)]。"""
    hits, passed = [], []
    for i, ln in enumerate(text.splitlines(), 1):
        for pat, why in TOKENS:
            if re.search(pat, ln):
                if any(w in ln for w in RETIRED_WORDS):
                    passed.append((i, ln))
                else:
                    hits.append((i, why, ln))
                break
    return hits, passed


def declares_history(text):
    """文件开头 40 行里有 HISTORY_MARK。"""
    return HISTORY_MARK in "\n".join(text.splitlines()[:40])


def tracked_files():
    out = subprocess.run(["git", "-c", "core.quotepath=off", "ls-files", "-z"], cwd=ROOT, capture_output=True).stdout
    return [p for p in out.decode("utf-8").split("\0") if p]


def check_build_ps_common(text):
    """build_ps_common.tcl 只认 PLAT only:有 `if {$PLAT ne "only"} {... exit 1 }`,没有 psddr / mixed 分支。"""
    probs = []
    if not re.search(r'if \{\$PLAT ne "only"\} \{[^}]*exit 1', text):
        probs.append("没有「PLAT 不是 only 就 exit 1」那一行")
    for pat in (r'\$PLAT eq "(?!only)', r"zcu102_top_psddr", r"axi_router3", r"ddr4_0", r"fpga_rtl\b(?!_psonly)"):
        if re.search(pat, text):
            probs.append("还有 %s" % pat)
    return probs


def check_manifest(d):
    """一份部署清单的 bit / bit_build 是不是纯 PS 平台的;返回问题列表。"""
    probs = []
    bit = d.get("bit")
    if bit and not re.fullmatch(r"fpga/zcu102_psddr/zcu102_\w+_pso\w*\.bit|fpga/zcu102_psddr/zcu102_cnn_pso_\w+\.bit", bit):
        probs.append("bit = %s 不是纯 PS 平台的(fpga/zcu102_psddr/zcu102_*_pso*.bit)" % bit)
    bb = d.get("bit_build") or ""
    if bb and not (re.search(r"build_\w*pso\w*\.tcl", bb) or re.search(r"run_cnn_ps\.ps1 -Cfg \w+( -Plat only)?", bb)):
        probs.append("bit_build 不指向纯 PS 入口(build_*_pso*.tcl / run_cnn_ps.ps1):%s" % bb[:80])
    return probs


def main():
    verbose = "-v" in sys.argv[1:]
    files = tracked_files()

    print("--- ① 跟踪的文本文件里没有 PL DDR4 平台的标记(历史记录 %d 类、白名单 %d 份除外;带退役说明的行放过)" % (len(HISTORY), len(ALLOW)))
    n_scan = n_pass = 0
    marked = []
    for p in files:
        if is_history(p) or p in ALLOW:
            continue
        ext = os.path.splitext(p)[1]
        if ext not in TEXT_EXT:
            continue
        fp = os.path.join(ROOT, p)
        if not os.path.isfile(fp):
            continue
        try:
            t = io.open(fp, encoding="utf-8").read()
        except (UnicodeDecodeError, OSError):
            continue
        n_scan += 1
        if declares_history(t):
            marked.append(p)
            continue
        hits, passed = scan_text(p, t)
        n_pass += len(passed)
        for i, why, ln in hits:
            bad("%s:%d:%s —— %s" % (p, i, why, ln.strip()[:150]))
        if verbose:
            for i, ln in passed:
                print("  放过 %s:%d: %s" % (p, i, ln.strip()[:150]))
    ok("扫了 %d 份文本文件;带退役说明放过的 %d 行;自己声明是历史记录(%s)的 %d 份" % (n_scan, n_pass, HISTORY_MARK, len(marked)))
    if verbose:
        for p in marked:
            print("  历史记录 %s" % p)

    print("--- ② 删掉的路径不在")
    gone = [d for d in DELETED_PATHS if os.path.exists(os.path.join(ROOT, d))]
    trk = [d for d in DELETED_PATHS if any(f == d or f.startswith(d + "/") for f in files)]
    if gone or trk:
        bad("这些 2026-12-09 删掉的路径又出现了:%s" % ", ".join(sorted(set(gone + trk))))
    else:
        ok("%d 个删掉的路径都不在(磁盘上、git 里)" % len(DELETED_PATHS))
    bw = [f for f in files if "bigwt" in os.path.basename(f)]
    (bad("名字带 bigwt 的文件:%s" % ", ".join(bw)) if bw else ok("没有名字带 bigwt 的文件"))

    print("--- ③ 构建入口只认纯 PS 平台")
    common = io.open(os.path.join(ROOT, "fpga", "zcu102_psddr", "build_ps_common.tcl"), encoding="utf-8").read()
    pr = check_build_ps_common(common)
    (bad("build_ps_common.tcl:" + ";".join(pr)) if pr else ok("build_ps_common.tcl:PLAT 只认 only,没有混合 / PL 分支"))
    n_ent = 0
    for f in files:
        if f.startswith("fpga/") and re.search(r"/build_\w+\.tcl$", f) and os.path.isfile(os.path.join(ROOT, f)):
            t = io.open(os.path.join(ROOT, f), encoding="utf-8", errors="replace").read()
            if "build_ps_common.tcl" not in t:
                continue
            n_ent += 1
            m = re.findall(r"^\s*set PLAT\s+(\S+)", t, re.M)
            if any(v != "only" for v in m):
                bad("%s 设了 PLAT %s" % (f, " / ".join(m)))
    ok("source build_ps_common.tcl 的入口脚本 %d 份,都不设别的 PLAT" % n_ent)

    print("--- ④ 部署清单都指向纯 PS bit")
    n_man = 0
    for f in sorted(files):
        if not (f.startswith("models/deploy/") and f.endswith(".json")):
            continue
        try:
            d = json.load(io.open(os.path.join(ROOT, f), encoding="utf-8"))
        except (ValueError, OSError):
            continue
        if not isinstance(d, dict) or "bit" not in d:
            continue
        n_man += 1
        for pmsg in check_manifest(d):
            bad("%s:%s" % (f, pmsg))
    ok("看了 %d 份带 bit 的清单" % n_man)

    print("--- ⑤ 导出器 / GUI 没有板级内存选项")
    sys.path.insert(0, os.path.join(ROOT, "gui"))
    sys.path.insert(0, os.path.join(ROOT, "models"))
    try:
        import inspect
        import export_project as ep
        sig = inspect.signature(ep.export).parameters
        (bad("export() 又有 mem 参数了") if "mem" in sig else ok("export() 没有 mem 参数"))
        (bad("export_project 又有 MEM_CHOICES 了") if hasattr(ep, "MEM_CHOICES") else ok("export_project 没有 MEM_CHOICES"))
    except Exception as e:      # noqa: BLE001  导不进来就是坏了,要报
        bad("import gui/export_project.py 失败:%r" % e)
    nodes = io.open(os.path.join(ROOT, "gui", "acc_nodes.py"), encoding="utf-8").read()
    (bad("gui/acc_nodes.py 又注册了 mem_board") if re.search(r"_add_hidden_prop\([^)]*\"mem_board\"", nodes)
     else ok("GUI DRAM 节点没有 mem_board"))

    print("--- ⑥ 反向对照")
    h, p = scan_text("x.md", "烧 zcu102_llm_soc100_clean.bit\n以前的 zcu102_llm_soc100_clean.bit 2026-12-09 删了\nplain line\n")
    (ok("样本:不带说明的那行报、带「以前 / 删了」的那行放过") if len(h) == 1 and h[0][0] == 1 and len(p) == 1
     else bad("扫描器对样本的判断不对:hits=%r passed=%r" % (h, p)))
    (ok("样本:开头声明 %s 的文件整份放过,标记在第 41 行以后不算" % HISTORY_MARK)
     if declares_history("# t\n> 历史记录(%s)\nddr4_0\n" % HISTORY_MARK) and not declares_history("x\n" * 40 + HISTORY_MARK)
     else bad("历史记录标记的判断不对"))
    h, _ = scan_text("x.v", "module top; ddr4_0 u_mig (); endmodule\n")
    (ok("样本:Verilog 里例化 ddr4_0 → 报") if h else bad("扫描器没认出 ddr4_0 的例化"))
    h, _ = scan_text("x.py", 'ap.add_argument("--mem", choices=["ps"]); n.create_property("mem_board", "ps")\n')
    (ok("样本:mem_board → 报") if h else bad("扫描器没认出 mem_board"))
    mixed = common.replace('if {$PLAT ne "only"}', 'if {$PLAT eq "psddr"} { read_verilog fpga_rtl/axi_router3.v }\nif {0}')
    (ok("样本:build_ps_common 加回混合分支 → 报") if check_build_ps_common(mixed) else bad("没认出 build_ps_common 里的混合分支"))
    (ok("样本:清单指向 fpga/zcu102_cnn 的 bit → 报")
     if check_manifest({"bit": "fpga/zcu102_cnn/zcu102_cnn_from_src.bit", "bit_build": "cd fpga/zcu102_cnn && vivado -source build_cnn.tcl"})
     else bad("没认出指向 PL 平台的清单"))
    (ok("样本:纯 PS 清单 → 不报")
     if not check_manifest({"bit": "fpga/zcu102_psddr/zcu102_llm_pso.bit", "bit_build": "cd fpga/zcu102_psddr && vivado -mode batch -source build_llm_pso.tcl"})
     else bad("纯 PS 清单被误报"))

    print("")
    print("FAIL:%d 条不对" % len(BAD) if BAD else "PASS")
    return 1 if BAD else 0


if __name__ == "__main__":
    import aivado_io
    aivado_io.usage_if_help(__doc__, __file__)   # -h / --help:只印用法,不开跑
    sys.stdout.reconfigure(encoding="utf-8")
    sys.exit(main())
