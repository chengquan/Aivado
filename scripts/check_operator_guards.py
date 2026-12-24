#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""check_operator_guards.py —— 平铺顶层里【可选算子】必须**存在某种宏设置能把它裁掉**。

    python scripts/check_operator_guards.py       # 全查
    python scripts/check_operator_guards.py -v    # 每个例化都列出来

为什么要有这个:可选算子例化外面漏了守卫(例:`aivado_acc_flat_pc.v` 的 `dw_shell` 缺
  `ifndef DISABLE_DEPTHWISE`),每颗从这个顶层出的 bit 都强行带上它,裁不掉。后果不是"多占点面积"
  而是**时序崩**:VGG 的 64×32 配置 WNS 从 **+0.003 掉到 −1.385 ns**(32×32 那档有富余,看不出来)。
  这类漏配**综合能过、仿真也过**,只在"换一个更大的阵列档"时才炸 —— 正是最该机械化的一类。

判据:每个 `aivado_acc_flat*.v` 里例化的算子,除了**这个顶层存在的理由**(CORE,下面登记),
  其余每一个都必须被**某个编译期条件**包住 —— 两种写法都算:
    · opt-out:`` `ifndef DISABLE_<OP> ``(conv / convint8 / elem / matrix / depthwise 用这种)
    · opt-in :`` `ifdef <某宏> ``(`aivado_acc_flat.v` 的 pool 用这种:`ifdef ACC_TOP_5OP`,
      那个宏只有 `tb/tb_soc_pool/build.sh` 定义,所以 pool **默认就不进交付 bit**)
  只认 opt-out 会把 opt-in 的 pool 判成"裁不掉、必进 bit",连带让 `check_recipe_vs_deploy.py`
    报出**不存在**的不一致。「能不能裁」要看**有没有条件**,不能只认某一种写法。

  为什么要 CORE 这个例外:三个平铺顶层各有分工 —— transformer 那颗(`aivado_acc_flat.v`)就是为
  elem/matrix 而存在的,CNN 那颗(`_pc`)为 convint8+pool,融合那颗(`_fuse`)为 convdw+pool。
  要求它们把自己的核心算子也做成可裁,没有意义。CORE 登记的就是这个分工;**一个算子从 CORE
  里挪出来、或新加一个算子进某个顶层,就必须带条件**。

负对照:
  ① 把 `aivado_acc_flat_pc.v` 里 `dw_shell` 外面那圈 `` `ifndef DISABLE_DEPTHWISE `` 去掉
     -> FAIL 并指名,exit=1。
  ② 往 `gui/ops_builtin.json` 加一个本文件 OP_MACRO 不认识的算子(`NewThing_acc`)
     -> FAIL 并指名。**这一条防的是本检查自己的盲区**:模块名不在 OP_MACRO 里时,
     例化正则压根不匹配,它就会**一声不响地不检查那个算子** —— 等于当初那个 bug
     换个地方复发。所以先确认"认识全部算子",再去检查各顶层。
  ③ 把 `aivado_acc_flat.v` **第 473 行那处** `` `ifdef ACC_TOP_5OP ``(pool_shell 正上方)注掉
     -> pool_shell 变成无条件、且它不在该顶层的 CORE 里 -> FAIL 并指名,exit=1。
     ⚠ 这条第一次没跑对:那个宏在文件里出现 4 次(147/473/595/637),我按"替换第一处"改,
       结果注掉的是**别处**、判据照样 PASS。**负对照没红时,先确认自己真的把东西弄坏了** ——
       改按行号定位并当场打印 `scan_cond` 的结果确认,才逮到。

它看不见什么:
  - 只看**例化点有没有条件包住**,不验被裁掉之后的那条 `else` 分支把端口 tie-off 对不对
    (那要综合/仿真);也不验那个宏在**哪些 build 里真被定义**——那是
    `check_recipe_vs_deploy.py` 的第三条判据(算子集)在管;
  - 只看 `aivado_acc_flat*.v` 三个平铺顶层,不看 GUI 生成的其它顶层;
  - 不判断某个 bit 该不该开某个算子 —— 那是 `models/dse_to_build.py` 的事。
