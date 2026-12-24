#!/usr/bin/env python3
# check_portable_paths.py -- guard: every script a user is told to run must work from any clone location.
#
# Why this exists: the repo promises "clone and reproduce", so every script a user is pointed at
# must work outside the development machine. Typical breakage: loaders pointing at the dev checkout
# (C:/Projects/ruichen/Aivado/...) or at a directory outside the repo (C:/qsoc_fpga/...) for the
# FSBL and psu_init.tcl although the repo tracks identical copies, or a manifest naming a loader
# that only exists outside the repo. None of this shows up on the machine that wrote the scripts,
# which is why it needs a mechanical check.
#
# What is checked, starting from the user-facing entry points (deploy manifests, REPRODUCE.md,
# README.md, the board-reproduction index) and following script -> script references:
#   (1) MISSING   a referenced script path (one containing '/') is not tracked in the repo
#   (2) HARDCODED a non-comment line names the dev checkout, C:/qsoc_fpga, or a fixed tool install dir
#   (3) ABSOLUTE-HOME a non-comment line spells out an absolute /home/<user>/ path instead of
#       $HOME or ~ -- checked across EVERY tracked script, not just the user-facing ones
#   (4) HARD-TRIPLE  a shell script invokes a RISC-V toolchain by a hardcoded target triple
#       instead of going through sdk/baremetal/riscv_env.sh -- also checked across every .sh
#
# Negative controls -- the repo's rule is that a guard without one is not a guard:
#   (2) put `CC=riscv64-unknown-elf-gcc` into fpga/genesys2/scripts/run_stage2.sh -> criterion (2)
#       alone does NOT fire: it matches dev *paths*, and a target triple is a tool *name*; that
#       class is covered by criterion (4) (踩坑总账 §9.37).
#   (3) put an absolute /home/<user>/ path into tools/wt_ecc/pack.py -> FAIL naming the line;
#       6/6 unit cases ($HOME, ~, ${VAR:-...} exempt; a second hardcoded path on the same line
#       as an os.environ.get() must still be caught -- otherwise the exemption is a blanket hole).
#   (4) 10/10 unit cases, plus the (2) control above fires.
#   coverage: drop a dev path into a newly-covered script (tb/regress_more.sh) -> FAIL naming it.
#   self: put a hardcoded home into THIS file -> must FAIL. It did not at first, because criterion
#       (3) excluded this file; the exclusion was redundant (comments are skipped anyway) and was
#       removed. **A criterion has to be inside its own jurisdiction.**
#
# usage:
#   python scripts/check_portable_paths.py          # user-facing scripts; exit 1 on any finding
#   python scripts/check_portable_paths.py --list   # also print which scripts were checked
#   python scripts/check_portable_paths.py --all    # also list every other tracked script (report only)
import os, re, subprocess, sys

#   导出工程里生成的路径(仓库里当然没有;真实覆盖在 check_flow_smoke 的第三步半,见下面用它的地方)
#   fpga/zcu102/scripts/program_ps.tcl、run_stage2.sh:导出器给 ZCU102 纯 PS 平台生成的(export_project._finish_stage2_ps_zcu102 /
#   _write_run_stage2_zcu102;主仓库那份 PL 版 run_stage2.sh 2026-12-09 删了),
#   真实覆盖在 check_flow_smoke 的 _check_stage2_defines ⑤(都在、顶层对、HP 口已按宏集开、run_stage2.sh 走纯 PS)。
#   入口文档(README 等)里写的也按这张表放过:导出工程的 README 照抄这些路径,它们只在导出目录里有。
GENERATED_IN_EXPORT = {"sim/verdict.sh", "fpga/zcu102/scripts/program_ps.tcl", "fpga/zcu102/scripts/run_stage2.sh"}


MUST_BE_ABSENT_LISTS = {"scripts/check_no_pl_ddr.py"}


