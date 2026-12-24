#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""rtl_format.py —— 加速器 RTL 的保守排版:只动空白,不动任何代码 token、注释文字和行号。

    python scripts/rtl_format.py check [路径…]     只报告会改哪些文件、各改几行,不写盘
    python scripts/rtl_format.py apply [路径…]     写盘(每个文件写之前先过下面的自检,不过就不写)
    python scripts/rtl_format.py show  <文件>      把排版后的全文打到标准输出(不写盘)

不给路径 = src/operator 下全部 .v / .sv / .vh,生成器的两份镜像输出除外。

做的事(每一条都是行内的,一行还是一行,所以别处按「文件:行号」的引用不会失效):
  1. 行首和行内的 tab 换成 4 格对齐的空格;去掉行尾空白;文件末尾只留一个换行。
  2. 声明行拆成几列再拼回去:
         input [TIN*MAX_DAT_DW-1:0]dat,      ->   input  [TIN*MAX_DAT_DW-1:0] dat,
     相邻的同类声明(端口 / 线网 / 参数)各列对齐,行尾注释对齐。
  3. 例化的端口连接 `.name(expr)` 对齐左括号,去掉括号里两端的填充空格,行尾注释对齐。
  4. `assign a=b;` 的第一个顶层 `=` 两边各留一个空格;`always@(` -> `always @(`。
  5. 行注释 `//xxx` -> `// xxx`(分隔线、工具指令形式的注释不动)。
  6. 运算符两边补空格(只在两个 token 紧挨着的地方补一格,原来有几格就留几格):
         if(cnt==Kx-1) cnt<='d0; else cnt<=cnt+'d1;   ->   if (cnt == Kx - 1) cnt <= 'd0; else cnt <= cnt + 'd1;
         assign y = sel?{a,b}:c&d;                    ->   assign y = sel ? {a, b} : c & d;
     二元运算符、赋值号、三目的 ? 和 :、逗号和分号的后面、if / for / case 与左括号之间、case 标号的冒号后面。
     一元运算符(~a、&bus、-1)不动。方括号里(位宽、下标、位选)和重复拼接的次数 `{N{...}}` 里不补,保持紧凑。
     补了空格之后:续行跟着它原来对着的那个 token 右移;上下相邻几行手排的对齐(几行的 `<=` 对在同一列)
     重新对齐;行尾注释原来排在同一列的仍排在同一列。
  7. always / initial 的语句体缩进一级(只处理「语句体另起一行、与 always 顶格、不是 begin」这种写法,
     整段语句每一行右移 4 格;`always @(...)` 换行再写 `begin ... end` 的写法不动)。

不做的事:不拆行并行,不收窄已有的空格,不动 `define 及其续行,不动含块注释 /* */ 的行、跨行的声明、
含字符串的行。含 (* 属性 *)、++ / -- 的行不补运算符空格。认不出来的行原样留着。

自检(apply 时逐文件做,任何一条不过就拒绝写那个文件):
  · 代码 token 流与原文相同(多字符运算符、带进制的数字各算一个 token,所以 `<=` 被拆成 `< =` 会被抓到);
  · 两边各自只删掉 ASCII 空格和 tab 之后逐字节相同(按字节比;注释里的汉字因此一个字节都不会变);
  · 行数不变(只允许少掉文件末尾的空行);`define 及续行逐字节不变。
事后还可以用仓库里已有的独立检查再证一遍:
    python scripts/rtl_rename.py comment-only <排版前的提交> src/operator
    git diff -w --stat <排版前的提交> -- src/operator        # 应当只剩文件末尾空行的差别