"""
import argparse
import glob
import io
import json
import os
import re
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

#   算子模块名 -> 它的裁剪宏。
#   这张表必须盖住 `gui/ops_builtin.json` 里的每个算子(src/README 写明那是内置算子定义的
#     **唯一真相源**)。下面 check_registry_covered() 会强制这一点 —— 否则新加一个算子时,
#     本检查的例化正则根本不认识它的模块名,于是**一声不响地不检查它**:
#     等于本检查要防的漏守卫问题换了个地方出现。
OP_MACRO = {
    "conv_shell":   "DISABLE_CONV",
    "conv_shell": "DISABLE_CONVINT8",
    "elem_group":     "DISABLE_ELEM",      # B4:elem 组 = elem + filter,共用一个 MCIF
    "matrix_group":   "DISABLE_MATRIX",    # B4:matrix 组 = ln + gemm + softmax + chpool,共用一个 MCIF
    "pool_shell":     "DISABLE_POOL",
    "dw_shell":       "DISABLE_DEPTHWISE",
    "convdw_shell":   "DISABLE_CONVDW",
    #   mx_shell 和 pool_shell 一样是 opt-in(`elsif ACC_MX_OP`,只有 build_llm_mx*.tcl 定义);写在这里是让例化正则认得它
    #     (否则 check_recipe_vs_deploy 的算子集判据看不见 MX 那颗 bit 里的 MX 算子)。
    "mx_shell":       "ACC_MX_OP",
    #   组里的成员算子(B4):每个成员有自己的窗口和裁剪宏,在组文件里检查(见 GROUPS)
    "elem_shell":     "DISABLE_ELEM",      # elem 组的核心成员,随整组裁
    "filter_shell":   "DISABLE_FILTER",
    "ln_shell":       "DISABLE_LN",
    "gemm_shell":     "DISABLE_GEMM",
    "softmax_shell":  "DISABLE_SOFTMAX",
    "chpool_shell":   "DISABLE_CHPOOL",
}

#   elem / matrix 是「组」:组文件里例化各成员算子,成员同样必须可裁(组本身的核心成员除外)。
GROUPS = [
    os.path.join("src", "operator", "group", "elem", "elem_group.v"),
    os.path.join("src", "operator", "group", "matrix", "matrix_group.v"),
]

#   每个平铺顶层"存在的理由"= 允许无守卫地常驻的算子。
#   改这张表 = 改设计意图,要写清为什么。
CORE = {
    #   aivado_acc_flat.v 的 pool_shell **不在** CORE 里:它包在 `ifdef ACC_TOP_5OP` 下(opt-in),
    #     本来就裁得掉 —— 而且默认就不进(那个宏只有 tb/tb_soc_pool/build.sh 定义)。
    "aivado_acc_flat.v":      {"elem_group", "matrix_group"},       # transformer 那颗
    "aivado_acc_flat_pc.v":   {"conv_shell", "pool_shell"},     # CNN(per-channel)那颗
    "aivado_acc_flat_fuse.v": {"convdw_shell", "pool_shell"},       # conv→dw 融合那颗
    "elem_group.v":           {"elem_shell"},                       # elem 组
    "matrix_group.v":         set(),                                # matrix 组:四个成员都可裁
}
CORE_WHY = {
    "aivado_acc_flat.v": "transformer bit 就是为 elem/matrix 而生;pool 在这颗里是 opt-in"
                         "(`ifdef ACC_TOP_5OP`,只有仿真台开),不需要豁免",
    "aivado_acc_flat_pc.v": "CNN bit 的理由就是 convint8(+pool)",
    "aivado_acc_flat_fuse.v": "这颗顶层的存在理由就是融合算子 ConvDW",
    "elem_group.v": "elem 组的存在理由就是 elem;要不要 elem 由顶层的 DISABLE_ELEM 整组裁",
    "matrix_group.v": "没有常驻成员:ln / gemm / softmax / chpool 各有 DISABLE_LN / _GEMM / _SOFTMAX / _CHPOOL",
}
#   ⚠ pool 没有 `DISABLE_POOL` 宏,但**这不等于裁不掉**:transformer 那颗用 opt-in
#     (`ifdef ACC_TOP_5OP`)—— 默认不进,比 opt-out 更干脆。CNN 的两颗里 pool 无条件例化,
#     但那两颗本来就需要 pool(在 CORE 里)。所以 OP_MACRO 里 pool_shell 那一行只是**占位**,
#     用来让 check_registry_covered() 认得这个模块名;没有哪个 tcl 会去定义它。


def check_registry_covered():
    """`gui/ops_builtin.json` 里的每个算子模块,OP_MACRO 都必须认识。返回问题列表。"""
    p = os.path.join(ROOT, "gui", "ops_builtin.json")
    if not os.path.exists(p):
        return ["找不到 gui/ops_builtin.json —— 无法确认本检查覆盖了全部算子"]
    reg = json.load(io.open(p, encoding="utf-8"))
    #   把个数打出来当真相源 —— `docs/Aivado-论文对齐.md` 第七节引用
    #     「gui/ops_builtin.json 注册 N 个算子」(`__doc__` 那个键不算算子,手数容易差一),
    #     check_claimed_numbers.py 拿这行去核。
    print("算子注册表:注册 %d 个算子(%s)"
          % (sum(1 for k in reg if not k.startswith("__")),
             ",".join(sorted(k for k in reg if not k.startswith("__")))))
    out = []
    for key, entry in reg.items():
        if key.startswith("__"):
            continue
        mod = (entry.get("gen") or {}).get("mod")
        if not mod:
            out.append("算子 %r 在 ops_builtin.json 里没有 gen.mod,无法定位它的例化" % key)
        elif mod not in OP_MACRO:
            out.append("算子 %r 的模块 %s 不在本文件 OP_MACRO 里 —— 它的例化不会被检查。"
                       "补一条 %s -> DISABLE_<宏>" % (key, mod, mod))
    return out


def scan(path):
    """返回 [(行号, 算子名, [活跃的 DISABLE_* ifndef 守卫])]。**向后兼容的旧接口。**

    ★新代码请用 scan_cond():它返回**全部**活跃条件 [(kind, macro), ...],kind ∈ ifdef/ifndef。
      只看 `ifndef DISABLE_*` 会漏掉 **opt-in** 形式的条件:例如
      `aivado_acc_flat.v` 里 pool_shell 包在 `` `ifdef ACC_TOP_5OP `` 下(默认不要、要才开),
      而那个宏只有仿真台定义、所有 build tcl 都没有 → pool **不进任何交付 bit**;
      本接口却把它当成"无守卫、必进 bit"。
    """
    lines = io.open(path, encoding="utf-8", errors="replace").read().split("\n")
    inst = re.compile(r"^\s*(" + "|".join(sorted(OP_MACRO, key=len, reverse=True)) + r")\s")
    out, stack = [], []
    for i, l in enumerate(lines, 1):
        s = l.strip()
        m = re.match(r"`(ifndef|ifdef)\s+(\w+)", s)
        if m:
            stack.append((m.group(1), m.group(2)))
            continue
        if s.startswith("`endif"):
            if stack:
                stack.pop()
            continue
        if s.startswith("`else"):
            if stack:                     # `else 把当前条件取反
                k, n = stack[-1]
                stack[-1] = ("ifdef" if k == "ifndef" else "ifndef", n)
            continue
        mi = inst.match(l)
        if mi:
            out.append((i, mi.group(1),
                        [n for k, n in stack if k == "ifndef" and n.startswith("DISABLE_")]))
    return out