def is_generated(ref):
    """ref 是导出工程里生成的路径(全路径,或它的尾巴,如 scripts/program_ps.tcl)。"""
    ref = ref.lstrip("./")
    return any(g == ref or g.endswith("/" + ref) for g in GENERATED_IN_EXPORT) and "/" in ref

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
#   入口不手工列 —— **每一份入库的 README.md / REPRODUCE*.md 都算入口**。
#     理由:README 本来就是"给人照着做的",手工清单会腐烂;这条规则自维护,新增 README 自动进覆盖。
#     下面这几份不叫 README,单独列:
#   REPRODUCE-TinyStories:**写在文档里的复现路径**(TinyStories-8M on Genesys2 / 它的 ZCU102 移植),
#     两棵脚本树里容易写死工具链三元组、WSL→Windows 的 Vivado 路径、烧 bit 那个 tcl 的开发机默认值。
#   build-os/README.md:自建 OS 镜像那条线(`make -C build-os image`)也是 README/REPRODUCE
#     指着的用户路径;它的 `_*.sh` 若把 `~/rvlinux` 写死,`make RVROOT=X` 就只有一半听话。
ENTRY_DOCS_EXTRA = ["docs/上板复现总索引.md",
              "docs/REPRODUCE-TinyStories.md", "build-os/README.md",
              #   这两份也在入口里,tb/ gui/ tools/ scripts/ models/ 也在 FOLLOW 里:
              #     操作指南和 docs/README 是日常最常照着敲的两份,仿真台、GUI、离线脚本
              #     这些**天天在用**的路径经由它们进入判据。
              "docs/Aivado-操作指南.md", "docs/README.md",
              #   agent/:板控助手的自检在 check_all 里,它的 README 示例也要被覆盖
              #     (示例里引用的 .tcl 必须在仓库里)。
              ]


def entry_docs(files):
    """入口文档 = 所有入库 README.md / REPRODUCE*.md + 上面那几份不叫 README 的。"""
    #   scripts/public_release/ 是生成公开版的工具:它的名单、改写表和 overlay/ 里的文档写的是公开版里的路径,不是本仓库的,不在这里查。
    auto = sorted(p for p in files
                  if (p.endswith("README.md") or os.path.basename(p).startswith("REPRODUCE"))
                  and not p.startswith("scripts/public_release/"))
    return sorted(set(auto) | {d for d in ENTRY_DOCS_EXTRA if d in files or os.path.exists(
        os.path.join(ROOT, d))})
SCRIPT_EXT = (".tcl", ".sh", ".ps1", ".py", ".bat")
BS = chr(92)
SEP = "[/" + BS + BS + "]+"
#   DEV_PATH 也认 `~/rvlinux`:只认 Windows 式开发机路径的话,写死的 `~/rvlinux/toolchain/...`
#     (Linux 侧的开发机布局,如 `sdk/linux/{build_install,mkdisk}.sh`)会一路绿灯 ——
#     别人照 README 跑只会得到「缺 Linux 工具链」。
#     ⚠ 不写成通用的 `~/...`:`sdk/baremetal/riscv_env.sh` 里 `~/opt/xpack-*/bin` 是**带 glob 的
#       搜索位置**(下面 hardcoded_lines 会先剥掉含 `*` 的词),把整个 `~/` 都判成违规会误报。
#       所以只列**已知的固定布局名**,以后遇到新的往这里加。
DEV_PATH = re.compile(
    "(?i)(C:" + SEP + "(Projects" + SEP + "ruichen|qsoc_fpga|AMDDesignTools|Xilinx)"
    "|/mnt/c/Projects/ruichen|/c/Projects/ruichen|/c/qsoc_fpga|/c/AMDDesignTools"
    "|~/rvlinux|" + BS + "$HOME/rvlinux)")
REF = re.compile(r"(?<![$\w{}/.-])[A-Za-z0-9_./-]*[A-Za-z0-9_-]\.(?:tcl|sh|ps1|py|bat)\b")
COMMENT = ("#", "//", "::", "rem ", "REM ")
# The 8-model ZCU102 flow lives here; script -> script references are followed only inside these.
#   `sdk/linux/` 也在里面:那条线(Linux 用户态 + 重建镜像)也是 REPRODUCE.md 写着的用户流程。
FOLLOW = ("fpga/zcu102_psddr/", "fpga/ooc/", "fpga/board/", "sdk/baremetal/",
          "sdk/linux/", "fpga/genesys2/scripts/", "fpga/zcu102/scripts/", "build-os/",
          "tb/", "gui/", "tools/", "scripts/", "models/", "agent/", "aivado.py")
