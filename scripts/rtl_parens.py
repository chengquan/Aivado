#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""rtl_parens.py —— 去掉「只包着一个名字或一个数字」的多余括号。会改代码 token,所以单独一个工具、单独证明。

    python scripts/rtl_parens.py plan  [路径…]            只列出会去掉哪些括号,不写盘
    python scripts/rtl_parens.py apply [路径…]            写盘(每个文件写之前先自检,不过就不写)
    python scripts/rtl_parens.py verify <旧提交> [路径…]   独立复核:工作区与 <旧提交> 相比,代码上只少了这种括号

不给路径 = src/operator 下全部 .v / .sv / .vh,生成器的产物除外(与 rtl_format.py 同一份清单);
plan / apply 不给路径时还跳过仿真台(*/tb/)和外设模型(common/04_Perip)—— 它们不进综合,网表指纹证不到。

去的是这种(多半是宏改成参数之后留下的,`(`AXI_BURST_LEN)` 需要括号,`(AXI_BURST_LEN)` 不需要):
    w_burst_cnt_bias <= w_burst_cnt_bias + (AXI_BURST_LEN) * (PIXEL_DATA_BYTES);
    s0_elem[i] = s0_dat_dat[(MAX_BN_DW)*i+:(MAX_BN_DW)];
    output [(MAX_DW2)*2-1:0] dat_o
    {(TOUT){1'b0}}
 ->
    w_burst_cnt_bias <= w_burst_cnt_bias + AXI_BURST_LEN * PIXEL_DATA_BYTES;
    s0_elem[i] = s0_dat_dat[MAX_BN_DW*i+:MAX_BN_DW];
    output [MAX_DW2*2-1:0] dat_o
    {TOUT{1'b0}}

为什么可以去:Verilog 里一个标识符或一个数字本身就是「初等量」(primary),结合得比任何运算符都紧;
给它套一层括号不改变表达式树,也不改变位宽和符号的推断(括号不构成自决定上下文)。

只在下面的条件全满足时才去,其余一律不动:
  · 括号里恰好一个 token:普通标识符(不是关键字、不是 `宏、不是 $系统函数)或一个数字。
    宏不去 —— `(`Tout)*2` 里的括号挡着宏展开出来的运算符,不能去。
  · 左括号的前一个 token 是运算符或 `(` `[` `{` `,` `=` 之类(白名单)。前面是标识符 / 关键字 / `)` / `]` / `#` / `@` / `'`
    的都不去 —— 那是函数调用、例化的端口连接、if (x)、#(N)、@(x)、类型转换,括号是语法的一部分。
  · 右括号的后一个 token 不是 `'` `(` `[`;是 `{` 时只有「左括号前面也是 `{`」才去(重复拼接 `{(N){...}}`)。
  · 不在 `define 及其续行里,不在含块注释的行里。

自检(apply 逐文件做):新文本重新分词得到的 token 流 == 旧 token 流去掉那些括号;注释和行数不变。
(重新分词能抓到「去掉括号后两个 token 粘成一个」的情况。)
这只证明「改动恰好是这种括号」。电路没变另外用综合网表指纹证(scripts/rtl_netlist_sig.tcl + rtl_netlist_cmp.py),
仿真回归和 lint 照跑。去完之后跑一遍 rtl_format.py apply 把列重新对齐。
"""
from __future__ import print_function
import io
import os
import re
import subprocess
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import rtl_format as F     # noqa: E402  (用它的词法、文件清单、读文件)

KEYWORDS = frozenset("""always and assign automatic begin buf bufif0 bufif1 case casex casez cell cmos config deassign default
defparam design disable edge else end endcase endconfig endfunction endgenerate endmodule endprimitive endspecify endtable
endtask event for force forever fork function generate genvar highz0 highz1 if ifnone incdir include initial inout input
instance integer join large liblist library localparam macromodule medium module nand negedge nmos nor noshowcancelled not
notif0 notif1 or output parameter pmos posedge primitive pull0 pull1 pulldown pullup pulsestyle_onevent pulsestyle_ondetect
rcmos real realtime reg release repeat rnmos rpmos rtran rtranif0 rtranif1 scalared showcancelled signed small specify
specparam strong0 strong1 supply0 supply1 table task time tran tranif0 tranif1 tri tri0 tri1 triand trior trireg unsigned
use uwire vectored wait wand weak0 weak1 while wire wor xnor xor logic bit int byte shortint longint unique priority return
inside iff this super null new""".split())
IDENT = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*$", re.ASCII)
NUMBER = re.compile(r"^(\d[\d_]*|\d[\d_]*'[sS]?[bBoOdDhH][0-9a-fA-FxXzZ_?]+|'[sS]?[bBoOdDhH][0-9a-fA-FxXzZ_?]+)$", re.ASCII)
SAFE_PREV = frozenset(("(", "[", "{", ",", "=", "<=", "?", ":", "+:", "-:",
                       "+", "-", "*", "/", "%", "**", "&", "|", "^", "~^", "^~", "~", "!", "~&", "~|",
                       "&&", "||", "==", "!=", "===", "!==", "<", ">", ">=", "<<", ">>", "<<<", ">>>"))
BAD_NEXT = frozenset(("'", "(", "["))


def tokens_with_pos(text):
    """[(token, 起, 止, 行号)],只含代码;字符串算一个 token。另返回不许碰的行号集合。"""
    import bisect
    offs, pos = [], 0
    for ln in text.split("\n"):
        offs.append(pos); pos += len(ln) + 1
    toks, pinned = [], set()
    for kind, a, b in F.segments(text):
        la = bisect.bisect_right(offs, a) - 1
        if kind == "comment":
            if text.startswith("/*", a):
                pinned.update(range(la, bisect.bisect_right(offs, max(a, b - 1))))
            continue
        if kind == "string":
            toks.append((text[a:b], a, b, la)); continue
        for m in F.TOKEN.finditer(text, a, b):
            toks.append((m.group(0), m.start(), m.end(), bisect.bisect_right(offs, m.start()) - 1))
    in_define = False
    for k, ln in enumerate(text.split("\n")):
        body = ln.strip(" \t\r")
        if in_define or body.startswith("`define"):
            pinned.add(k)
        in_define = (in_define or body.startswith("`define")) and body.endswith("\\")
    return toks, pinned


def find_sites(text):
    """返回 [(左括号的 token 下标, 行号)]。"""
    T, pinned = tokens_with_pos(text)
    sites, n, i = [], len(T), 1
    while i + 3 < n + 1 and i + 2 < n:
        if T[i][0] == "(" and T[i + 2][0] == ")":
            x, prev = T[i + 1][0], T[i - 1][0]
            nxt = T[i + 3][0] if i + 3 < n else None
            ok = ((IDENT.match(x) and x not in KEYWORDS) or NUMBER.match(x)) and prev in SAFE_PREV and nxt is not None
            if ok and nxt in BAD_NEXT:
                ok = False
            if ok and nxt == "{" and prev != "{":
                ok = False
            if ok and (T[i][3] in pinned or T[i + 2][3] in pinned or T[i][3] != T[i + 2][3]):
                ok = False
            if ok:
                sites.append((i, T[i][3]))
                i += 3
                continue
        i += 1
    return T, sites


def strip_parens(text):
    T, sites = find_sites(text)
    if not sites:
        return text, 0, T, sites
    drop = []
    for i, _ in sites:
        drop.append((T[i][1], T[i][2])); drop.append((T[i + 2][1], T[i + 2][2]))
    out, last = [], 0
    for a, b in sorted(drop):
        out.append(text[last:a]); last = b
    out.append(text[last:])
    return "".join(out), len(sites), T, sites


def check_pair(old, new):
    """独立复核:new 的 token 流 == old 的 token 流去掉若干对「合规的」括号。返回 (去掉的对数, 错误列表)。
    不看 old 是怎么变成 new 的,只拿两份 token 流做对齐。"""
    To = [t for t in tokens_with_pos(old)[0]]
    Tn = [t[0] for t in tokens_with_pos(new)[0]]
    _, sites = find_sites(old)
    legal = set(i for i, _ in sites)
    i = j = removed = 0
    errs = []
    while i < len(To):
        if j < len(Tn) and To[i][0] == Tn[j]:
            # 两边一样。但如果这里正好是一对合规括号而 new 里也留着,照样往下走(没去也算对)。
            i += 1; j += 1; continue
        if i in legal and j < len(Tn) and To[i + 1][0] == Tn[j]:
            removed += 1; i += 3; j += 1; continue
        errs.append("第 %d 行附近对不上:旧 %r / 新 %r" % (To[i][3] + 1, " ".join(t[0] for t in To[i:i + 5]), " ".join(Tn[j:j + 5])))
        break
    if not errs and j != len(Tn):
        errs.append("新文本末尾多出 token:%r" % " ".join(Tn[j:j + 5]))
    if F.comment_text(old) != F.comment_text(new):
        errs.append("注释文字变了")
    if old.count("\n") != new.count("\n"):
        errs.append("行数变了")
    return removed, errs


def main(argv):
    try:
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    except Exception:
        pass
    if len(argv) < 2 or argv[1] not in ("plan", "apply", "verify"):
        print(__doc__); return 2
    mode = argv[1]
    if mode == "verify":
        rev, files = argv[2], F.targets(argv[3:])
        total = bad = changed = 0
        for rel in files:
            try:
                old = subprocess.check_output(["git", "show", "%s:%s" % (rev, rel)], cwd=F.ROOT, stderr=subprocess.DEVNULL).decode("latin-1")
            except subprocess.CalledProcessError:
                continue
            new = F.load(rel)
            if F.code_tokens(old) == F.code_tokens(new):
                continue
            changed += 1
            k, errs = check_pair(old, new)
            total += k
            if errs:
                bad += 1; print("  [不符] %s: %s" % (rel, ";".join(errs)))
        print("verify vs %s: %d 个文件的代码 token 有变化,共少了 %d 对括号;不符合规则的文件 %d 个" % (rev, changed, total, bad))
        return 1 if bad else 0
    total = nfiles = bad = 0
    for rel in F.targets(argv[2:]):
        if not argv[2:] and ("/tb/" in rel or "/common/04_Perip/" in rel):
            continue                     # 仿真台和外设模型不进综合,网表指纹证不到它们;不给路径时跳过
        old = F.load(rel)
        new, k, T, sites = strip_parens(old)
        if not k:
            continue
        k2, errs = check_pair(old, new)
        if errs or k2 != k:
            bad += 1; print("  [拒绝] %s: %s" % (rel, ";".join(errs) or "对数不一致 %d/%d" % (k, k2))); continue
        nfiles += 1; total += k
        if mode == "plan":
            lines = old.split("\n")
            for i, ln in sites:
                print("  %s:%d  (%s)   %s" % (rel, ln + 1, T[i + 1][0], lines[ln].strip(" \t")[:100]))
        else:
            with io.open(os.path.join(F.ROOT, rel), "wb") as f:
                f.write(new.encode("latin-1"))
    print("%s: %d 个文件、%d 对括号%s;自检不过而没动的 %d 个" % (mode, nfiles, total, "已去掉" if mode == "apply" else "会去掉", bad))
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
