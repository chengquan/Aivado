#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""前提登记表的历史回放(论文 Scenario E2):只读 git,不改任何文件。

对每条现在或曾经被保护的定理(登记项的 theorems、hypTable 的 .thm 闭包)和每条连接引理(lemmaTable;
lemmaTable 出现以前是 Premises.lean 里声明的定理),走 formal/AivadoFormal 的全部历史,逐提交解析
`theorem <名字> … :=` 的头,按 forallTelescope 的规则列出 Prop 假设,记下假设列表变了的每一次
(加 / 删 / 改写;只改证明、只改结论的不算,连接引理的结论变化另记)。对每次变化给出:当时树里有没有
`#check_premise_cover`、同一提交有没有改分类表、按现在的检查器规则会不会报。另记登记表层面的事件
(项、谓词、引理、被保护定理的增删改)。要人判断的几处写在下面的 NOTES 表里,注明出处。

用法:python formal/secondgen/premise_history.py [--repo 路径] [--json 输出文件]
"""
import argparse
import json
import os
import re
import subprocess
import sys
import time
from difflib import SequenceMatcher

FORMAL = "formal/AivadoFormal"
PREM = FORMAL + "/Premises.lean"
COVER = FORMAL + "/PremiseCover.lean"
EXCLUDE = (FORMAL + "/SecondGen/",)          # 第二个生成器自己的登记表,不是 Aivado 的被保护定理

# ---------------------------------------------------------------------------------------------
# 人工判断的几处(其余全部从 git 里自动读出)。键:(提交前缀, 名字) 或 事件 id。
# ---------------------------------------------------------------------------------------------
NOTES = {
    # 三件 owner 点名的事
    "E_17_19": {
        "commit": "0b8a10f8",
        "what": "登记表 17 项 → 19 项;dw.line_stride、gemm.act_capacity 有谓词没有连接引理",
        "mechanism": (
            "审稿意见只看到了症状(17 项 / 16 条引理对不上)。0b8a10f8 里写检查器、补到编得过的过程中:规则 4「登记项有谓词,"
            "但没有连接引理接到它的定理上」对应 dw.line_stride / gemm.act_capacity(缺口 1、2,补组合引理 dwStride_sound / "
            "gemmAct_sound,项数不变;本脚本的静态重放 rule4_entries_without_lemma 显示这两项从 f348f1e3 起就没有引理);"
            "假设逐条归类抓到两条没人保证的假设 —— Dse.dse_layer_correct_pc 的 hpad、GemmSched.dat_run_rank / dat_run_last 的 Cfg.Ok"
            "(缺口 4、5),这才是 17 → 19 的两项(conv.pad_zero、gemm.shape_nonzero);isDefEq 比对抓到 7 处引理结论和定理假设"
            "不是同一个命题(缺口 3、7)。缺口 6、8 归 struct(人审)。来源:docs/rtl-cleanup/2026-12-10-registry-completeness.md §2、§3;"
            "负对照 M4(删 gemmAct_sound → 「有谓词但没有连接引理」)复现规则 4。检查器和修补在同一个提交里,"
            "第一次跑的报错本身不在 git 里,只有文档的记录"),
        "verdict": "found_by_checker (rule 4: 2 gaps; hypothesis enumeration: 2 new entries; isDefEq: 7 lemma reshapes) — in-commit, per doc",
    },
    "E_M_pos": {
        "commit": "fcacea92",
        "what": "GemmSched.wt_addr_lt_depth 的 hi : WInv c s,人审理由「wInv_init + wt_inv_step 归纳」里藏着 M > 0(Cfg.Ok)",
        "mechanism": (
            "检查器没有发现:hi 归在 struct,struct 只查理由非空、引用的定理存在;定理的陈述一直没变(git 里这条定理的假设列表"
            "从 f348f1e3 起没有改过)。前提其实就写在 struct 行引用的两条定理里 —— wInv_init、wt_inv_step 都有假设 h : c.Ok"
            "(本脚本 struct_refs_with_hyps 从 0b8a10f8 起就列出),但检查器不枚举 struct 引用的定理的假设(.thm 才进 Θ)。发现它的是证明:把 struct 证成 GemmSched.wt_run_rank 时,归纳要 c.Ok(Mt = ⌈M/T⌉ 要 M > 0)。"
            "之后检查器强制了后果:hypTable 那一行改成 .thm wt_run_rank 0,wt_run_rank 经 .thm 闭包进 Θ,它自己的 Prop 假设"
            "(h : c.Ok、hi : i < wtTotal c)必须逐条归类 → .lemma gemmShape_ok 0 / quant,gemm.shape_nonzero 的 theorems 加 wt_run_rank。"
            "来源:docs/rtl-cleanup/2026-12-10-residual-proof.md §2.1、§3"),
        "verdict": "not_flaggable_found_by_proof",
    },
    "E_wt_bits": {
        "commit": "d533df69",
        "what": "conv.wt_group 谓词按打包位宽改写(新变量 wt_bits);convWtGroup_sound 结论变;Dse.convBatch_fits 去掉 hp : 0 < perCog;"
                "convSplit_sound 加 hwb : wt_bits = 8;convWtGroup_pos 删掉",
        "mechanism": (
            "检查器在树里(d533df69 基于含 reg-complete 的 final)。convBatch_fits 少一条假设 → 行数不等,同一提交改了 hypTable 行;"
            "convSplit_sound 多一条假设 → 引理行数不等,同一提交在 lemmaTable 加 .scope 一行;convWtGroup_pos 删掉 → lemmaTable / "
            "hypTable 里的名字字面量编不过,同一提交删两行;convWtGroup_sound 的结论变了 → convBatch_fits 的 hfit(陈述没变,"
            "perCog 是自由变量)按 isDefEq 和新结论重新核对,通过,不用改表。谓词本身改写(pConvWtGroup)不在检查器的规则里:pred 类只核对谓词常量名,"
            "常量的定义变了照样通过 —— 是连接引理的证明(convSplit_sound 加 rw [hwb, …])被内核逼着改的。"
            "来源:docs/rtl-cleanup/2026-12-10-dse-wtgroup.md §1、§2"),
        "verdict": "flagged_by_checker (2 hypothesis-count mismatches + deleted lemma's name literal); "
                   "the predicate redefinition itself is not a checker rule (kernel forced the lemma proofs)",
    },
}

# 检查器出现以前的假设改动,在没有 hypTable 时的类别(按现在 premise_cover.json 的同名假设查不到时用这里)。
CLASS_HINTS = {
    # (名字后缀, 假设名) -> 类
}

# ---------------------------------------------------------------------------------------------
# git
# ---------------------------------------------------------------------------------------------


def git(repo, *args):
    r = subprocess.run(["git", "-C", repo] + list(args), stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    if r.returncode != 0:
        raise RuntimeError("git %s: %s" % (" ".join(args), r.stderr.decode("utf-8", "replace")))
    return r.stdout.decode("utf-8", "replace")


class Blobs:
    """git cat-file --batch,按 <提交>:<路径> 取文件内容(缓存)。"""

    def __init__(self, repo):
        self.p = subprocess.Popen(["git", "-C", repo, "cat-file", "--batch"], stdin=subprocess.PIPE,
                                  stdout=subprocess.PIPE)
        self.cache = {}

    def get(self, commit, path):
        key = (commit, path)
        if key in self.cache:
            return self.cache[key]
        self.p.stdin.write(("%s:%s\n" % (commit, path)).encode("utf-8"))
        self.p.stdin.flush()
        hdr = self.p.stdout.readline().decode("utf-8", "replace").split()
        if len(hdr) < 3 or hdr[1] == "missing":
            self.cache[key] = None
            return None
        n = int(hdr[2])
        data = self.p.stdout.read(n)
        self.p.stdout.read(1)
        txt = data.decode("utf-8", "replace").replace("\r\n", "\n")
        self.cache[key] = txt
        return txt

    def close(self):
        self.p.stdin.close()
        self.p.wait()


# ---------------------------------------------------------------------------------------------
# Lean 源文本:去注释、找声明、拆 binder
# ---------------------------------------------------------------------------------------------
OPEN = {"(": ")", "[": "]", "{": "}", "⦃": "⦄", "⟨": "⟩"}
CLOSE = set(OPEN.values())


def strip_comments(s):
    """去掉 -- 行注释和 /- -/ 块注释(可嵌套),保留字符串字面量;注释换成空格,换行保留。"""
    out = []
    i, n = 0, len(s)
    while i < n:
        c = s[i]
        if c == '"':
            j = i + 1
            while j < n and s[j] != '"':
                j += 2 if s[j] == "\\" else 1
            out.append(s[i:j + 1])
            i = j + 1
        elif s.startswith("--", i):
            j = s.find("\n", i)
            j = n if j < 0 else j
            i = j
        elif s.startswith("/-", i):
            depth, j = 1, i + 2
            while j < n and depth:
                if s.startswith("/-", j):
                    depth += 1
                    j += 2
                elif s.startswith("-/", j):
                    depth -= 1
                    j += 2
                else:
                    j += 1
            out.append("".join("\n" if ch == "\n" else " " for ch in s[i:j]))
            i = j
        else:
            out.append(c)
            i += 1
    return "".join(out)


def norm(s):
    return re.sub(r"\s+", " ", s).strip()


def scan(s, i, stop):
    """从 i 起按括号深度扫,返回第一个深度 0 的 stop(s) 位置(stop 是函数 (s, i) -> 长度或 0)。"""
    depth, n = 0, len(s)
    while i < n:
        c = s[i]
        if c == '"':
            j = i + 1
            while j < n and s[j] != '"':
                j += 2 if s[j] == "\\" else 1
            i = j + 1
            continue
        if depth == 0:
            k = stop(s, i)
            if k:
                return i, k
        if c in OPEN:
            depth += 1
        elif c in CLOSE:
            depth = max(0, depth - 1)
        i += 1
    return n, 0


def split_top(s, sep):
    parts, i = [], 0
    while True:
        j, k = scan(s, i, lambda t, p: len(sep) if t.startswith(sep, p) else 0)
        parts.append(s[i:j])
        if not k:
            return parts
        i = j + k


DECL_RE = re.compile(r"^[ \t]*(?:@\[[^\]\n]*\][ \t]*\n?[ \t]*)?(?:(?:private|protected|noncomputable|nonrec|partial)\s+)*"
                     r"theorem\s+([^\s(\[{⦃:]+)", re.M)
NS_RE = re.compile(r"^[ \t]*(namespace\s+(\S+)|section(?:\s+(\S+))?|end(?:\s+(\S+))?)[ \t]*$", re.M)


def header_end(s, i):
    """theorem 名字之后到 := / where / 行首 | 为止。"""
    def stop(t, p):
        if t.startswith(":=", p):
            # 结论里的 let x := …(例:Dse.convBatch_fits)不是头的结尾
            if re.search(r"\blet\s+[\w']+\s*(:[^=\n]*)?$", t[max(0, p - 60):p]):
                return 0
            return 2
        if t.startswith("where", p) and (p == 0 or not (t[p - 1].isalnum() or t[p - 1] in "_.")) and \
                (p + 5 >= len(t) or not (t[p + 5].isalnum() or t[p + 5] == "_")):
            return 5
        if t[p] == "\n":
            q = p + 1
            while q < len(t) and t[q] in " \t":
                q += 1
            if q < len(t) and t[q] == "|" and not t.startswith("||", q):
                return 1
            if q < len(t) and q == p + 1 and re.match(r"(theorem|def|lemma|instance|structure|inductive|namespace|end|/--)\b", t[q:q + 10]):
                return 1
        return 0
    j, _ = scan(s, i, stop)
    return j


def parse_decls(text):
    """返回 {全名: 头的文本(已去注释、压空白)}。"""
    if text is None:
        return {}
    s = strip_comments(text)
    events = []
    for m in NS_RE.finditer(s):
        events.append((m.start(), m.group(1)))
    out = {}
    for m in DECL_RE.finditer(s):
        # 当前命名空间
        stack = []
        for pos, g in events:
            if pos > m.start():
                break
            if g.startswith("namespace"):
                stack.append(("ns", g.split()[1]))
            elif g.startswith("section"):
                stack.append(("sec", g[7:].strip()))
            elif g.startswith("end"):
                if stack:
                    stack.pop()
        ns = ".".join(x for k, x in stack if k == "ns")
        name = m.group(1)
        if name.startswith("_root_."):
            full = name[7:]
        else:
            full = (ns + "." + name) if ns else name
        j = header_end(s, m.end())
        out[full] = norm(s[m.end():j])
    return out


PROP_TOK = re.compile(r"(=|≠|≤|<|≥|>|∈|∉|∣|∧|∨|¬|↔|∀|∃|⊆|\bTrue\b|\bFalse\b)")
DATA_HEADS = {"Nat", "Int", "Bool", "List", "Array", "Fin", "Option", "String", "BitVec", "Env", "Type", "Prop",
              "Sort", "UInt8", "UInt32", "Float", "Char", "Unit"}


def is_prop(name, ty):
    t = ty.strip()
    head = re.match(r"[^\s()]+", t)
    head = head.group(0) if head else ""
    last = head.split(".")[-1]
    # 有深度 0 的 → 而且最后一段是数据类型:函数,不是假设
    segs = split_top(t, "→")
    if len(segs) > 1:
        lh = segs[-1].strip().split(" ")[0].split(".")[-1]
        if lh in DATA_HEADS or lh in ("Int", "Nat", "Bool") or re.match(r"^[A-Z]\w*$", segs[-1].strip()) and \
                not PROP_TOK.search(segs[-1]):
            return False
    if last in DATA_HEADS or head in DATA_HEADS:
        return False
    if len(split_top(t, "×")) > 1:
        return False
    if t.startswith("∀"):
        # ∀ … , 数据 :数据族
        body = split_top(t, ",")[-1].strip()
        if body.split(" ")[0] in DATA_HEADS:
            return False
        return True
    if any(PROP_TOK.search(seg) for seg in split_top(t, "→")):
        # 只看深度 0(括号外)的关系符号
        flat = re.sub(r"\([^()]*\)", "", t)
        if PROP_TOK.search(flat):
            return True
    if name.startswith("h"):
        return True
    # 首字母大写的谓词(WInv c s、c.Ok、DmaNest.Pos ls)
    if re.match(r"^[A-Z]\w*(\.[A-Z]\w*)*\s+\S", t) and last not in DATA_HEADS:
        return True
    if re.search(r"\.Ok\b|\bOk\b|Inv\b|\bPos\b|\bIsI8\b|noStart", t):
        return True
    return False


def take_group(s, i):
    """s[i] 是开括号,返回 (内容, 结束后位置)。"""
    o = s[i]
    c = OPEN[o]
    depth, j = 0, i
    while j < len(s):
        if s[j] == '"':
            k = j + 1
            while k < len(s) and s[k] != '"':
                k += 2 if s[k] == "\\" else 1
            j = k + 1
            continue
        if s[j] in OPEN:
            depth += 1
        elif s[j] in CLOSE:
            depth -= 1
            if depth == 0:
                return s[i + 1:j], j + 1
        j += 1
    return s[i + 1:], len(s)


def binder_group(inner, out):
    """「x y : T」 → out 里加 (名字, 类型, 是否 Prop)。实例参数 [C] 不是假设。"""
    parts = split_top(inner, ":=")[0]
    nt = split_top(parts, ":")
    if len(nt) < 2:
        return
    names = nt[0].split()
    ty = norm(":".join(nt[1:]))
    for nm in names:
        out.append((nm, ty, is_prop(nm, ty)))


def telescope(t, hyps):
    """按 forallTelescope 打开类型:∀ 的 binder、∀ x ∈ S / ∀ i < n 的守卫、→ 的前件。返回结论。"""
    t = t.strip()
    while t.startswith("(") and take_group(t, 0)[1] == len(t):
        inner = take_group(t, 0)[0]
        if not (inner.strip().startswith("∀") or "→" in inner):
            break
        t = inner.strip()
    if t.startswith("∀") or t.startswith("forall "):
        t2 = t[1:] if t.startswith("∀") else t[7:]
        segs = split_top(t2, ",")
        bpart, body = segs[0], ",".join(segs[1:])
        bpart = bpart.strip()
        if bpart and bpart[0] in OPEN:
            i = 0
            while i < len(bpart):
                if bpart[i] in OPEN:
                    inner, i = take_group(bpart, i)
                    if bpart[i - 1] != "]":
                        binder_group(inner, hyps)
                else:
                    i += 1
        else:
            m = re.match(r"^(.*?)\s*(∈|∉|<|≤|>|≥|⊆)\s*(.+)$", bpart)
            if m and ":" not in m.group(1):
                for nm in m.group(1).split():
                    hyps.append(("a", "%s %s %s" % (nm, m.group(2), norm(m.group(3))), True))
            else:
                nt = split_top(bpart, ":")
                if len(nt) >= 2:
                    binder_group(bpart, hyps)
        return telescope(body, hyps)
    if t.startswith("∃") or t.startswith("fun ") or t.startswith("λ"):
        return norm(t)
    # ∀ / ∃ / fun 往右吃到底:只在它前面的部分按深度 0 的 → 拆;前面有深度 0 的 ↔ 时整条是 Iff
    q, _ = scan(t, 0, lambda s_, p: 1 if (s_[p] in "∀∃λ" or (s_.startswith("fun ", p) and (p == 0 or not s_[p - 1].isalnum())))
                else 0)
    prefix = t[:q]
    if len(split_top(prefix, "↔")) > 1:
        return norm(t)
    segs = split_top(prefix, "→")
    if len(segs) == 1:
        return norm(t)
    for seg in segs[:-1]:
        hyps.append(("a", norm(seg), True))
    return telescope(segs[-1] + t[q:], hyps)


def signature(header):
    """头文本 → (全部 binder [(名字, 类型, Prop?)], 结论)。"""
    s = header.strip()
    allb = []
    i = 0
    while i < len(s):
        c = s[i]
        if c in " \t\n":
            i += 1
            continue
        if c in OPEN and c != "⟨":
            inner, i = take_group(s, i)
            if c != "[":
                binder_group(inner, allb)
            continue
        break
    rest = s[i:]
    if rest.startswith(":"):
        rest = rest[1:]
    concl = telescope(rest, allb)
    return allb, concl


def prop_hyps(header):
    allb, concl = signature(header)
    return [(n, t) for n, t, p in allb if p], concl


# ---------------------------------------------------------------------------------------------
# 登记表 / 分类表
# ---------------------------------------------------------------------------------------------
REF_RE = re.compile(r"``([A-Za-z_][\w.']*)")


def list_after(s, key):
    """`def key ... := [` 之后的列表文本(不含两端括号)。"""
    m = re.search(r"^def\s+%s\b[^\n]*?:=\s*\[" % re.escape(key), s, re.M)
    if not m:
        return None
    inner, _ = take_group(s, m.end() - 1)
    return inner


def table_rows(s, key):
    """分类表 → [(引用名, 行文本, [每条的类])]。"""
    inner = list_after(s, key)
    if inner is None:
        return None
    rows = []
    for el in split_top(inner, ","):
        el = el.strip()
        if not el.startswith("("):
            continue
        body, _ = take_group(el, 0)
        m = REF_RE.match(body.strip())
        if not m:
            continue
        lst = re.search(r"\[", body)
        classes, itemtx = [], []
        if lst:
            items, _ = take_group(body, lst.start())
            for it in split_top(items, ","):
                it = it.strip()
                cm = re.match(r"\.(\w+)", it)
                itemtx.append(norm(it))
                if cm:
                    classes.append(cm.group(1))
                elif it.startswith("("):
                    classes.append("pin")
        rows.append((m.group(1), norm(body), classes, itemtx))
    return rows


ENTRY_RE = re.compile(r"\{\s*id\s*:=\s*\"([^\"]+)\"")


def entries_of(s, listkey):
    inner = list_after(s, listkey)
    if inner is None:
        return []
    out = []
    ms = list(ENTRY_RE.finditer(inner))
    for k, m in enumerate(ms):
        blk = inner[m.start():ms[k + 1].start() if k + 1 < len(ms) else len(inner)]
        pm = re.search(r"pred\s*:=\s*(some\s+\(?([\w.]+)\)?|none)", blk)
        pred = pm.group(2) if pm and pm.group(2) else None
        tm = re.search(r"theorems\s*:=\s*\[", blk)
        thms = REF_RE.findall(take_group(blk, tm.end() - 1)[0]) if tm else []
        dm = re.search(r"dseProof\s*:=\s*\[", blk)
        dse = REF_RE.findall(take_group(blk, dm.end() - 1)[0]) if dm else []
        out.append({"id": m.group(1), "pred": pred, "theorems": thms, "dseProof": dse})
    return out


PRED_DEF_RE = re.compile(r"^def\s+(p[A-Z]\w*)\s*:\s*P\s*:=", re.M)


def pred_defs(s):
    out = {}
    if s is None:
        return out
    ms = list(PRED_DEF_RE.finditer(s))
    for m in ms:
        j = header_end_def(s, m.end())
        out[m.group(1)] = norm(s[m.end():j])
    return out


def header_end_def(s, i):
    m = re.compile(r"\n(?=\S)").search(s, i)
    return m.start() if m else len(s)


class Registry:
    """一个提交上的登记表状态(Premises.lean + PremiseCover.lean)。"""

    def __init__(self, prem, cover):
        self.exists = prem is not None
        sp = strip_comments(prem) if prem else ""
        sc = strip_comments(cover) if cover else ""
        self.checker = bool(cover) and re.search(r"^#check_premise_cover\s*$", sc, re.M) is not None
        self.entries = entries_of(sp, "registry") + entries_of(sc, "registryExtra")
        self.preds = pred_defs(sp)
        self.preds.update(pred_defs(sc))
        self.hyp = table_rows(sc, "hypTable") if cover else None
        self.lem = table_rows(sc, "lemmaTable") if cover else None
        self.pin = table_rows(sc, "pinTable") if cover else None
        self.dsehyp = table_rows(sc, "dseHypTable") if cover else None
        self.bridge = table_rows(sc, "bridgeTable") if cover else None
        self.prem_decls = parse_decls(prem) if prem else {}
        self.cover_decls = parse_decls(cover) if cover else {}


def resolve(ref, universe, ctx="Aivado.Premise"):
    parts = ctx.split(".")
    for k in range(len(parts), -1, -1):
        cand = ".".join(parts[:k] + [ref]) if k else ref
        if cand in universe:
            return cand
    suf = [u for u in universe if u.endswith("." + ref)]
    if len(suf) == 1:
        return suf[0]
    return ref


# ---------------------------------------------------------------------------------------------
# 主体
# ---------------------------------------------------------------------------------------------


def commits_touching(repo, merges):
    fmt = "%x01%H%x09%P%x09%ad%x09%s"
    args = ["log", "--full-history", "--reverse", "--topo-order", "--date=short", "--format=" + fmt]
    args += ["--merges"] if merges else ["--no-merges", "--name-status"]
    out = git(repo, *(args + ["HEAD", "--", FORMAL]))
    res = []
    for blk in out.split("\x01")[1:]:
        lines = blk.strip("\n").split("\n")
        h, p, d, subj = (lines[0].split("\t") + ["", "", "", ""])[:4]
        files = []
        for ln in lines[1:]:
            if not ln.strip():
                continue
            f = ln.split("\t")
            st, path = f[0], f[-1]
            if path.endswith(".lean") and not path.startswith(EXCLUDE):
                files.append((st[0], f[1] if st[0] == "R" else path, path))
        res.append({"h": h, "parents": p.split(), "date": d, "subj": subj, "files": files})
    return res


def hyp_diff(old, new):
    """old / new: [(名字, 类型)] → 改动列表 [(op, 旧下标, 新下标, 旧, 新)]。只按类型比(名字只是标签)。"""
    a = [t for _, t in old]
    b = [t for _, t in new]
    ops = []
    for tag, i1, i2, j1, j2 in SequenceMatcher(None, a, b, autojunk=False).get_opcodes():
        if tag == "equal":
            continue
        if tag == "replace" and (i2 - i1) == (j2 - j1):
            for k in range(i2 - i1):
                ops.append(("reworded", i1 + k, j1 + k, old[i1 + k], new[j1 + k]))
            continue
        if tag == "replace":
            # 先按位置配对,多出来的算加 / 删
            m = min(i2 - i1, j2 - j1)
            for k in range(m):
                ops.append(("reworded", i1 + k, j1 + k, old[i1 + k], new[j1 + k]))
            for k in range(m, i2 - i1):
                ops.append(("removed", i1 + k, None, old[i1 + k], None))
            for k in range(m, j2 - j1):
                ops.append(("added", None, j1 + k, None, new[j1 + k]))
            continue
        for k in range(i1, i2):
            ops.append(("removed", k, None, old[k], None))
        for k in range(j1, j2):
            ops.append(("added", None, k, None, new[k]))
    return ops


SCOPE_ONLY = {"scope", "struct", "env", "trust", "entry", "bind"}


def would_flag(ops, n_old, n_new, classes_new, classes_old, kind, guard_ok):
    """现在的检查器规则下会不会报(假定当时的分类表是对的、只改了定理)。"""
    if n_old != n_new:
        return True, "假设条数 %d → %d,和分类表的行数对不上" % (n_old, n_new)
    reasons, hit = [], False
    for op, io, jn, o, nw in ops:
        cls = classes_new[jn] if (jn is not None and jn < len(classes_new)) else \
            (classes_old[io] if (io is not None and io < len(classes_old)) else "?")
        if cls in ("lemma", "thm", "theorem"):
            hit = True
            reasons.append("%s 类:isDefEq 和引理 / 定理结论重新比对" % cls)
        elif cls == "pred":
            hit = True
            reasons.append("pred 类:谓词常量逐字核对")
        elif cls == "quant":
            if guard_ok(nw):
                reasons.append("quant 类:改后仍是本定理自由变量的守卫,不报")
            else:
                hit = True
                reasons.append("quant 类:不是守卫,报")
        elif cls in SCOPE_ONLY:
            reasons.append("%s 类:只查理由非空,改写不报" % cls)
        else:
            reasons.append("类别未知")
    return hit, ";".join(reasons)


def guard_ok(h):
    if h is None:
        return True
    t = h[1]
    return bool(re.match(r"^[\w']+\s*(∈|<|≤)\s", t))


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--repo", default=os.path.abspath(os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..")))
    ap.add_argument("--json", default=None, help="写 JSON 到这个文件(缺省只印摘要)")
    a = ap.parse_args()
    t0 = time.time()
    repo = a.repo
    head = git(repo, "rev-parse", "HEAD").strip()
    blobs = Blobs(repo)

    commits = commits_touching(repo, merges=False)
    merges = commits_touching(repo, merges=True)

    # --- 1. 每个提交改到的文件:改前 / 改后的声明
    decl_cache = {}

    def decls(commit, path):
        k = (commit, path)
        if k not in decl_cache:
            decl_cache[k] = parse_decls(blobs.get(commit, path))
        return decl_cache[k]

    universe = set()
    per_commit = {}
    for c in commits:
        par = c["parents"][0] if c["parents"] else None
        before, after = {}, {}
        for st, oldp, newp in c["files"]:
            if par and st != "A":
                for k, v in decls(par, oldp).items():
                    before[k] = (oldp, v)
            if st != "D":
                for k, v in decls(c["h"], newp).items():
                    after[k] = (newp, v)
        per_commit[c["h"]] = (before, after)
        universe.update(before)
        universe.update(after)
    head_files = [f for f in git(repo, "ls-tree", "-r", "--name-only", "HEAD", FORMAL).split("\n")
                  if f.endswith(".lean") and not f.startswith(EXCLUDE)]
    head_decls = {}
    for f in head_files:
        for k, v in decls(head, f).items():
            head_decls[k] = (f, v)
    universe.update(head_decls)

    # --- 2. 登记表在每个相关提交上的状态
    reg_cache = {}

    def reg(commit):
        if commit not in reg_cache:
            reg_cache[commit] = Registry(blobs.get(commit, PREM), blobs.get(commit, COVER))
        return reg_cache[commit]

    def protected_at(r):
        prot = set()
        for e in r.entries:
            for t in e["theorems"]:
                prot.add(resolve(t, universe))
        if r.hyp:
            for nm, body, cls, _ in r.hyp:
                for m in re.finditer(r"\.thm\s+``([\w.']+)", body):
                    prot.add(resolve(m.group(1), universe))
        return prot

    def lemmas_at(r):
        if r.lem is not None:
            return {resolve(nm, universe) for nm, _, _, _ in r.lem}, "lemmaTable"
        if r.exists:
            return {k for k in r.prem_decls}, "Premises.lean 的定理(lemmaTable 以前)"
        return set(), ""

    def row_of(rows, name):
        if not rows:
            return None
        for nm, body, cls, _ in rows:
            if resolve(nm, universe) == name:
                return body, cls
        return None

    reg_hist = [c for c in commits if any(p in (PREM, COVER) for _, _, p in c["files"])]
    reg_hist_m = [m for m in merges if any(
        git(repo, "diff", "--name-only", p, m["h"], "--", PREM, COVER).strip() for p in m["parents"])]

    tracked = {}
    cur = json.load(open(os.path.join(repo, "models", "premise_cover.json"), encoding="utf-8"))
    for t in cur["theorems"]:
        tracked.setdefault(t["name"], set()).add("protected")
    for t in cur["lemmas"]:
        tracked.setdefault(t["name"], set()).add("lemma")
    for t in cur["dse_proofs"]:
        tracked.setdefault(t["name"], set()).add("dseProof")
        for b in t["bridges"]:
            tracked.setdefault(b, set()).add("bridge")
    for c in reg_hist + reg_hist_m:
        r = reg(c["h"])
        for nm in protected_at(r):
            tracked.setdefault(nm, set()).add("protected")
        ls, _ = lemmas_at(r)
        for nm in ls:
            tracked.setdefault(nm, set()).add("lemma")
        for e in r.entries:
            for d in e["dseProof"]:
                tracked.setdefault(resolve(d, universe), set()).add("dseProof")
    cur_hyps = {t["name"]: t["hyps"] for t in cur["theorems"] + cur["lemmas"] + cur["dse_proofs"]}

    # --- 3. 现在的自检:解析出来的 Prop 假设 == premise_cover.json
    selfcheck = []
    for nm, hy in sorted(cur_hyps.items()):
        if nm not in head_decls:
            selfcheck.append({"name": nm, "ok": None, "note": "仓库外(核心库)" if nm.startswith("Nat.") else "没找到声明"})
            continue
        ph, _ = prop_hyps(head_decls[nm][1])
        ok = [n for n, _ in ph] == [h["name"] for h in hy]
        selfcheck.append({"name": nm, "ok": ok, "parsed": [n for n, _ in ph], "json": [h["name"] for h in hy]})

    # --- 4. 假设列表的变化
    events = []

    def classes_for(name, r, rows_kind):
        rows = r.hyp if rows_kind == "thm" else r.lem
        rw = row_of(rows, name)
        if rw is None and rows_kind == "thm":
            rw = row_of(r.dsehyp, name)
        return (rw[1] if rw else None), (rw[0] if rw else None)

    def cur_class(name, h):
        if h is None:
            return "?"
        for x in cur_hyps.get(name, []):
            if x["name"] == h[0] and h[0] != "a":
                return x["class"]
        for x in cur_hyps.get(name, []):
            if norm(x["type"]) == h[1]:
                return x["class"]
        return CLASS_HINTS.get((name.split(".")[-1], h[0]), "?")

    def analyse(c, name, old_h, new_h, merge=False):
        po, co = prop_hyps(old_h)
        pn, cn = prop_hyps(new_h)
        ops = hyp_diff(po, pn)
        concl_changed = co != cn
        renamed = (not ops) and [n for n, _ in po] != [n for n, _ in pn]
        if not ops and not (concl_changed and "lemma" in tracked.get(name, ())):
            return None
        par = c["parents"][0] if c["parents"] else None
        rc, rp = reg(c["h"]), (reg(par) if par else Registry(None, None))
        prot_c, prot_p = protected_at(rc), protected_at(rp)
        lem_c, _ = lemmas_at(rc)
        lem_p, _ = lemmas_at(rp)
        role = []
        if name in prot_c or name in prot_p:
            role.append("protected")
        if name in lem_c or name in lem_p:
            role.append("lemma")
        if not role:
            role.append("not_yet_protected")
        kind = "lemma" if ("lemma" in role and "protected" not in role) else "thm"
        cls_new, row_new = classes_for(name, rc, kind)
        cls_old, row_old = classes_for(name, rp, kind)
        table_updated = (row_new != row_old) if (rc.hyp is not None or rp.hyp is not None) else None
        if cls_new is None and cls_old is None:
            cls_new = [cur_class(name, h) for h in pn]
            cls_old = [cur_class(name, h) for h in po]
            cls_src = "现在的 premise_cover.json(按假设名 / 类型对上)"
        else:
            cls_new = cls_new or []
            cls_old = cls_old or []
            cls_src = "当时的分类表"
        changed = []
        for op, io, jn, o, nw in ops:
            cl = cls_new[jn] if (jn is not None and jn < len(cls_new)) else \
                (cls_old[io] if (io is not None and io < len(cls_old)) else "?")
            changed.append({"op": op, "old": list(o) if o else None, "new": list(nw) if nw else None, "class": cl})
        hit, why = would_flag(ops, len(po), len(pn), cls_new, cls_old, kind, guard_ok) if ops else (False, "")
        ev = {
            "commit": c["h"][:8], "date": c["date"], "subject": c["subj"][:120], "merge": merge,
            "name": name, "role": role, "kinds": sorted(tracked.get(name, ())),
            "hyp_count": [len(po), len(pn)], "changes": changed, "binder_rename_only": renamed,
            "conclusion_changed": concl_changed,
            "conclusion": [co, cn] if concl_changed else None,
            "checker_present": rc.checker, "table_updated_same_commit": table_updated,
            "class_source": cls_src,
            "rule_hit": hit, "rule_reason": why,
        }
        if not ops:
            ev["type"] = "lemma_conclusion_only"
            ev["verdict"] = ("checked: isDefEq 重新比对引用它的定理假设" if rc.checker else
                             "current checker would re-match theorem hypotheses against it by isDefEq")
        else:
            ev["type"] = "hypothesis_list"
            if "not_yet_protected" in role:
                ev["verdict"] = "not_protected_then" + ("(现在的检查器规则下:会报)" if hit else "(现在的检查器规则下:不报)")
            elif rc.checker:
                ev["verdict"] = "flagged_by_checker" if hit else "passed_checker_unflagged"
            else:
                ev["verdict"] = "would_flag" if hit else "not_flaggable"
        return ev

    for c in commits:
        before, after = per_commit[c["h"]]
        for name in sorted(tracked):
            b = before.get(name)
            af = after.get(name)
            if b and af and b[1] != af[1]:
                ev = analyse(c, name, b[1], af[1])
                if ev:
                    ev["file"] = af[0]
                    events.append(ev)
            elif b and not af:
                rp = reg(c["parents"][0])
                rc = reg(c["h"])
                events.append({"commit": c["h"][:8], "date": c["date"], "subject": c["subj"][:120], "name": name,
                               "type": "declaration_removed", "file": b[0],
                               "role": [x for x, s in (("protected", protected_at(rp)), ("lemma", lemmas_at(rp)[0])) if name in s]
                               or ["not_yet_protected"],
                               "checker_present": rc.checker,
                               "note": "名字字面量(登记表 theorems / 分类表)在删掉以后编不过;f348f1e3 起登记表就用 ``名字" if
                               name in protected_at(rp) or name in lemmas_at(rp)[0] else ""})
            elif af and not b and c["parents"]:
                pass   # 新加的声明:不是改动
    # 合并时解决冲突改出来的(和每个父提交都不同)
    for m in merges:
        diffs = []
        for p in m["parents"]:
            fs = git(repo, "diff", "--name-only", p, m["h"], "--", FORMAL).split()
            diffs.append(set(f for f in fs if f.endswith(".lean") and not f.startswith(EXCLUDE)))
        common = set.intersection(*diffs) if diffs else set()
        for f in common:
            dm = decls(m["h"], f)
            dps = [decls(p, f) for p in m["parents"]]
            for name in tracked:
                if name in dm and all(name in dp and dp[name] != dm[name] for dp in dps):
                    ev = analyse(m, name, dps[0][name], dm[name], merge=True)
                    if ev:
                        ev["file"] = f
                        ev["note"] = "合并时改的(和每个父提交都不同)"
                        events.append(ev)

    # --- 5. 登记表层面的事件
    reg_events = []

    def reg_delta(rn, ro):
        d = {}
        ids_n = [e["id"] for e in rn.entries]
        ids_o = [e["id"] for e in ro.entries]
        d["entries_added"] = [i for i in ids_n if i not in ids_o]
        d["entries_removed"] = [i for i in ids_o if i not in ids_n]
        en = {e["id"]: e for e in rn.entries}
        eo = {e["id"]: e for e in ro.entries}
        pc = []
        for i in ids_n:
            if i in eo:
                a1, b1 = eo[i]["pred"], en[i]["pred"]
                if a1 != b1:
                    pc.append({"id": i, "pred": [a1, b1], "why": "谓词常量换了"})
                elif b1 and ro.preds.get(a1) != rn.preds.get(b1):
                    pc.append({"id": i, "pred": [a1, b1], "why": "谓词定义改了",
                               "old": ro.preds.get(a1), "new": rn.preds.get(b1)})
        d["predicates_changed"] = pc
        th = []
        for i in ids_n:
            o = {resolve(x, universe) for x in eo.get(i, {"theorems": []})["theorems"]}
            n = {resolve(x, universe) for x in en[i]["theorems"]}
            if i in eo and o != n:
                th.append({"id": i, "added": sorted(n - o), "removed": sorted(o - n)})
        d["entry_theorems_changed"] = th
        ln, _ = lemmas_at(rn)
        lo, _ = lemmas_at(ro)
        # lemmaTable 第一次出现那一提交:比较的口径从「Premises.lean 的定理」换成 lemmaTable,另记
        if (rn.lem is None) == (ro.lem is None):
            d["lemmas_added"] = sorted(ln - lo)
            d["lemmas_removed"] = sorted(lo - ln)
        else:
            d["lemmas_added"] = sorted(ln - lo)
            d["lemmas_removed"] = sorted(lo - ln)
            d["lemma_basis_changed"] = "lemmaTable 第一次出现:左边是 Premises.lean 的定理声明,右边是 lemmaTable"
        hn = {resolve(x[0], universe): x[1] for x in (rn.hyp or [])}
        ho = {resolve(x[0], universe): x[1] for x in (ro.hyp or [])}
        d["hypTable_rows_added"] = sorted(set(hn) - set(ho))
        d["hypTable_rows_removed"] = sorted(set(ho) - set(hn))
        d["hypTable_rows_changed"] = sorted(k for k in hn if k in ho and hn[k] != ho[k])
        mn = {resolve(x[0], universe): x[1] for x in (rn.lem or [])}
        mo = {resolve(x[0], universe): x[1] for x in (ro.lem or [])}
        d["lemmaTable_rows_changed"] = sorted(k for k in mn if k in mo and mn[k] != mo[k])
        for key, rows_n, rows_o in (("dseHypTable", rn.dsehyp, ro.dsehyp), ("bridgeTable", rn.bridge, ro.bridge),
                                    ("pinTable", rn.pin, ro.pin)):
            bn = {resolve(x[0], universe): x[1] for x in (rows_n or [])}
            bo = {resolve(x[0], universe): x[1] for x in (rows_o or [])}
            d[key + "_rows_added"] = sorted(set(bn) - set(bo))
            d[key + "_rows_removed"] = sorted(set(bo) - set(bn))
            d[key + "_rows_changed"] = sorted(k for k in bn if k in bo and bn[k] != bo[k])
        return d

    def snapshot(commit):
        """一个提交上的计数,加规则 4 的静态重放:有谓词的项,有没有一条 Premises / PremiseCover 里的定理以
        「<谓词>.eval … = true」为假设(没有 = 现在的检查器报「有谓词,但没有连接引理」;有的话检查器还要核对它接上了定理,
        这里不核对)。另数被保护定理的 Prop 假设(按那个提交上的定理头解析)。"""
        r = reg(commit)
        decl_all = dict(r.prem_decls)
        decl_all.update(r.cover_decls)
        hyp_texts = {k: " ".join(t for _, t in prop_hyps(v)[0]) for k, v in decl_all.items()}
        no_lemma = []
        for e in r.entries:
            if e["pred"] and not any(re.search(r"\b%s\.eval\b" % re.escape(e["pred"]), t) for t in hyp_texts.values()):
                no_lemma.append(e["id"])
        prot = protected_at(r)
        nh, missing = 0, []
        for nm in sorted(prot):
            f = (head_decls.get(nm) or (None,))[0]
            hdr = decls(commit, f).get(nm) if f else None
            if hdr is None:
                missing.append(nm)
                continue
            nh += len(prop_hyps(hdr)[0])
        lem, _ = lemmas_at(r)
        # struct 行引用的定理(检查器只查它们存在):它们自己的 Prop 假设没人逐条归类
        struct_refs = []
        for rows in (r.hyp or [], r.lem or []):
            for nm, _, cls, items in rows:
                for it in items:
                    if not it.startswith(".struct"):
                        continue
                    for ref in REF_RE.findall(it):
                        full = resolve(ref, universe)
                        f = (head_decls.get(full) or (None,))[0]
                        hdr = decls(commit, f).get(full) if f else None
                        hy = [t for _, t in prop_hyps(hdr)[0]] if hdr else None
                        struct_refs.append({"row": resolve(nm, universe), "ref": full, "ref_prop_hyps": hy})
        return {"entries": len(r.entries), "with_pred": sum(1 for e in r.entries if e["pred"]),
                "protected_theorems": len(prot), "protected_prop_hyps": nh,
                "protected_not_in_repo": missing, "lemmas": len(lem),
                "lemma_basis": "lemmaTable" if r.lem is not None else ("Premises.lean 的定理声明" if r.exists else ""),
                "checker": r.checker, "rule4_entries_without_lemma": no_lemma,
                "struct_refs_with_hyps": [x for x in struct_refs if x["ref_prop_hyps"]]}

    for c in reg_hist:
        par = c["parents"][0] if c["parents"] else None
        rc, rp = reg(c["h"]), (reg(par) if par else Registry(None, None))
        d = {"commit": c["h"][:8], "date": c["date"], "subject": c["subj"][:120], "merge": False}
        d.update(reg_delta(rc, rp))
        d["before"] = snapshot(par) if par else None
        d["after"] = snapshot(c["h"])
        reg_events.append(d)
    quiet_merges = []
    for m in reg_hist_m:
        rc = reg(m["h"])
        ds = [reg_delta(rc, reg(p)) for p in m["parents"]]
        d = {"commit": m["h"][:8], "date": m["date"], "subject": m["subj"][:120], "merge": True,
             "note": "合并:只留和每个父提交比都有的变化(冲突解决里改的)"}
        nonempty = False
        for k in ds[0]:
            if isinstance(ds[0][k], list):
                vals = [json.dumps(x, sort_keys=True, ensure_ascii=False) for x in ds[0][k]]
                d[k] = [json.loads(v) for v in vals if all(v in [json.dumps(y, sort_keys=True, ensure_ascii=False)
                                                                for y in dd[k]] for dd in ds[1:])]
                nonempty = nonempty or bool(d[k])
        if nonempty:
            d["after"] = snapshot(m["h"])
            reg_events.append(d)
        else:
            quiet_merges.append(m["h"][:8])
    head_snapshot = snapshot(head)

    # owner 点名的三件事:从上面自动抽出的证据
    def ev_at(commit, names=None):
        return ["%s %s %s" % (e["name"], e["type"], e.get("verdict", "")) for e in events
                if e["commit"] == commit and (names is None or e["name"] in names)]
    re_ = {d["commit"]: d for d in reg_events}
    wt_hist = [e for e in events if e["name"] == "Aivado.GemmSched.wt_addr_lt_depth"]
    NOTES["E_17_19"]["evidence"] = {
        "rule4_replay_at_parent_4d211794": re_.get("0b8a10f8", {}).get("before", {}).get("rule4_entries_without_lemma"),
        "rule4_replay_after": re_.get("0b8a10f8", {}).get("after", {}).get("rule4_entries_without_lemma"),
        "entries_added": re_.get("0b8a10f8", {}).get("entries_added"),
        "before": re_.get("0b8a10f8", {}).get("before"), "after": re_.get("0b8a10f8", {}).get("after")}
    NOTES["E_M_pos"]["evidence"] = {
        "hypothesis_list_events_for_wt_addr_lt_depth_in_all_history": len(wt_hist),
        "hypTable_rows_changed": re_.get("fcacea92", {}).get("hypTable_rows_changed"),
        "entry_theorems_changed": re_.get("fcacea92", {}).get("entry_theorems_changed"),
        "hypTable_rows_added": re_.get("fcacea92", {}).get("hypTable_rows_added")}
    NOTES["E_wt_bits"]["evidence"] = {
        "events": ev_at("d533df69"),
        "predicates_changed": re_.get("d533df69", {}).get("predicates_changed"),
        "hypTable_rows_changed": re_.get("d533df69", {}).get("hypTable_rows_changed"),
        "lemmaTable_rows_changed": re_.get("d533df69", {}).get("lemmaTable_rows_changed"),
        "lemmas_removed": re_.get("d533df69", {}).get("lemmas_removed")}
    blobs.close()

    # --- 6. 汇总
    hyp_ev = [e for e in events if e.get("type") == "hypothesis_list" and not e["binder_rename_only"]]
    summ = {
        "hypothesis_list_changes": len(hyp_ev),
        "of_protected_theorems": sum(1 for e in hyp_ev if "protected" in e["role"]),
        "of_connection_lemmas": sum(1 for e in hyp_ev if "lemma" in e["role"] and "protected" not in e["role"]),
        "of_not_yet_protected": sum(1 for e in hyp_ev if e["role"] == ["not_yet_protected"]),
        "by_verdict": {},
        "lemma_conclusion_only": sum(1 for e in events if e.get("type") == "lemma_conclusion_only"),
        "declarations_removed": sum(1 for e in events if e.get("type") == "declaration_removed"),
        "selfcheck_parse_ok": "%d/%d" % (sum(1 for x in selfcheck if x["ok"]), sum(1 for x in selfcheck if x["ok"] is not None)),
        "commits_scanned": len(commits), "merges_scanned": len(merges), "tracked_names": len(tracked),
        "registry_commits": len([d for d in reg_events if not d["merge"]]),
        "registry_merges_with_resolution_changes": len([d for d in reg_events if d["merge"]]),
        "registry_merges_without_changes": len(quiet_merges),
        "head": head_snapshot,
    }
    for e in hyp_ev:
        summ["by_verdict"][e["verdict"]] = summ["by_verdict"].get(e["verdict"], 0) + 1
    out = {
        "generator": "formal/secondgen/premise_history.py (read-only git replay); do not edit",
        "head": head[:8], "summary": summ, "owner_events": NOTES,
        "events": events, "registry_events": reg_events, "quiet_registry_merges": quiet_merges,
        "selfcheck": selfcheck,
        "tracked": {k: sorted(v) for k, v in sorted(tracked.items())},
    }
    if a.json:
        with open(a.json, "w", encoding="utf-8", newline="\n") as f:
            json.dump(out, f, ensure_ascii=False, indent=1)
            f.write("\n")
    so = sys.stdout
    try:
        so.reconfigure(encoding="utf-8")
    except Exception:
        pass
    print("head %s, %d commits + %d merges, %d tracked names, %.1f s" %
          (head[:8], len(commits), len(merges), len(tracked), time.time() - t0))
    print("parse self-check at HEAD:", summ["selfcheck_parse_ok"])
    for x in selfcheck:
        if x["ok"] is False:
            print("  MISMATCH", x["name"], x["parsed"], x["json"])
    for e in events:
        if e.get("type") == "declaration_removed":
            print("%s %s REMOVED %s %s" % (e["commit"], e["date"], e["name"], e["role"]))
            continue
        print("%s %s %-40s %-18s %s n=%s chk=%s tbl=%s %s" % (
            e["commit"], e["date"], e["name"][-40:], e["type"], ",".join(e["role"]), e["hyp_count"],
            int(e["checker_present"]), e["table_updated_same_commit"], e.get("verdict", "")))
        for ch in e.get("changes", []):
            print("      %-9s [%s] %s -> %s" % (ch["op"], ch["class"], ch["old"], ch["new"]))
    print(json.dumps(summ, ensure_ascii=False))


if __name__ == "__main__":
    main()