#   可覆盖的两种写法都要认,否则会把"本来就留了后门"的行判成违规:
#     shell  `${VAR:-默认}`
#     python `os.environ.get("VAR", 默认)`  ← 缺了它,
#       `fpga/genesys2/scripts/isa28/board_ts_isa28.py` 的 `os.environ.get("TS_STAGE", ...)`
#       会被判成写死 —— 那行本来就是对的(同一行注释里还写着「TS_STAGE= 覆盖」)。
#       守卫误报的代价不只是烦:它会逼人把对的代码改坏,或者干脆把守卫关掉。
OVERRIDABLE = re.compile(
    r"\$\{\w+:-[^}]*\}"                       # ${VAR:-default}
    #   ⚠ 这里必须**连默认值一起吞掉**(`\([^)]*\)`),不能只吞到逗号:
    #     shell 的 `${VAR:-默认}` 把默认值包在花括号里,剥掉整个花括号时路径也一起走了;
    #     而 `os.environ.get("VAR", "C:/...")` 只剥到逗号的话,后面那截路径还留在行里,
    #     照样被判成写死 —— 不剥到右括号就会漏。
    #   ⚠ 另:判据是**按行**扫的,所以 `os.environ.get(` 和它的默认值得在同一行,
    #     跨行写法看不到 -> 会误报。
    r"|os\.environ\.get\([^)]*\)"            # os.environ.get("VAR", default)
)

#   判据(3)【写死的绝对家目录】—— 范围是**全仓库每个入库脚本**,不限于用户路径。
#   为什么单拎一条、而且范围比(2)大:`/home/<用户名>/...` 这种写法
#     **没有任何合法用法** —— 要指自己的家目录写 `$HOME`/`~` 就行,所以零误报风险,
#     可以放心全仓库查。而判据(2)那些开发机路径在「已废弃」脚本的注释里是合法说明,
#     只能限定在用户路径上,否则会把一堆存档脚本判成违规。
#   ⚠ 这条不只是「防别人的路径」:写死的是开发机**自己的**用户名也一样是死的,
#     因为换机器/换用户名/在 CI 里那个路径都不存在。是谁的不重要,写死才是问题。
#   这类脚本的典型样子:写死 `/home/<用户名>/opt/xpack-...` 或 `ROOT=/home/<用户名>/<仓库名>`;
#     自己复制一份 gcc 命令行的构建脚本还会漏掉 build_qwen.sh 的 `-fno-strict-aliasing` 和
#     vgg16 专用的 link_lowstack.ld(踩坑总账 §9.32),编出来的不是交付口径 ——
#     VGG 变体统一走 build_vgg_variants.sh。
#   ⚠ 本文件自己豁免:上面写的是 `/home/<别人>` 这种占位,`<` 不在字符类里,天然不命中。
ABS_HOME = re.compile(r"/home/(?!\$)[A-Za-z0-9_.-]+/")