"""
from __future__ import print_function
import io
import os
import re
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
DEFAULT_ROOT = "src/operator"
EXTS = (".v", ".sv", ".vh", ".svh")
#   生成器的产物不排版(排了就与生成器输出不一致,scripts/check_generated_artifacts.py 会 FAIL;要改样子去改生成器)
GENERATED = ("src/operator/top/aivado_acc_flat_fuse.v", "src/operator/top/aivado_acc_flat_pc.v",
             "src/operator/common/misc/common_misc_wt_ecc40_dec.v", "src/operator/common/misc/common_misc_wt_ecc_fp16_dec.v")
TAB = 4


def RX(pattern, flags=0):
    """所有正则都只认 ASCII 空白。文件按 latin-1 读,UTF-8 汉字里的 0x85 / 0xA0 字节在 Python 的
    Unicode 语义下算「空白」—— 一旦被 strip() 或正则的空白类吃掉,注释里的汉字就坏了
    (所以全文的 strip 也都写明了只去空格和 tab)。"""
    return re.compile(pattern, flags | re.ASCII)

DIR_KW = ("input", "output", "inout")
NET_KW = ("wire", "reg", "logic", "tri", "wand", "wor")
PARAM_KW = ("parameter", "localparam")
MOD_KW = ("signed", "unsigned", "integer", "real", "var")
RANGE_CAP = 40      # 位宽文本超过这个长度的行不参与「位宽列」的对齐(免得把整组推得很远)
NAME_CAP = 32       # 名字列同理
CODE_CAP = 96       # 代码超过这个长度的行不参与「注释列」的对齐
TOOL_COMMENT = RX(r"//(synthesis|synopsys|pragma|verilator|vcs|coverage|lint|cadence|xilinx|vivado|altera)\b", re.I)
IDENT = r"[A-Za-z_][A-Za-z0-9_$]*"


# ------------------------------------------------------------------ 词法 -----
def segments(src):
    """(kind, start, end),kind = code / comment / string。"""
    out, i, n, code0 = [], 0, len(src), 0

    def flush(end):
        if end > code0:
            out.append(("code", code0, end))

    while i < n:
        if src.startswith("//", i):
            j = src.find("\n", i)
            j = n if j < 0 else j
            flush(i); out.append(("comment", i, j)); i = code0 = j
        elif src.startswith("/*", i):
            j = src.find("*/", i + 2)
            j = n if j < 0 else j + 2
            flush(i); out.append(("comment", i, j)); i = code0 = j
        elif src[i] == '"':
            j = i + 1
            while j < n and src[j] != '"' and src[j] != "\n":
                j += 2 if src[j] == "\\" else 1
            j = min(j + 1, n)
            flush(i); out.append(("string", i, j)); i = code0 = j
        else:
            i += 1
    flush(n)
    return out


TOKEN = RX(
    r"`?[A-Za-z_][A-Za-z0-9_$]*"                       # 标识符 / 关键字 / 宏
    r"|\\\S+"                                          # 转义标识符
    r"|\d[\w.]*(?:'[sS]?[bBoOdDhH][0-9a-fA-FxXzZ_?]+)?"  # 数字(含 8'hFF 这种紧挨着写的)
    r"|'[sS]?[bBoOdDhH][0-9a-fA-FxXzZ_?]+"             # 不带位宽的 'h0
    r"|<<<=|>>>=|===|!==|<<<|>>>|<<=|>>=|==|!=|<=|>=|&&|\|\||<<|>>|\*\*|~&|~\||~\^|\^~|->|\+:|-:|::|\+=|-=|\*=|/=|&=|\|=|\^=|%="
    r"|\S")


def code_tokens(src):
    out = []
    for kind, a, b in segments(src):
        if kind == "comment":
            continue
        if kind == "string":
            out.append(src[a:b]); continue
        out.extend(TOKEN.findall(src[a:b]))
    return out


def comment_text(src):
    return [re.sub(r"[ \t\r\n]+", "", src[a:b]) for kind, a, b in segments(src) if kind == "comment"]


# ------------------------------------------------------------- 行的拆分 -----
class Line(object):
    __slots__ = ("raw", "frozen", "indent", "code", "comment", "kind", "parts", "pre", "cont")

    def __init__(self, raw):
        self.raw = raw          # 不含换行
        self.frozen = False     # True = 一个字节都不动
        self.indent = 0
        self.code = ""          # 去掉缩进和行尾空白的代码部分
        self.comment = None     # 行尾的 // 注释(含 //),没有则 None
        self.kind = None        # port / net / param / conn / None
        self.parts = None
        self.pre = ""           # 原文里注释之前的那一段(tab 已展开,没去缩进),用来查原来的列号
        self.cont = False       # True = 上一行的语句没写完,这一行是它的续行


def split_lines(text):
    """按行拆开,同时标出每行哪些列是代码。块注释内部、含字符串的行、`define 及续行冻结。"""
    lines = text.split("\n")
    segs = segments(text)
    # 每行的起止偏移
    offs, pos = [], 0
    for ln in lines:
        offs.append(pos); pos += len(ln) + 1
    out = [Line(ln.rstrip("\r")) for ln in lines]
    has_cr = [ln.endswith("\r") for ln in lines]
    # 标记含块注释 / 字符串的行
    import bisect
    for kind, a, b in segs:
        if kind == "code":
            continue
        la = bisect.bisect_right(offs, a) - 1
        lb = bisect.bisect_right(offs, max(a, b - 1)) - 1
        if kind == "string" or text.startswith("/*", a):
            for k in range(la, lb + 1):
                out[k].frozen = True
        else:   # 行注释:记下它在这一行里的起始列
            out[la].comment = text[a:b].rstrip("\r")
            out[la].code = text[offs[la]:a]
    in_define = False
    for i, L in enumerate(out):
        if has_cr[i]:
            L.frozen = True
        body = L.raw
        stripped = body.lstrip(" \t")
        if in_define or re.match(r"`(define|include|timescale|undef|line|pragma|default_nettype|resetall|celldefine|endcelldefine)\b", stripped):
            L.frozen = True
            in_define = body.rstrip(" \t").endswith("\\")
            continue
        if L.frozen:
            continue
        if L.comment is None:
            L.code = body
        code = L.code.expandtabs(TAB)
        L.pre = code
        L.indent = len(code) - len(code.lstrip(" "))
        L.code = code.strip(" \t")
    return out


# ------------------------------------------------ 运算符两边的空格 -----
#   只在两个 token 紧挨着(中间一个空格都没有)的地方补一个空格;原来有几个空格就留几个,
#   所以作者手排的对齐不会被收窄。方括号里(位宽、下标、位选)和重复拼接的次数 `{N{...}}` 里不补,保持紧凑。
BIN_ALWAYS = frozenset(("<=", "==", "!=", "===", "!==", ">=", "&&", "||", "<<", ">>", "<<<", ">>>", "<", ">", "=",
                        "+=", "-=", "*=", "/=", "&=", "|=", "^=", "%=", "<<=", ">>=", "<<<=", ">>>="))
BIN_MAYBE = frozenset(("&", "|", "^", "~^", "^~", "+", "-", "*", "/", "%", "**"))   # 前面是操作数才是二元的
PAREN_KW = frozenset(("if", "for", "while", "case", "casez", "casex", "repeat", "wait"))
#   含这些写法的行整行不补空格:(* 属性 *)、++ / --、SVA 的 ## |-> |=>、:= :/、=> *>、'{、带指数的实数。
#   它们要么是「拆开就变成另一个 token」的多字符记号(本脚本的词法没有单独认它们),要么极少见,不值得冒险。
EXOTIC = RX(r"\(\*(?!\s*\))|(?<!\()\*\)|\+\+|--|##|:=|:/|=>|\*>|->|'\{|\d[eE][-+]")


