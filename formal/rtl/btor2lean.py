#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""btor2lean.py —— 把 yosys `write_btor` 写出的 BTOR2 网表翻成 Lean 定义(信任基的一部分)。

    python formal/rtl/btor2lean.py <in.btor> <out.lean> <Lean 命名空间> [--header 文本]

只做逐行翻译,不做任何化简:每个 BTOR2 节点翻成 formal/AivadoFormal/Rtl/BtorSem.lean 里的同名函数。
输出:
  structure In   —— 每个 `input` 一个字段(BitVec w);
  structure St   —— 每个 `state` 一个字段(寄存器);
  def <名>       —— 每个有名字的线(yosys 用 `uext w x 0 名字` 给线起名)一个定义 (s : St) (i : In) → BitVec w,
                    没有名字的中间节点就地展开在用到它的式子里;
  def next_<寄存器>、def step   —— 每个 `next` 一个定义;step = 所有寄存器同时换成 next(一拍);
  structure Out、def out        —— 每个 `output` 一个字段。
支持的 BTOR2 子集:sort bitvec、input、state、next、output、const / constd / consth / zero / one / ones、
  not and or xor nand nor xnor implies iff add sub mul neg inc dec eq neq ult ulte ugt ugte
  redor redand redxor ite slice concat uext sext sll srl。遇到别的(数组、init、bad、constraint、有符号比较……)直接报错退出。