def scan_cond(path):
    """返回 [(行号, 算子名, [(kind, macro), ...])] —— **全部**活跃条件,kind ∈ 'ifdef'/'ifndef'。"""
    lines = io.open(path, encoding="utf-8", errors="replace").read().split("\n")
    inst = re.compile(r"^\s*(" + "|".join(sorted(OP_MACRO, key=len, reverse=True)) + r")\s")
    #   栈里每层是一条 `ifdef 链:negs = 前面各分支条件的否定,cur = 当前分支的条件(`else 之后为 None)。
    #     认 `elsif:否则 `ifdef ACC_TOP_5OP … `elsif ACC_MX_OP 里的 mx_shell 会被当成在 ACC_TOP_5OP 下。
    neg = lambda c: ("ifdef" if c[0] == "ifndef" else "ifndef", c[1])
    out, stack = [], []
    for i, l in enumerate(lines, 1):
        s_ = l.strip()
        m = re.match(r"`(ifndef|ifdef)\s+(\w+)", s_)
        if m:
            stack.append({"negs": [], "cur": (m.group(1), m.group(2))})
            continue
        if s_.startswith("`endif"):
            if stack:
                stack.pop()
            continue
        m = re.match(r"`elsif\s+(\w+)", s_)
        if m:
            if stack and stack[-1]["cur"]:
                stack[-1]["negs"].append(neg(stack[-1]["cur"]))
                stack[-1]["cur"] = ("ifdef", m.group(1))
            continue
        if s_.startswith("`else"):
            if stack and stack[-1]["cur"]:
                stack[-1]["negs"].append(neg(stack[-1]["cur"]))
                stack[-1]["cur"] = None
            continue
        mi = inst.match(l)
        if mi:
            out.append((i, mi.group(1),
                        [c for f in stack for c in f["negs"] + ([f["cur"]] if f["cur"] else [])]))
    return out


def cond_active(conds, defines):
    """给定 define 集合,这处例化到底编不编进去。"""
    for kind, mac in conds:
        if kind == "ifndef" and mac in defines:
            return False
        if kind == "ifdef" and mac not in defines:
            return False
    return True


def removable(conds):
    """这处例化**存在某种宏设置能把它裁掉**吗(= 至少有一个条件能翻成假)。"""
    return len(conds) > 0