def is_operand_end(tok):
    """tok 能不能是一个操作数的结尾(标识符 / 数字 / 宏 / 右括号)。"""
    if not tok:
        return False
    if tok in (")", "]", "}"):
        return True
    c = tok[0]
    return (c.isalnum() and c.isascii()) or c in "_`'\\"


INDENT_ALWAYS = True   # always 语句体缩进一级(第 7 条)
SPACE_OPS = True       # 一次性修复续行缩进时临时关掉(只挪续行,不补空格),平时恒为 True


class OpState(object):
    """跨行的状态:括号栈(每层记着还没配上 `:` 的 `?` 的个数)、上一个 token。"""

    def __init__(self):
        self.reset()

    def reset(self):
        self.stack = [["", 0]]
        self.last = None
        self.last_was_tern_colon = False


def space_ops(code, st):
    """给一行代码补运算符两边的空格。返回 (新代码, 这一行是不是上一行的续行)。"""
    toks = [(m.group(0), m.start(), m.end()) for m in TOKEN.finditer(code)]
    if not toks:
        return code, False
    first = toks[0][0]
    if first in ("module", "endmodule", "assign", "always", "always_ff", "always_comb", "initial",
                 "generate", "endgenerate", "function", "endfunction", "task", "endtask") or first.startswith("`"):
        st.reset()                       # 语句的开头:重新同步(防止 `ifdef 里半截括号把状态带歪)
    cont = st.last is not None and (
        len(st.stack) > 1 or st.last in BIN_ALWAYS or st.last in BIN_MAYBE or st.last in ("?", ",")
        or st.last_was_tern_colon
        or first in BIN_ALWAYS or first in BIN_MAYBE or first == "?"
        or (first == ":" and st.stack[-1][1] > 0))
    quiet = bool(EXOTIC.search(code))
    n = len(toks)
    base_depth = len(st.stack)
    lead_comma = first == ","            # `,.a(x) ,.b(y)` 这种逗号打头的写法:这一行顶层的逗号都不动
    # 重复拼接的次数:`{` 之后、同一层的下一个 `{` 之前的那几个 token
    tight = [False] * n
    for i, (t, _, _) in enumerate(toks):
        if t != "{":
            continue
        depth, j = 0, i + 1
        while j < n:
            u = toks[j][0]
            if u in "([" or (u == "{" and depth > 0):
                depth += 1
            elif u in ")]":
                depth -= 1
            elif u == "}":
                if depth == 0:
                    break
                depth -= 1
            elif u == "{" and depth == 0:
                for k in range(i + 1, j):
                    tight[k] = True
                break
            elif u == "," and depth == 0:
                break
            j += 1
    before, after = set(), set()        # 要在哪些 token 的前面 / 后面保证有空格
    for i, (t, a, b) in enumerate(toks):
        prev = toks[i - 1][0] if i else st.last
        in_br = any(f[0] == "[" for f in st.stack)
        tern_colon = False
        if t in ("(", "[", "{"):
            st.stack.append([t, 0])
        elif t in (")", "]", "}"):
            if len(st.stack) > 1:
                st.stack.pop()
        elif t == ";":
            if len(st.stack) == 1:
                st.stack[0][1] = 0
            if not in_br:
                after.add(i)
        elif t == "?":
            if not in_br:
                st.stack[-1][1] += 1
                if not tight[i]:
                    before.add(i); after.add(i)
        elif t == ":":
            if not in_br and st.stack[-1][1] > 0:
                st.stack[-1][1] -= 1
                tern_colon = True
                if not tight[i]:
                    before.add(i); after.add(i)
            elif not in_br and len(st.stack) == 1 and prev not in ("begin", "end", "fork", "join", "endcase"):
                after.add(i)             # case 分支的标号 `2'd0:x<=1;`:冒号后面留一格(`begin:名字` 不动)
        elif in_br or tight[i]:
            pass
        elif t in BIN_ALWAYS or (t in BIN_MAYBE and is_operand_end(prev) and prev != "return"):
            before.add(i); after.add(i)
        elif t == ",":
            if i and not (lead_comma and len(st.stack) == base_depth):
                after.add(i)
        elif t in PAREN_KW:
            if i + 1 < n and toks[i + 1][0] == "(":
                after.add(i)
        elif t == "begin":
            if prev == ")":
                before.add(i)
        st.last = t
        st.last_was_tern_colon = tern_colon
    if quiet or not SPACE_OPS:
        return code, cont
    cuts = set()
    for i in before:
        if i and toks[i - 1][2] == toks[i][1]:
            cuts.add(toks[i][1])
    for i in after:
        if i + 1 < n and toks[i][2] == toks[i + 1][1]:
            cuts.add(toks[i][2])
    if not cuts:
        return code, cont
    out, last = [], 0
    for c in sorted(cuts):
        out.append(code[last:c]); last = c
    out.append(code[last:])
    return " ".join(out), cont


def top_split(s, sep):
    """按顶层(不在 ()[]{} 里)的 sep 字符切开。括号不配平返回 None。"""
    out, depth, last = [], 0, 0
    for i, c in enumerate(s):
        if c in "([{":
            depth += 1
        elif c in ")]}":
            depth -= 1
            if depth < 0:
                return None
        elif c == sep and depth == 0:
            out.append(s[last:i]); last = i + 1
    if depth != 0:
        return None
    out.append(s[last:])
    return out


