#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""check_rtl_macro_includes.py —— 守卫:src/operator 下每个 RTL 文件用到的宏,都要能在它自己 include 的头里找到定义。

    python scripts/check_rtl_macro_includes.py          # 全查,有违规则退出 1
    python scripts/check_rtl_macro_includes.py --list   # 另把每个文件的 include 闭包打出来

为什么有这个(台账第 2 节、B3):
  Verilator / Vivado 把一次编译的全部文件当一个编译单元,`define 会跨文件延续。一个文件用了某个宏、自己却不 include
  定义它的头,能不能编过、编出来是什么宽度,就取决于「排在它前面的文件里有没有人 include 过那个头」。
  平铺顶层 aivado_acc_flat*.v 就是这样:它按 EL_TOUT_T16 / MATRIX_TOUT_T16 定 Elem / Matrix 两个 M_AXI 口的位宽,
  而只给全局 TOUT_T16 时这两个标志是 ELEM_defines / MATRIX_defines 推出来的。WSL ext4 上 find 的顺序把顶层排到了
  前面,口按 128 位接、核内 256 位,regress_all 7 个台卡死。修法是让顶层 include 只含档位标志的 common/acc_tier_flags.vh。

判据(两条,对每个 .v / .sv,不查 .vh 自己):
  ① 文件里出现的每个 `宏(包括 `ifdef / `ifndef / `elsif 测的)只要在本树的某个头或 .v 里有 `define,
     就必须在「本文件 + 它 include 的头(递归)」里有 `define。只在命令行上给的宏(TOUT_T16、DRAM_WIDE …)不查。
  ② 推导出来的档位标志:EL_TOUT_T* / MATRIX_TOUT_T* 要求闭包里有 acc_tier_flags.vh;CI8_TOUT_T* / CI8_TIN_T*
     要求 CONV_defines.vh;CV_TOUT_T* / CV_TIN_T* 要求 CONV_defines.vh。
     ①只按名字看,看不出「这个头里的定义是带条件的」—— 例如 TOP_defines.vh 里有 `define MATRIX_TOUT_T16,
     但只在给了旧名(MATRIX_TOUT_T16 的旧拼法)时才定义,只给全局 TOUT_T16 时推导它的是 acc_tier_flags.vh。②补上这一类。

它不管的(如实写在这里):
  同名的取值宏在几个算子头里各有一份(`Tout、`base_Tin、`AXI_DAT_WIDTH …),算子头带 include guard、TOP_defines 不带,
  所以一个文件看到的值仍然取决于「最后生效的是哪个头」—— 名字在闭包里、值却可能来自别的头。
  这一类要靠宏改名(各算子用自己的前缀,路线 B4 / B6)才能根除,本守卫不查;现状见 TOP_defines.vh 文件头的 ⚠。

负对照(实跑):删掉 aivado_acc_flat.v 里的 `include "acc_tier_flags.vh" -> FAIL(②,报 EL_TOUT_T* / MATRIX_TOUT_T*);
  删掉 softmax_get_exp.v 的 `include "MATRIX_defines.vh" -> FAIL(①,报 7 个宏)。都恢复后 PASS。
"""
import collections
import os
import re
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
ACC = os.path.join(ROOT, "src", "operator")
SKIP_DIRS = ("/tb", "/sim", "/build", "__pycache__")
DIRECTIVES = set("include define undef undefineall ifdef ifndef else elsif endif timescale default_nettype resetall "
                 "celldefine endcelldefine line pragma begin_keywords end_keywords nounconnected_drive "
                 "unconnected_drive __FILE__ __LINE__".split())
DERIVED = [  # (档位标志的正则, 推导它的头)
    (re.compile(r"^(EL|MATRIX)_TOUT_T\d+$"), "acc_tier_flags.vh"),
    (re.compile(r"^CI8_(TOUT|TIN)_T\d+$"), "CONV_defines.vh"),
    (re.compile(r"^CV_(TOUT|TIN)_T\d+$"), "CONV_defines.vh"),
]


def strip_comments(t):
    t = re.sub(r"/\*.*?\*/", "", t, flags=re.S)
    return re.sub(r"//[^\n]*", "", t)


def scan():
    files = []
    for dp, dn, fn in os.walk(ACC):
        d = dp.replace("\\", "/")
        if any(s in d for s in SKIP_DIRS):
            continue
        files += [os.path.join(dp, f) for f in fn if f.endswith((".v", ".sv", ".vh"))]
    byname = collections.defaultdict(list)
    info = {}
    for f in files:
        byname[os.path.basename(f)].append(f)
        t = strip_comments(open(f, encoding="utf-8", errors="replace").read())
        info[f] = (re.findall(r'`include\s+"([^"]+)"', t),
                   set(re.findall(r"`define\s+(\w+)", t)),
                   set(m for m in re.findall(r"`(\w+)", t) if m not in DIRECTIVES)
                   | set(re.findall(r"`(?:ifdef|ifndef|elsif)\s+(\w+)", t)))
    return files, byname, info


def closure(f, byname, info):
    """-> (定义的宏, 闭包里的头文件名)"""
    defs, heads, todo, seen = set(), set(), [f], set()
    while todo:
        g = todo.pop()
        if g in seen:
            continue
        seen.add(g)
        inc, d, _ = info[g]
        defs |= d
        for i in inc:
            b = os.path.basename(i)
            heads.add(b)
            todo += byname.get(b, [])
    return defs, heads


def main():
    try:
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    except AttributeError:
        pass
    files, byname, info = scan()
    alldefs = collections.defaultdict(set)
    for f, (_, d, _) in info.items():
        for m in d:
            alldefs[m].add(os.path.basename(f))
    bad = 0
    n = 0
    for f in sorted(files):
        if f.endswith(".vh"):
            continue
        n += 1
        rel = os.path.relpath(f, ROOT).replace("\\", "/")
        defs, heads = closure(f, byname, info)
        used = info[f][2]
        miss1 = sorted(m for m in used if m in alldefs and m not in defs)
        miss2 = []
        for m in sorted(used):
            for rx, h in DERIVED:
                if rx.match(m) and h not in heads and os.path.basename(f) != h:
                    miss2.append("%s(要 %s)" % (m, h))
        if "--list" in sys.argv:
            print("  %s: %s" % (rel, ", ".join(sorted(heads)) or "(不 include)"))
        if miss1 or miss2:
            bad += 1
            print("  ★FAIL %s" % rel)
            if miss1:
                print("        ① 用了、闭包里没有定义:%s  (定义在 %s)"
                      % (" ".join(miss1), ", ".join(sorted({h for m in miss1 for h in alldefs[m]}))))
            if miss2:
                print("        ② 推导出来的档位标志,闭包里缺推导它的头:%s" % " ".join(miss2))
    if bad:
        print("FAIL: %d / %d 个 RTL 文件用了自己没 include 的宏(编译顺序会改变它们看到的定义)" % (bad, n))
        return 1
    print("PASS: %d 个 RTL 文件,用到的宏都在自己 include 的头里有定义" % n)
    return 0


if __name__ == "__main__":
    import aivado_io
    aivado_io.usage_if_help(__doc__, __file__)   # -h / --help:只印用法,不开跑
    sys.exit(main())