def main():
    try:                                               # 输出编码要先设:--help 在 parse_args 里就打印,晚了在 cp1252 的管道上会报 UnicodeEncodeError
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    except (AttributeError, ValueError):
        pass
    ap = argparse.ArgumentParser(description="平铺顶层里可选算子必须可裁")
    ap.add_argument("-v", "--verbose", action="store_true")
    a = ap.parse_args()
    try:
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    except (AttributeError, ValueError):
        pass
    os.chdir(ROOT)

    tops = sorted(glob.glob(os.path.join("src", "operator", "top", "aivado_acc_flat*.v")))
    if not tops:
        print("★找不到 src/operator/top/aivado_acc_flat*.v —— 本检查会变成空转,先修这里。")
        return 1
    for g in GROUPS:
        if not os.path.exists(g):
            print("★找不到 %s —— 组成员的裁剪守卫没法检查,先修这里。" % g)
            return 1
    tops += GROUPS
    bad, n = [], 0
    #   先确认"本检查认识全部算子",再去检查各顶层 —— 否则可能是在假检查
    for why in check_registry_covered():
        bad.append(("gui/ops_builtin.json", "-", why))
    core_hit = {}          # 顶层 -> 本次真正靠 CORE 放过的算子(用来揪陈旧条目)
    seen_tops = set()
    for t in tops:
        base = os.path.basename(t)
        seen_tops.add(base)
        core = CORE.get(base)
        if core is None:
            bad.append((base, "-", "这个平铺顶层没在本文件 CORE 里登记 —— 新增顶层要补一条并写明理由"))
            continue
        print("=== %s   核心算子(允许常驻)= %s" % (base, ",".join(sorted(core))))
        print("      理由:%s" % CORE_WHY.get(base, "(未写)"))
        for line, op, conds in scan_cond(t):
            n += 1
            #   判据 = 这处例化**存在某种宏设置能裁掉它**(任意 ifdef/ifndef 条件都算),
            #     或者它是本顶层的核心算子。只认 `ifndef DISABLE_*` 是错的:
            #     opt-in 形式(`ifdef ACC_TOP_5OP`)一样能裁,而且更干脆 —— 默认就不进。
            #   只在 CORE **真的起了作用**时才记命中:算子自己已经有 ifdef 守卫的话,
            #     CORE 那条登记现在没用、以后却会替真问题遮掩(有人拆掉守卫时它会放过)。
            if op in core and not removable(conds):
                core_hit.setdefault(base, set()).add(op)
            ok = (op in core) or removable(conds)
            if not ok:
                bad.append((base, op, "第 %d 行**没有任何条件**包住,且不在核心算子里 "
                                      "-> 这颗顶层出的 bit 一定带着它,裁不掉" % line))
            if a.verbose or not ok:
                cs = ",".join("%s %s" % (k, m) for k, m in conds) or "无条件"
                print("   %-4s %4d  %-18s %s%s"
                      % ("OK" if ok else "★错", line, op, cs,
                         "  (核心算子)" if op in core else ""))
    #   CORE 表自己校验陈旧条目(§9.34:死条目 = 永绿灯)。
    #     两种陈旧:① 登记了一个已经不存在的顶层文件;② 顶层在,但那个算子这一轮
    #     **一次也没靠 CORE 被放过**(它已经不在这颗顶层里,或者已经加上了 ifdef 守卫)。
    #     留着它的代价很具体:以后谁把一个无守卫的算子塞进这颗顶层、名字正好在这张表里,
    #     本检查会放过 —— 那就是文件头说的漏守卫导致 VGG 64×32 的 WNS
    #     从 +0.003 掉到 −1.385 ns 的那一类问题。
    for base, ops in sorted(CORE.items()):
        if base not in seen_tops:
            bad.append((base, "-", "CORE 里登记了这个顶层,但仓库里**找不到它** -> 删掉这条登记"))
            continue
        dead = sorted(ops - core_hit.get(base, set()))
        for op in dead:
            bad.append((base, op, "CORE 里登记它可以常驻,但这一轮它**一次也没靠 CORE 被放过**"
                                  "(已不在这颗顶层里,或已经有 ifdef 守卫了)-> 删掉这条登记,"
                                  "否则它会替以后真正无守卫的同名算子遮掩"))

    print("\n扫了 %d 个算子例化,%d 处有问题" % (n, len(bad)))
    if bad:
        print("★细节:")
        for f, op, why in bad:
            print("    %-26s %-18s %s" % (f, op, why))
        print("  -> 加 `ifndef DISABLE_<OP>` … `else`(端口 tie-off)… `endif`;"
              "若它确实该常驻,把它加进 CORE 并写明理由。")
        print("FAIL")
        return 1
    print("PASS")
    return 0


if __name__ == "__main__":
    sys.exit(main())