def top_assign_eq(s):
    """第一个顶层的赋值号 `=` 的位置(不是 == <= >= != 的一部分),没有返回 -1。"""
    depth = 0
    for i, c in enumerate(s):
        if c in "([{":
            depth += 1
        elif c in ")]}":
            depth -= 1
        elif c == "=" and depth == 0:
            prev = s[i - 1] if i else ""
            nxt = s[i + 1] if i + 1 < len(s) else ""
            if prev in "=!<>+-*/&|^%~" or nxt == "=":
                continue
            return i
    return -1


def squeeze(rng):
    """位宽文本里的空白:两边都是字母数字下划线时留一格(免得把两个词粘成一个),否则去掉。
    作者为了手工对齐塞在方括号里的空格(`[32          -1:0]`)因此消失。"""
    def rep(m):
        a, b = m.string[m.start() - 1], m.string[m.end()]
        word = lambda c: c.isalnum() or c in "_$`'"
        return " " if word(a) and word(b) else ""
    return re.sub(r"(?<=\S)\s+(?=\S)", rep, rng, flags=re.ASCII)


LHS = RX(r"^%s(\s*\[[^\]]*\])*$" % IDENT)
KW_RE = RX(IDENT)


def parse_decl(code):
    """端口 / 线网 / 参数声明行 -> (kind, kw, rng, items, term);认不出来返回 None。
    items = [(名字及其数组维度, 初值或 None), ...]"""
    m = KW_RE.match(code)
    if not m:
        return None
    first = m.group(0)
    if first in DIR_KW:
        kind = "port"
    elif first in NET_KW:
        kind = "net"
    elif first in PARAM_KW:
        kind = "param"
    else:
        return None
    kws, pos = [first], m.end()
    while True:
        m2 = RX(r"\s+(%s)\b" % IDENT).match(code, pos)
        if not m2 or m2.group(1) not in NET_KW + MOD_KW:
            break
        kws.append(m2.group(1)); pos = m2.end()
    rest = code[pos:]
    # 位宽:若干个紧跟着的 [..]
    rng = ""
    while True:
        r = rest.lstrip(" \t")
        if not r.startswith("["):
            break
        depth = 0
        for i, c in enumerate(r):
            if c == "[":
                depth += 1
            elif c == "]":
                depth -= 1
                if depth == 0:
                    break
        else:
            return None
        rng += squeeze(r[:i + 1].strip(" \t"))
        rest = r[i + 1:]
    if rest and rest[0] not in " \t" and not rng:
        return None                     # 关键字后面没隔开(不会出现,保险)
    rest = rest.strip(" \t")
    term = ""
    if rest.endswith((",", ";")):
        term, rest = rest[-1], rest[:-1].rstrip(" \t")
    if not rest:
        return None
    pieces = top_split(rest, ",")
    if pieces is None:
        return None
    items = []
    for p in pieces:
        p = p.strip(" \t")
        k = top_assign_eq(p)
        lhs, rhs = (p, None) if k < 0 else (p[:k].rstrip(" \t"), p[k + 1:].strip(" \t"))
        if not LHS.match(lhs) or (rhs is not None and not rhs):
            return None
        if lhs.split("[")[0].strip(" \t") in NET_KW + MOD_KW + DIR_KW + PARAM_KW:
            return None
        items.append((lhs, rhs))
    if kind == "param" and any(r is None for _, r in items):
        return None
    if ";" in rest:                      # 一行里还有别的语句
        return None
    return kind, " ".join(kws), rng, items, term


CONN = RX(r"^\.\s*(%s)\s*\((.*)\)\s*(,?)$" % IDENT)


def parse_conn(code):
    m = CONN.match(code)
    if not m:
        return None
    inner = m.group(2)
    depth = 0
    for c in inner:                      # 开头那个 ( 必须在最后那个 ) 才闭合
        if c in "([{":
            depth += 1
        elif c in ")]}":
            depth -= 1
            if depth < 0:
                return None
    if depth != 0:
        return None
    return m.group(1), inner.strip(" \t"), m.group(3)


# ------------------------------------------- always 的语句体缩进一级 -----
#   always @(posedge clk or negedge rst_n)          always @(posedge clk or negedge rst_n)
#   if (~rst_n)                                ->       if (~rst_n)
#       x <= 0;                                             x <= 0;
#   else                                                else
#       x <= y;                                             x <= y;
#   只处理「语句体另起一行、与 always 顶格对齐、且不是 begin」这一种写法(全树九百多处;另有一百八十多处本来就缩进了)。
#   `always @(...)` 换行再写 `begin ... end` 的写法不动。整段语句每一行右移同样的 4 格,内部的相对缩进不变。
#   语句范围靠一个很小的语句解析器确定;范围里有 `ifdef 之类的指令、块注释、行首 tab,或者解析不下去,就整段不动。
BLOCK_OPEN = frozenset(("begin", "fork", "case", "casez", "casex"))
BLOCK_CLOSE = frozenset(("end", "join", "join_any", "join_none", "endcase"))
STOP_KW = frozenset(("end", "endmodule", "always", "always_ff", "always_comb", "always_latch", "initial", "assign",
                     "module", "endgenerate", "generate", "endcase", "endfunction", "endtask", "else", "begin"))
DIRECTIVES = frozenset(("`ifdef", "`ifndef", "`else", "`elsif", "`endif", "`define", "`undef", "`include"))
BACKSLASH = chr(92)