每个节点的位宽都按 BTOR2 的规则查一遍(两个操作数同宽、slice 宽 = hi − lo + 1、concat 宽 = 两边之和……),对不上就报错。
"""
import re
import sys

KEYWORDS = {"end", "in", "at", "fun", "let", "if", "then", "else", "do", "by", "have", "show", "from", "with", "match",
            "open", "import", "def", "theorem", "structure", "where", "namespace", "section", "variable", "universe",
            "instance", "class", "deriving", "mutual", "local", "private", "protected", "partial", "unsafe", "macro",
            "syntax", "for", "return", "try", "catch", "finally", "break", "continue", "mut", "rec", "nomatch", "nofun",
            "calc", "suffices", "obtain", "step", "out", "next", "s", "i", "St", "In", "Out", "Type", "Prop", "true",
            "false", "abbrev", "example", "lemma", "axiom", "opaque", "notation", "infix", "prefix", "postfix", "this"}

BIN = {"and": "band", "or": "bor", "xor": "bxor", "nand": "bnand", "nor": "bnor", "xnor": "bxnor",
       "add": "add", "sub": "sub", "mul": "mul", "eq": "eq", "neq": "neq", "ult": "ult", "ulte": "ulte",
       "ugt": "ugt", "ugte": "ugte", "implies": "implies", "iff": "iff", "sll": "sll", "srl": "srl"}
UN = {"not": "bnot", "neg": "neg", "inc": "inc", "dec": "dec", "redor": "redor", "redand": "redand", "redxor": "redxor"}
BOOL_RESULT = {"eq", "neq", "ult", "ulte", "ugt", "ugte", "redor", "redand", "redxor", "implies", "iff"}


def die(msg):
    sys.stderr.write("btor2lean: " + msg + "\n")
    sys.exit(1)


def sanitize(name, used):
    n = re.sub(r"[^A-Za-z0-9_]", "_", name).strip("_") or "w"
    if n[0].isdigit():
        n = "w_" + n
    if n in KEYWORDS:
        n = n + "_"
    base, k = n, 1
    while n in used:
        k += 1
        n = "%s_%d" % (base, k)
    used.add(n)
    return n


def translate(btor_text, ns, header=""):
    sorts, nodes, order = {}, {}, []
    for raw in btor_text.splitlines():
        line = raw.split(";", 1)[0].strip()
        if not line:
            continue
        tok = line.split()
        nid, op, rest = int(tok[0]), tok[1], tok[2:]
        if op == "sort":
            if rest[0] != "bitvec":
                die("只支持 bitvec 的 sort(第 %d 行是 %s)" % (nid, rest[0]))
            sorts[nid] = int(rest[1])
            continue
        nodes[nid] = (op, rest)
        order.append(nid)

    width = {}
    inputs, states, outputs, nexts, alias = [], [], [], [], {}

    def W(x):
        x = int(x)
        if x not in width:
            die("节点 %d 在定义之前被引用" % x)
        return width[x]

    for nid in order:
        op, a = nodes[nid]
        if op in ("input", "state"):
            width[nid] = sorts[int(a[0])]
            (inputs if op == "input" else states).append(nid)
        elif op in ("const", "constd", "consth", "zero", "one", "ones"):
            width[nid] = sorts[int(a[0])]
        elif op in BIN:
            w = sorts[int(a[0])]
            if W(a[1]) != W(a[2]):
                die("节点 %d(%s)两个操作数不同宽" % (nid, op))
            if op in BOOL_RESULT and w != 1:
                die("节点 %d(%s)结果应是 1 位" % (nid, op))
            if op not in BOOL_RESULT and w != W(a[1]):
                die("节点 %d(%s)结果位宽和操作数不同" % (nid, op))
            if op in ("implies", "iff") and W(a[1]) != 1:
                die("节点 %d(%s)操作数应是 1 位" % (nid, op))
            width[nid] = w
        elif op in UN:
            w = sorts[int(a[0])]
            if op in BOOL_RESULT:
                if w != 1:
                    die("节点 %d(%s)结果应是 1 位" % (nid, op))
            elif w != W(a[1]):
                die("节点 %d(%s)结果位宽和操作数不同" % (nid, op))
            width[nid] = w
        elif op == "ite":
            w = sorts[int(a[0])]
            if W(a[1]) != 1 or W(a[2]) != w or W(a[3]) != w:
                die("节点 %d(ite)位宽不对" % nid)
            width[nid] = w
        elif op == "slice":
            w, hi, lo = sorts[int(a[0])], int(a[2]), int(a[3])
            if not (0 <= lo <= hi < W(a[1])) or w != hi - lo + 1:
                die("节点 %d(slice)范围不对" % nid)
            width[nid] = w
        elif op == "concat":
            w = sorts[int(a[0])]
            if w != W(a[1]) + W(a[2]):
                die("节点 %d(concat)位宽不对" % nid)
            width[nid] = w
        elif op in ("uext", "sext"):
            w = sorts[int(a[0])]
            if w != W(a[1]) + int(a[2]):
                die("节点 %d(%s)位宽不对" % (nid, op))
            width[nid] = w
            if op == "uext" and int(a[2]) == 0 and len(a) > 3:
                alias.setdefault(int(a[1]), []).append(a[3])      # yosys 给线起名:uext w x 0 名字
        elif op == "output":
            outputs.append((int(a[0]), a[1] if len(a) > 1 else "out%d" % nid))
        elif op == "next":
            if sorts[int(a[0])] != width[int(a[1])] or W(a[2]) != width[int(a[1])]:
                die("节点 %d(next)位宽不对" % nid)
            nexts.append((int(a[1]), int(a[2])))
        else:
            die("不支持的 BTOR2 算子 %s(节点 %d)" % (op, nid))

    if sorted(s for s, _ in nexts) != sorted(states):
        die("每个 state 要正好有一个 next")
    # 一根线有几个名字时(例:`(* mark_debug *) wire dbg_x = x;`、子模块端口和上层的线),挑一个:
    #   不以 dbg_ 开头的优先,其次是 RTL 里的线名(它驱动的输出端口名排在后面),顶层的(名字里没有「.」)优先,短的优先。
    #   输出端口名也算候选:有没有调试探针(dbg_*)、驱动输出的式子有没有单独起名,生成的名字都一样(例:axi_rd_4kb_split_mo.v
    #   是没有探针的拷贝)。只影响可读性。
    onames_of = {}
    for x, nm in outputs:
        if x not in inputs and x not in states and nodes[x][0] not in ("const", "constd", "consth", "zero", "one", "ones"):
            onames_of.setdefault(x, set()).add(nm)
            alias.setdefault(x, []).append(nm)
    alias = {x: min(nms, key=lambda n: (n.startswith("dbg_"), n in onames_of.get(x, ()), "." in n, len(n), n))
             for x, nms in alias.items()}

    # ---- 名字 ----
    iname, sname, dname = {}, {}, {}
    iused, sused, dused = set(), set(), set()      # In 的字段、St 的字段、顶层定义各是各的命名空间
    for nid in inputs:
        #   没有名字的 input 是 yosys 给「未定义的值(x)」留的自由输入(例:存储阵列不写的那拍的写地址),证明对它的任何取值都成立
        iname[nid] = sanitize(nodes[nid][1][1] if len(nodes[nid][1]) > 1 else "undef%d" % nid, iused)
    # 寄存器的名字:BTOR2 里 state 有名字就用;没有时,看有没有一根有名字的线是 `ite c k <这个 state>`
    #   (async2sync 把异步复位改成「复位时取常数,否则取寄存器」),用那根线的名字;都没有就 r<编号>。只影响可读性。
    smap = {}
    for x, nm in alias.items():
        op, a = nodes[x]
        if op != "ite":
            continue
        consts = ("const", "constd", "consth", "zero", "one", "ones")
        if int(a[3]) in states and nodes[int(a[2])][0] in consts:          # 高有效复位:ite rst 复位值 寄存器
            smap.setdefault(int(a[3]), nm)
        elif int(a[2]) in states and nodes[int(a[3])][0] in consts:        # 低有效复位:ite rst_n 寄存器 复位值
            smap.setdefault(int(a[2]), nm)
    for nid in states:
        a = nodes[nid][1]
        nm = a[1] if len(a) > 1 else smap.get(nid, "r%d" % nid)
        sname[nid] = sanitize(nm, sused)
    for x in sorted(alias):
        if x in iname or x in sname:
            continue
        dname[x] = sanitize(alias[x], dused)

    def cval(op, a, w):
        if op == "const":
            return int(a[1], 2)
        if op == "constd":
            return int(a[1]) % (1 << w)
        if op == "consth":
            return int(a[1], 16)
        return {"zero": 0, "one": 1, "ones": (1 << w) - 1}[op]

    def ref(x, top=False):
        x = int(x)
        if x in iname:
            return "i.%s" % iname[x]
        if x in sname:
            return "s.%s" % sname[x]
        if x in dname and not top:
            return "(%s s i)" % dname[x]
        op, a = nodes[x]
        w = width[x]
        if op in ("const", "constd", "consth", "zero", "one", "ones"):
            return "(const %d %d)" % (w, cval(op, a, w))
        if op in BIN:
            return "(%s %s %s)" % (BIN[op], ref(a[1]), ref(a[2]))
        if op in UN:
            return "(%s %s)" % (UN[op], ref(a[1]))
        if op == "ite":
            return "(Btor.ite %s %s %s)" % (ref(a[1]), ref(a[2]), ref(a[3]))   # 写全名:核心库也有 ite
        if op == "slice":
            return "(slice %d %s %s %s)" % (w, a[2], a[3], ref(a[1]))
        if op == "concat":
            return "(concat %d %s %s)" % (w, ref(a[1]), ref(a[2]))
        if op == "uext":
            return "(uext %d %s)" % (w, ref(a[1]))
        if op == "sext":
            return "(sext %d %s)" % (w, ref(a[1]))
        die("节点 %d 不能出现在式子里(%s)" % (x, op))

    L = []
    if header:
        L += ["/-", header.rstrip(), "-/"]
    #   只读输入的线(例:复位取反)也带着参数 s,统一签名;关掉「s 没用到」的提示
    L += ["import AivadoFormal.Rtl.BtorSem", "", "set_option linter.unusedVariables false", "",
          "namespace %s" % ns, "open Aivado.Btor", ""]
    L += ["/-- 一拍的输入(BTOR2 的 input)。 -/", "structure In where"]
    L += ["  %s : BitVec %d" % (iname[n], width[n]) for n in inputs]
    L += ["", "/-- 寄存器(BTOR2 的 state)。 -/", "structure St where"]
    L += ["  %s : BitVec %d" % (sname[n], width[n]) for n in states]
    L += [""]
    for x in sorted(dname):
        L += ["@[rtl_simp] def %s (s : St) (i : In) : BitVec %d :=" % (dname[x], width[x]), "  " + ref(x, top=True)]
    L += [""]
    for st, val in nexts:
        L += ["@[rtl_simp] def next_%s (s : St) (i : In) : BitVec %d :=" % (sname[st], width[st]), "  " + ref(val)]
    L += ["", "/-- 一拍:所有寄存器同时换成 next。 -/", "@[rtl_simp] def step (s : St) (i : In) : St :="]
    L += ["  { " + ",\n    ".join("%s := next_%s s i" % (sname[st], sname[st]) for st, _ in nexts) + " }"]
    oused = set()
    onames = [(x, sanitize(nm, oused)) for x, nm in outputs]
    L += ["", "/-- 端口输出(BTOR2 的 output)。 -/", "structure Out where"]
    L += ["  %s : BitVec %d" % (nm, width[x]) for x, nm in onames]
    L += ["", "@[rtl_simp] def out (s : St) (i : In) : Out :="]
    L += ["  { " + ",\n    ".join("%s := %s" % (nm, ref(x)) for x, nm in onames) + " }"]
    L += ["", "end %s" % ns, ""]
    return "\n".join(L)


def main():
    args = sys.argv[1:]
    header = ""
    if "--header" in args:
        k = args.index("--header")
        header = args[k + 1]
        del args[k:k + 2]
    if len(args) != 3:
        die("用法:btor2lean.py <in.btor> <out.lean> <namespace> [--header 文本]")
    src, dst, ns = args
    with open(src, encoding="utf-8") as f:
        text = translate(f.read(), ns, header)
    with open(dst, "w", encoding="utf-8", newline="\n") as f:
        f.write(text)


if __name__ == "__main__":
    main()