#   判据(4)【写死的工具链三元组】。仓库里两套三元组并存,一台机器通常只装一套:
#     riscv64-unknown-elf-*(主流/发行版/nix)  vs  riscv-none-elf-*(xPack,~/opt 下)
#   脚本要经 `sdk/baremetal/riscv_env.sh` 找工具链(两套都认,$RV 前缀,RV= 可覆盖)。
#     直接写死一套三元组的脚本(包括 gui/export_project.py 生成、**每个导出工程都继承**的
#     run_stage2.sh)在只装另一套的机器上一句「缺裸机工具链」就退出 —— 看着像机器没装,
#     其实是脚本只认一半。
#
#   判据故意设计成**不需要豁免表**(豁免表会腐烂成永绿灯,§9.34):只认三元组出现在
#     【命令位或赋值位】—— 行首、`$(`/反引号/管道/`&&`/`;`/`&` 之后、或 `=` 右边紧跟。
#     于是这些**合法**写法天然不命中,一条豁免都不用写:
#       · 定位器自己的候选名列表(`for _t in riscv64-unknown-elf ...`)
#       · 带路径的调用(`"$_d/riscv-none-elf-gcc"`、`"$XROOT/bin/riscv-none-elf-gcc"`)
#         —— build_qwen.sh **故意钉死** xPack 14.2.0-3 就是这一类:交付固件的 md5 要可重现,
#         换编译器就会漂,所以它不该被"改成自动定位"(§9.36 那 9/9 就是钉死换来的)
#       · `${CC:-riscv64-unknown-elf-gcc}` 这种留了后门的(OVERRIDABLE 先剥掉)
#       · 安装提示里的**包名**(`sudo apt install -y gcc-riscv64-unknown-elf`,三元组在结尾)
#   ⚠ **盲区(写清楚,别让人高估它)**:只查 `.sh`。Python 里的写死形式是
#     `OBJCOPY = "riscv64-unknown-elf-objcopy"` —— 带引号,和定位器的候选名列表**长得一样**,
#     没有语义信息分不开。Python 侧靠约定:抄
#     `tools/isa28/isa28.py:_find_objcopy()` 或 `tb/tb_soc/flip_in_image.py:_readelf()` 的写法。
_TC_TOOLS = r"gcc|g\+\+|objcopy|objdump|size|readelf|nm|ld|gdb|strip|ar|addr2line|as"
HARD_TRIPLE = re.compile(
    r"(?:^|\$\(|`|\||&&|;|&|=)\s*"
    r"riscv(?:32|64)?-(?:unknown-elf|none-elf|elf|unknown-linux-gnu)-"
    r"(?:(?:" + _TC_TOOLS + r")\b|(?=\s|$))")


def tracked():
    out = subprocess.run(["git", "-c", "core.quotepath=false", "ls-files"], cwd=ROOT,
                         capture_output=True, text=True, encoding="utf-8").stdout
    return [p for p in out.splitlines() if p]


def read(rel):
    try:
        with open(os.path.join(ROOT, rel), encoding="utf-8", errors="replace") as f:
            return f.read()
    except OSError:
        return ""


def resolve(ref, base_dir, files, by_name):
    """Map a textual reference to tracked paths. Returns (paths, missing_explicit_path)."""
    ref = ref.lstrip("./")
    if "/" in ref:
        for cand in (ref, os.path.normpath(os.path.join(base_dir, ref)).replace(BS, "/")):
            if cand in files:
                return [cand], False
        hits = [p for p in files if p.endswith("/" + ref)]
        if hits:
            return hits, False
        #   散文里常写成 `fit_mvm.py/fit_softmax_layernorm.py`(并列两个脚本,不是一条路径),
        #     而 REF 的字符类含 `/`,会把它当成一个带目录的路径 -> 误报 MISSING。
        #     拆开逐个解:每一段都解得开就算解开了。(只对"每段都像文件名"的情况生效,
        #     真正的 `a/b.py` 路径解不开时仍照常报。)
        parts = [x for x in ref.split("/") if x]
        if len(parts) > 1 and all(x.endswith(SCRIPT_EXT) for x in parts):
            got, allok = [], True
            for x in parts:
                h, _ = resolve(x, base_dir, files, by_name)
                if h:
                    got += h
                else:
                    allok = False
            if allok:
                return got, False
        return hits, not hits
    same_dir = (base_dir + "/" + ref) if base_dir else ref
    if same_dir in files:
        return [same_dir], False
    return by_name.get(ref, []), False


def code_lines(text):
    return [l for l in text.splitlines() if not l.lstrip().startswith(COMMENT)]


def hardcoded_lines(text):
    for n, line in enumerate(text.splitlines(), 1):
        if line.lstrip().startswith(COMMENT):
            continue
        # ${VAR:-default} can be overridden; a glob (/c/Xilinx/*/bin/...) is a search, not a fixed path
        probe = re.sub(r"\S*\*\S*", "", OVERRIDABLE.sub("", line))
        if DEV_PATH.search(probe):
            yield n, line.strip()