def line_tokens(text):
    """全文的代码 token 及其行号(字符串算一个 token,注释跳过)。另外返回:哪些行不许挪(块注释、指令所在的行)。"""
    import bisect
    offs, pos = [], 0
    for ln in text.split("\n"):
        offs.append(pos); pos += len(ln) + 1
    toks, pinned = [], set()
    for kind, a, b in segments(text):
        la = bisect.bisect_right(offs, a) - 1
        if kind == "comment":
            if text.startswith("/*", a):
                pinned.update(range(la, bisect.bisect_right(offs, max(a, b - 1))))
            continue
        if kind == "string":
            toks.append(('""', la)); continue
        for m in TOKEN.finditer(text, a, b):
            ln = bisect.bisect_right(offs, m.start()) - 1
            t = m.group(0)
            if t in DIRECTIVES:
                pinned.add(ln)
            toks.append((t, ln))
    return toks, pinned


def indent_always(text):
    lines = text.split("\n")
    T, pinned = line_tokens(text)
    n = len(T)
    in_define = False
    for k, ln in enumerate(lines):       # `define 的续行、带回车符的行也不许挪
        if in_define or ln.endswith(chr(13)):
            pinned.add(k)
        body = ln.strip(" " + chr(9) + chr(13))
        in_define = (in_define or body.startswith("`define")) and body.endswith(BACKSLASH)

    def skip_parens(i):
        if i >= n or T[i][0] != "(":
            return None
        depth = 0
        while i < n:
            if T[i][0] == "(":
                depth += 1
            elif T[i][0] == ")":
                depth -= 1
                if depth == 0:
                    return i + 1
            i += 1
        return None

    def stmt(i, lvl=0):
        """从第 i 个 token 开始的一条语句,返回它最后一个 token 之后的下标;解析不了返回 None。"""
        if i is None or i >= n or lvl > 200:
            return None
        t = T[i][0]
        if t in ("unique", "unique0", "priority"):
            return stmt(i + 1, lvl + 1)
        if t == "begin":
            depth, i = 1, i + 1
            while i < n and depth:
                if T[i][0] in BLOCK_OPEN:
                    depth += 1
                elif T[i][0] in BLOCK_CLOSE:
                    depth -= 1
                i += 1
            return i if depth == 0 else None
        if t == "if":
            j = stmt(skip_parens(i + 1), lvl + 1)
            if j is not None and j < n and T[j][0] == "else":
                return stmt(j + 1, lvl + 1)
            return j
        if t in ("case", "casez", "casex"):
            depth, i = 1, i + 1
            while i < n and depth:
                if T[i][0] in ("case", "casez", "casex"):
                    depth += 1
                elif T[i][0] == "endcase":
                    depth -= 1
                i += 1
            return i if depth == 0 else None
        if t in ("for", "while", "repeat", "wait"):
            return stmt(skip_parens(i + 1), lvl + 1)
        if t == "forever":
            return stmt(i + 1, lvl + 1)
        if t in ("@", "#"):
            j = skip_parens(i + 1) if i + 1 < n and T[i + 1][0] == "(" else i + 2
            return stmt(j, lvl + 1)
        depth = 0
        while i < n:
            u = T[i][0]
            if u in ("(", "[", "{"):
                depth += 1
            elif u in (")", "]", "}"):
                depth -= 1
            elif u == ";" and depth == 0:
                return i + 1
            elif u in STOP_KW:
                return None
            i += 1
        return None

    def lead(s_):
        return s_[:len(s_) - len(s_.lstrip(" " + chr(9)))]

    shift = set()
    i = 0
    while i < n:
        t, ln0 = T[i]
        if t not in ("always", "always_ff", "always_comb", "always_latch", "initial"):
            i += 1; continue
        if i and T[i - 1][1] == ln0:     # always 不是这一行的第一个 token
            i += 1; continue
        b = i + 1
        if b < n and T[b][0] == "@":
            b = skip_parens(b + 1) if b + 1 < n and T[b + 1][0] == "(" else b + 2
        elif b < n and T[b][0] == "#":
            b = None
        if b is None or b >= n or T[b][0] == "begin":
            i += 1; continue
        j = T[b][1]                      # 语句体第一行
        e_tok = stmt(b)
        if (e_tok is None or j == T[b - 1][1] or chr(9) in lead(lines[ln0]) or lead(lines[j]) != lead(lines[ln0])):
            i += 1; continue
        e = T[e_tok - 1][1]              # 语句体最后一行
        if e_tok < n and T[e_tok][1] == e:
            i += 1; continue             # 最后一行后面还跟着别的语句
        todo, ok = [], True
        for k in range(j, e + 1):
            s_ = lines[k]
            if not s_.strip(" " + chr(9) + chr(13)):
                continue
            if k in pinned or chr(9) in lead(s_) or len(lead(s_)) < len(lead(lines[ln0])):
                ok = False; break
            todo.append(k)
        if ok:
            shift.update(todo)
        i = e_tok
    if not shift:
        return text
    return "\n".join((" " * TAB + ln) if k in shift else ln for k, ln in enumerate(lines))


# ------------------------------------------------------------- 排版 -----
def fix_comment(c):
    if c is None:
        return None
    c = c.rstrip(" \t")
    if len(c) > 2 and c[2] not in " \t" and c[2] not in "/!=-*#<>~+_|.:" and not TOOL_COMMENT.match(c):
        c = "// " + c[2:]
    return c


def col_width(values, cap):
    ok = [len(v) for v in values if len(v) <= cap]
    return max(ok) if ok else 0


def render_group(group):
    """group: 同类、同缩进的若干 Line。返回每行的新文本。"""
    kind = group[0].kind
    ind = " " * group[0].indent
    codes = []
    if kind == "conn":
        w = col_width([L.parts[0] for L in group], NAME_CAP)
        for L in group:
            name, inner, term = L.parts
            codes.append("%s.%s (%s)%s" % (ind, name.ljust(w), inner, term))
    elif kind == "param":
        kw_w = max(len(L.parts[1]) for L in group)
        rng_w = col_width([L.parts[2] for L in group], RANGE_CAP)
        single = [L for L in group if len(L.parts[3]) == 1]
        name_w = col_width([L.parts[3][0][0] for L in single], NAME_CAP)
        for L in group:
            _, kw, rng, items, term = L.parts
            head = kw.ljust(kw_w)
            if rng_w:
                head += " " + (rng.ljust(rng_w) if len(rng) <= rng_w else rng)
            if len(items) == 1:
                body = "%s = %s" % (items[0][0].ljust(name_w), items[0][1])
            else:
                body = ", ".join("%s = %s" % it for it in items)
            codes.append("%s%s %s%s" % (ind, head, body, term))
    else:
        kw_w = max(len(L.parts[1]) for L in group)
        rng_w = col_width([L.parts[2] for L in group], RANGE_CAP)
        for L in group:
            _, kw, rng, items, term = L.parts
            head = kw.ljust(kw_w)
            if rng_w:
                head += " " + (rng.ljust(rng_w) if len(rng) <= rng_w else rng)
            elif rng:
                head += " " + rng
            body = ", ".join(lhs if rhs is None else "%s = %s" % (lhs, rhs) for lhs, rhs in items)
            codes.append("%s%s %s%s" % (ind, head, body, term))
    cmts = [fix_comment(L.comment) for L in group]
    if any(cmts):
        lens = [len(c) for c, m in zip(codes, cmts) if m and len(c) <= CODE_CAP]
        col = (max(lens) if lens else 0) + 2
        out = []
        for c, m in zip(codes, cmts):
            out.append(c if not m else (c.ljust(col) if len(c) < col else c + "  ") + m)
        return out
    return codes


ASSIGN = RX(r"^assign\s+")
ALWAYS = RX(r"\balways\s*@\s*(?=[(*])")


def render_plain(L):
    code = L.code
    if ASSIGN.match(code):
        rest = ASSIGN.sub("", code, count=1)
        k = top_assign_eq(rest)
        if k > 0 and top_split(rest[:k], ",") is not None:
            code = "assign %s = %s" % (rest[:k].rstrip(" \t"), rest[k + 1:].lstrip(" \t"))
    code = ALWAYS.sub("always @", code)
    ind = " " * L.indent
    if not code:
        cm = fix_comment(L.comment)
        return (ind + cm) if cm else ""
    return ind + code                   # 行尾注释由 finish_plain() 最后接上(它要先知道这一行最终多长)


def tok_cols(s):
    return [m.start() for m in TOKEN.finditer(s)]


def finish_plain(lines, out, ref=None):
    """普通行(不是成组对齐的声明 / 连接)的两件收尾:
    1. 续行的缩进:一条语句写成几行时,后面的行常常是对着前面某一行里的某个 token 排的
           assign x = a&b |
                      c&d;
       前面的行补了空格之后那个 token 右移了,续行跟着移同样的列数(只认「原来的缩进正好等于同一条语句里
       前面某行某个 token 的起始列」这一种情况,别的不动)。
    2. 行尾注释:代码与注释之间原来只有 0~1 格的,留 1 格;原来 >= 2 格的是作者排过列的 ——
       相邻几行注释原来在同一列的,仍排在同一列(放得下就是原来那一列,放不下整组一起右移)。"""
    n = len(lines)
    plain = [not L.frozen and L.kind is None and bool(L.code) for L in lines]
    # ---- 1. 续行缩进 ----
    old_cols = [None] * n
    new_cols = [None] * n
    for i, L in enumerate(lines):
        if L.frozen or not L.code:
            continue
        oc = tok_cols(L.pre)
        if ref is not None and len(tok_cols(ref[i].pre)) == len(oc):
            oc = tok_cols(ref[i].pre)    # 一次性修复用:列号按「参照版本」的排法算(见 format_text 的说明)
        if plain[i] and L.cont and oc:
            k, seen = i - 1, 0
            while k >= 0 and seen < 40:
                if old_cols[k] is not None:
                    seen += 1
                    if oc[0] in old_cols[k]:
                        new_ind = new_cols[k][old_cols[k].index(oc[0])]
                        if new_ind != len(out[i]) - len(out[i].lstrip(" ")):
                            out[i] = " " * new_ind + out[i].lstrip(" ")
                        break
                    if not lines[k].cont:
                        break
                elif lines[k].frozen:
                    break
                k -= 1
        nc = tok_cols(out[i] if plain[i] else strip_comment(out[i], L))
        if len(nc) == len(oc):
            old_cols[i], new_cols[i] = oc, nc
    # ---- 1b. 相邻行之间手排的对齐 ----
    #   上下紧挨着的几行里,原来起始列相同的 token(其中至少一个前面留了 >= 2 格,说明是排过的)补完空格后仍对在同一列:
    #       dat_out_vld_d2<=dat_out_vld_d1;          dat_out_vld_d2 <= dat_out_vld_d1;
    #       dat_out_vld   <=dat_out_vld_d2;    ->    dat_out_vld    <= dat_out_vld_d2;
    #   做法是给靠左的那几行在该 token 前面再垫空格,从左边的列往右边的列逐列处理。
    code_line = [not L.frozen and bool(L.code) for L in lines]
    i = 0
    while i < n:
        if not code_line[i]:
            i += 1; continue
        j = i
        while j + 1 < n and code_line[j + 1]:
            j += 1
        if j > i and SPACE_OPS:
            realign_block(lines, out, list(range(i, j + 1)))
        i = j + 1
    # ---- 2. 行尾注释 ----
    info = {}                            # 行号 -> (原来注释所在的列, 原来的间隔)
    for i, L in enumerate(lines):
        if plain[i] and L.comment is not None:
            info[i] = (len(L.pre), len(L.pre) - len(L.pre.rstrip(" ")))
    done = set()
    for i in sorted(info):
        if i in done:
            continue
        col, gap = info[i]
        if gap < 2:
            out[i] = out[i] + " " + fix_comment(lines[i].comment); done.add(i); continue
        group, j, skipped = [i], i + 1, 0
        while j < n and skipped <= 2:
            if j in info:
                if info[j][0] == col and info[j][1] >= 2:
                    group.append(j); skipped = 0
                else:
                    break
            elif lines[j].frozen or lines[j].kind is not None:
                break
            else:
                skipped += 1
            j += 1
        need = [len(out[k]) + 2 for k in group if len(out[k]) <= max(CODE_CAP, col)]
        newcol = max([col] + need)
        for k in group:
            s = out[k]
            out[k] = (s.ljust(newcol) if len(s) + 2 <= newcol else s + "  ") + fix_comment(lines[k].comment)
            done.add(k)