def hard_triple_lines(text):
    """判据(4):非注释行里,三元组出现在命令位/赋值位(见 HARD_TRIPLE 上面的说明)。"""
    for n, line in enumerate(text.splitlines(), 1):
        if line.lstrip().startswith(COMMENT):
            continue
        probe = re.sub(r"\S*\*\S*", "", OVERRIDABLE.sub("", line))
        if HARD_TRIPLE.search(probe):
            yield n, line.strip()


def abs_home_lines(text):
    """判据(3):非注释行里出现别人的绝对家目录。`${VAR:-...}`/glob 同样先剥掉。"""
    for n, line in enumerate(text.splitlines(), 1):
        if line.lstrip().startswith(COMMENT):
            continue
        probe = re.sub(r"\S*\*\S*", "", OVERRIDABLE.sub("", line))
        if ABS_HOME.search(probe):
            yield n, line.strip()


def main():
    try:   # Windows 控制台默认 cp1252 / 936,打印中文或 ★ 会抛 UnicodeEncodeError
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    except (AttributeError, ValueError):
        pass
    files = set(tracked())
    by_name = {}
    for p in files:
        by_name.setdefault(os.path.basename(p), []).append(p)

    todo, missing = [], []
    for d in entry_docs(files) + sorted(p for p in files if p.startswith("models/deploy/") and p.endswith(".json")):
        for ref in sorted(set(REF.findall(read(d)))):
            paths, miss = resolve(ref, "", files, by_name)
            if miss and not is_generated(ref):
                missing.append((d, ref))
            todo += [q for q in paths if q.startswith(FOLLOW)]
    todo += [p for p in files if p.startswith("fpga/board/") and p.endswith(SCRIPT_EXT)]

    seen, order = set(), []
    while todo:
        p = todo.pop()
        if p in seen or not p.endswith(SCRIPT_EXT):
            continue
        if p.startswith("scripts/public_release/"):   # 生成公开版的工具:它列的是要拿掉的路径,不是它要调用的脚本
            seen.add(p)
            continue
        seen.add(p)
        order.append(p)
        text = "\n".join(code_lines(read(p)))
        for ref in set(REF.findall(text)):
            paths, miss = resolve(ref, os.path.dirname(p), files, by_name)
            #   另有两类跳过:`-/mnt/c/.../vivado.bat` 这种是 REF 正则从
            #     一条**命令行字符串**里抠出来的片段(前面粘着 `-mode` 的横杠、或带盘符),
            #     不是"仓库里该有的脚本";当成 MISSING 只会淹掉真的缺失。
            #     写死的绝对路径本来就由 HARDCODED 那条判据管。
            #   **生成到导出工程里**的路径。
            #     `sim/verdict.sh` 是 gui/export_project.py 每次导出时写出来的(三个 run_*.sh
            #     都 source 它),按仓库政策生成物不入库 -> 在这里永远 "not tracked"。
            #     ⚠ 这**不是**放行:它的真实覆盖在 `scripts/check_flow_smoke.py` 的第三步半
            #       —— 那里真跑一次 `aivado generate`,确认这个文件在、而且它的 14 种判据措辞
            #       全判对(负对照:把判据正则改成只认行首 FAIL -> 报出 6 种误判)。
            #     所以这张表只许放「生成物」,别拿它盖住真的缺文件。
            if is_generated(ref):
                continue
            #   scripts/check_no_pl_ddr.py 的 DELETED_PATHS 是「2026-12-09 删掉、必须不在」的路径表:它们不在才对
            #     (那个守卫自己查它们不在磁盘上、不在 git 里),这里不当缺文件报。
            if p in MUST_BE_ABSENT_LISTS:
                continue
            if (miss and not ref.startswith(("/", "-")) and ":" not in ref
                    and "..." not in ref):
                missing.append((p, ref))
            todo += [q for q in paths if q not in seen and q.startswith(FOLLOW)]

    bad = 0
    print("user-facing scripts checked: %d" % len(order))
    if "--list" in sys.argv:
        for p in sorted(order):
            print("  . " + p)
    #   公开发行版(docs/NOT-IN-RELEASE.txt)里不带的脚本:清单后半记着它们路径各级后缀的哈希。
    #   指向这些脚本的引用单独计数,不算缺失;内部仓库没有那个文件,判据不变。
    absent, n_absent = set(), 0
    lst = os.path.join(ROOT, "docs", "NOT-IN-RELEASE.txt")
    if os.path.isfile(lst):
        import hashlib
        absent = {l.strip() for l in open(lst, encoding="utf-8") if l.strip() and not l.startswith("#")}
    for src, ref in sorted(set(missing)):
        if absent and hashlib.sha256(ref.lstrip("./").encode("utf-8")).hexdigest()[:16] in absent:
            n_absent += 1
            continue
        print("  MISSING    %s -> %s (not tracked)" % (src, ref))
        bad += 1
    if n_absent:
        print("  references to scripts that are not part of this release: %d (docs/NOT-IN-RELEASE.txt)" % n_absent)
    #   守卫自己要豁免判据(2):它的**正则字面量**里就写着那些开发机路径 —— 那是判据本体,
    #     不是违规。(判据(3)/(4)天然不命中它,见各自说明。)
    myself = os.path.relpath(os.path.abspath(__file__), ROOT).replace(BS, "/")
    for p in sorted(order):
        if p == myself:
            continue
        hits = list(hardcoded_lines(read(p)))
        if hits:
            bad += 1
            print("  HARDCODED  %s" % p)
            for n, l in hits[:4]:
                print("      %4d: %s" % (n, l[:140]))
            if len(hits) > 4:
                print("      ... %d more" % (len(hits) - 4))

    #   判据(3):全仓库入库脚本(含上面没走到的存档/研究脚本)
    #   判据(3)**不**豁免本文件:它跳过注释,而本文件里那条 `<wsl-home>` 是注释
    #     (作为"本机 WSL 家目录就叫这个"的证据),所以本来就不会命中 —— 那条排除是多余的,
    #     却给守卫自己留了个盲点。往本文件塞一行真的写死家目录,
    #     居然不报。去掉排除后立刻报。**判据自己也得在判据管辖之内。**
    allscripts = sorted(p for p in files if p.endswith(SCRIPT_EXT))
    print("all tracked scripts scanned for hardcoded absolute home dirs: %d" % len(allscripts))
    for p in allscripts:
        hits = list(abs_home_lines(read(p)))
        if hits:
            bad += 1
            print("  ABSOLUTE-HOME  %s" % p)
            for n, l in hits[:4]:
                print("      %4d: %s" % (n, l[:140]))
            if len(hits) > 4:
                print("      ... %d more" % (len(hits) - 4))

    #   判据(4):全仓库 .sh
    shs = sorted(p for p in files if p.endswith(".sh"))
    print("all tracked shell scripts scanned for hardcoded toolchain triples: %d" % len(shs))
    for p in shs:
        hits = list(hard_triple_lines(read(p)))
        if hits:
            bad += 1
            print("  HARD-TRIPLE  %s" % p)
            for n, l in hits[:4]:
                print("      %4d: %s" % (n, l[:140]))
            if len(hits) > 4:
                print("      ... %d more" % (len(hits) - 4))
            print("      -> source sdk/baremetal/riscv_env.sh and use \"${RV}<tool>\"")

    if "--all" in sys.argv:
        rest = sorted(p for p in files if p.endswith(SCRIPT_EXT) and p not in seen and p != myself
                      and any(True for _ in hardcoded_lines(read(p))))
        print("\nother tracked scripts with dev-machine paths (not on the user path, report only): %d" % len(rest))
        for p in rest:
            print("  " + p)

    print("PASS" if bad == 0 else "FAIL: %d finding(s)" % bad)
    return 1 if bad else 0


if __name__ == "__main__":
    import aivado_io
    aivado_io.usage_if_help(__doc__, __file__)   # -h / --help:只印用法,不开跑
    sys.exit(main())