def realign_block(lines, out, ks):
    """ks:一段连续的代码行。普通行里除第一个以外的 token 都参与;声明行只有初值里的 token 参与
    (`=` 之前的几列是成组排的,`=` 后面第一个 token 的位置也是定死的);例化的连接行不参与。
    带行尾注释的声明行只当参照、不往里垫空格(它的注释列是按组算好的)。"""
    oc, pre, first = {}, {}, {}
    code_of = lambda k: strip_comment(out[k], lines[k]) if lines[k].kind is not None else out[k]
    for k in ks:
        L = lines[k]
        pre[k] = L.pre
        oc[k] = tok_cols(pre[k])
        nc = tok_cols(code_of(k))
        if len(nc) != len(oc[k]):
            return                       # 对不上号就整块不动
        if L.kind is None:
            first[k] = 1
        elif L.kind == "conn":
            first[k] = len(nc)
        else:
            eq = top_assign_eq(code_of(k))
            first[k] = len(nc) if eq < 0 else sum(1 for c in nc if c <= eq) + 1
    fixed = set(k for k in ks if lines[k].kind is not None and lines[k].comment is not None)
    bycol = {}
    for k in ks:
        depth = 0                        # 方括号里的 token 不参与(位宽、下标里不垫空格)
        for idx, m in enumerate(TOKEN.finditer(pre[k])):
            t = m.group(0)
            if t == "[":
                depth += 1
            elif t == "]":
                depth = max(depth - 1, 0)
            elif idx >= first[k] and depth == 0:
                #   同一列上还得是同一类 token 才算对齐过:赋值号对赋值号、名字对名字、别的符号要一模一样。
                #   (否则上一条语句里的某个名字和下一条语句里的 `&&` 碰巧同列,也会被当成一组。)
                cls = "=" if t in ("=", "<=") else "w" if is_operand_end(t) and t not in (")", "}") else t
                bycol.setdefault((m.start(), cls), []).append((k, idx))
    for c, cls in sorted(bycol):
        members = bycol[(c, cls)]
        a = 0
        while a < len(members):
            b = a
            while b + 1 < len(members) and members[b + 1][0] == members[b][0] + 1:
                b += 1
            run = members[a:b + 1]
            a = b + 1
            if len(run) < 2 or not any(pre[k][c - 2:c] == "  " for k, _ in run):
                continue
            now = [tok_cols(code_of(k))[idx] for k, idx in run]
            target = max(now)
            for (k, idx), col in zip(run, now):
                if col < target and k not in fixed:
                    out[k] = out[k][:col] + " " * (target - col) + out[k][col:]


def strip_comment(s, L):
    """成组渲染出来的行,去掉行尾注释(只为了数 token 的列号)。"""
    cm = fix_comment(L.comment)
    return s[:len(s) - len(cm)] if cm and s.endswith(cm) else s


def passthru(M, kind):
    """夹在一组声明中间、不打断这一组的行。
    端口表和例化的连接表:空行、纯注释行、`ifdef 之类的指令行都不打断 —— 一个模块的端口表、一个实例的连接表
    各自整张对齐成同样的几列。
    线网和参数:只有指令行不打断;空行或一段注释就是作者分的段,各段各自对齐
    (否则隔着一大段注释的两条声明会被对到同一列,中间凭空多出一截空白)。"""
    if M.frozen or M.kind is not None:
        return False
    if not M.code:
        return kind in ("port", "conn")
    return M.code.startswith("`")


def format_text(text, ref_text=None):
    """ref_text:只给一次性修复用:声明行按列对齐后续行没跟着移的文件(`wire x = a` 右移了,
    下一行的 `| b` 还留在原地;504c9b4)。给出排版之前的版本,续行就按那个版本里的对齐关系重新落位。
    平时不给:续行跟着当前这一版里它对着的 token 走。"""
    if INDENT_ALWAYS:
        text = indent_always(text)
    lines = split_lines(text)
    ref = None
    if ref_text is not None:
        ref = split_lines(ref_text)
        if len(ref) < len(lines):
            ref = None
    st = OpState()
    for L in lines:
        if L.frozen:
            st.reset()
            continue
        if not L.code:
            continue
        L.code, L.cont = space_ops(L.code, st)
        d = parse_decl(L.code)
        if d:
            L.kind, L.parts = d[0], d
            continue
        c = parse_conn(L.code)
        if c:
            L.kind, L.parts = "conn", c
    out = [None] * len(lines)
    i, n = 0, len(lines)
    while i < n:
        L = lines[i]
        if L.frozen:
            out[i] = L.raw; i += 1; continue
        if L.kind is None:
            out[i] = render_plain(L); i += 1; continue
        # 向后收集同类同缩进的一组;纯注释行、`ifdef 之类的指令行夹在中间不打断,空行打断
        group, idx, j = [L], [i], i + 1
        while j < n:
            M = lines[j]
            if M.kind == L.kind and not M.frozen and M.indent == L.indent:
                group.append(M); idx.append(j); j += 1; continue
            if passthru(M, L.kind):
                # 只有后面还接得上同组的行才算夹在中间
                k = j + 1
                while k < n and passthru(lines[k], L.kind):
                    k += 1
                if k < n and lines[k].kind == L.kind and not lines[k].frozen and lines[k].indent == L.indent:
                    j = k; continue
            break
        for k, s in zip(idx, render_group(group)):
            out[k] = s
        for k in range(i, j):
            if out[k] is None:
                out[k] = lines[k].raw if lines[k].frozen else render_plain(lines[k])
        i = j
    finish_plain(lines, out, ref)
    out = [s if lines[k].frozen else s.rstrip(" \t") for k, s in enumerate(out)]
    while len(out) > 1 and out[-1] == "":
        out.pop()
    return "\n".join(out) + "\n"


# ------------------------------------------------------------- 自检 -----
def verify(old, new):
    errs = []
    t0, t1 = code_tokens(old), code_tokens(new)
    if t0 != t1:
        k = next((i for i, (a, b) in enumerate(zip(t0, t1)) if a != b), min(len(t0), len(t1)))
        errs.append("代码 token 变了(第 %d 个:%r -> %r)" % (k, " ".join(t0[k:k + 6]), " ".join(t1[k:k + 6])))
    if comment_text(old) != comment_text(new):
        errs.append("注释文字变了")
    # 最硬的一条:两边各自只删掉 ASCII 空格(0x20)和 tab(0x09)、去掉文件末尾的换行之后,必须逐字节相同。
    #   按字节比,不经过任何「什么算空白」的库函数 —— 上面两条用的词法是本脚本自己写的,这一条不依赖它。
    b0 = old.encode("latin-1").replace(b" ", b"").replace(b"\t", b"").rstrip(b"\r\n")
    b1 = new.encode("latin-1").replace(b" ", b"").replace(b"\t", b"").rstrip(b"\r\n")
    if b0 != b1:
        k = next((i for i, (x, y) in enumerate(zip(b0, b1)) if x != y), min(len(b0), len(b1)))
        errs.append("除空格和 tab 之外的字节变了(去空白后的第 %d 个字节附近:%r -> %r)" % (k, b0[k:k + 24], b1[k:k + 24]))
    lo, ln = old.split("\n"), new.split("\n")
    while lo and lo[-1].strip(" \t") == "":
        lo.pop()
    while ln and ln[-1].strip(" \t") == "":
        ln.pop()
    if len(lo) != len(ln):
        errs.append("行数变了(%d -> %d)" % (len(lo), len(ln)))
    else:
        cont = False
        for a, b in zip(lo, ln):
            if cont or a.lstrip(" \t").startswith("`define"):
                if a != b:
                    errs.append("`define 行被改了:%r" % a[:60]); break
                cont = a.rstrip(" \t").endswith("\\")
            else:
                cont = False
    return errs


def targets(args):
    paths = []
    for a in (args or [DEFAULT_ROOT]):
        p = os.path.join(ROOT, a) if not os.path.isabs(a) else a
        if os.path.isdir(p):
            for d, dirs, files in os.walk(p):
                dirs[:] = [x for x in dirs if x not in (".git", "build", "__pycache__") and not x.startswith("build_vl")]
                for f in files:
                    if f.endswith(EXTS):
                        paths.append(os.path.join(d, f))
        else:
            paths.append(p)
    rel = sorted(set(os.path.relpath(p, ROOT).replace("\\", "/") for p in paths))
    return [r for r in rel if r not in GENERATED]


def load(rel):
    with io.open(os.path.join(ROOT, rel), "rb") as f:
        return f.read().decode("latin-1")


def main(argv):
    try:
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    except Exception:
        pass
    if len(argv) < 2 or argv[1] not in ("check", "apply", "show"):
        print(__doc__); return 2
    mode = argv[1]
    if mode == "show":
        sys.stdout.buffer.write(format_text(load(os.path.relpath(os.path.abspath(argv[2]), ROOT).replace("\\", "/"))).encode("latin-1"))
        return 0
    changed = lines_changed = bad = 0
    files = targets(argv[2:])
    for rel in files:
        old = load(rel)
        new = format_text(old)
        if new == old:
            continue
        errs = verify(old, new)
        if errs:
            bad += 1
            print("  [拒绝] %s: %s" % (rel, ";".join(errs)))
            continue
        nl = sum(1 for a, b in zip(old.split("\n"), new.split("\n")) if a != b)
        changed += 1; lines_changed += nl
        if mode == "apply":
            with io.open(os.path.join(ROOT, rel), "wb") as f:
                f.write(new.encode("latin-1"))
    print("%s: %d 个文件里 %d 个%s,共 %d 行;自检不过而没动的 %d 个"
          % (mode, len(files), changed, "已改写" if mode == "apply" else "会改", lines_changed, bad))
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
