#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""rtl_rename.py —— RTL 机械改名 + 「只改了名字」的可逆性证明。

为什么要有它:给信号改名本身不改电路,但手工改 / 编辑器全局替换很容易(1)漏一处、
(2)撞上已有的名字、(3)把子模块的同名端口 `.foo(...)` 一起改掉。这三种错综合器未必报
(漏改的那处会变成一根悬空的隐式 wire)。本工具把改名做成【可验证的一一映射】:

    python scripts/rtl_rename.py plan   spec.json      只检查前置条件、列出会动哪些地方(不写盘)
    python scripts/rtl_rename.py apply  spec.json      检查通过后写盘
    python scripts/rtl_rename.py verify spec.json      证明:把工作区按映射【反向】改回去 == git HEAD 逐字节相同,
                                                       且去掉注释后新旧 token 流只在映射表列出的名字上不同
    python scripts/rtl_rename.py table  spec.json out.md [标题]   从规格生成「旧名 -> 新名」对照表
    python scripts/rtl_rename.py comment-only <提交> [路径前缀…]  证明:相对那个提交,RTL 只动了注释和空白
                                                       (去掉注释后的 token 流逐文件相同)—— 补注释 / 改注释之后用

spec.json 是一个列表,每项:
    {"old": "tp1", "new": "rd_addr_s1", "scope": "file", "files": ["src/operator/x/y.v"], "why": "..."}
        文件内改名(局部信号 / 参数 / genvar / 实例名)。前面带 `.` 的同名标识符(子模块端口、层次引用)不动。
        可加 "also_dotted_in": ["…/tb_x.v"] —— 那些文件里的 `.tp1`(tb 的层次引用 dut.u_x.tp1)一并改。
    {"old": "a", "new": "b", "scope": "file", "files": ["…/M.v"], "port_of": "M"}
        模块 M 的端口(或 parameter)改名:除 M.v 本身外,全树里 M 的每个例化的 `.a(` / `.a (` 一并改。
    {"old": "CH_in_div_Tout", "new": "CHin_div_Tout", "scope": "tree"}
        全树同名一起改(含 `.name(` 连接)—— 用于同一概念在各模块里拼法不一的情况。
    {"old": "FOO", "new": "BAR", "scope": "tree", "kind": "macro"}
        宏改名:`FOO、`define/`ifdef/`ifndef/`elsif/`undef FOO。
    {"kind": "file", "old": "src/…/CONV_TOP.v", "new": "src/…/convfp_top.v"}
        文件改名(apply 时 git mv)。其余条目的 "files" 写新旧路径都行;verify 按这张表把新文件和 HEAD 里的旧文件对上。
    {"kind": "instance", "old": "u_WT_buf", "new": "u_wt_buf_single", "files": ["…/convfp_buf.v"]}
        只改例化名(例化语句 `TYPE [#(…)] old [范围] (` 里的那个名字,和本文件里以它开头的层次引用 `old.x`),
        不碰同名的模块名 / 端口 / 信号。这类条目先做,占住的位置后面的 tree 改名会让开(例化名常常和模块名同名)。
    {"kind": "manual", "files": ["tb/…/tb_x.v", …], "tokens": {"u_yokatta_acc": "u_operator"}}
        这些文件里有手改(tb / 监视器里穿过好几层的层次路径;工具认不出的例化名):verify 不要求反向映射还原它们,
        只做 token 比较 —— 每个变了的 token 仍必须是映射表(含这里的 "tokens")里的一对。
  可选键:"comments": false —— 注释里的同名词不改(名字是普通英文词时用)。
          "comment_words": true —— 只对宏:注释里不带反引号的同名词也改(宏名是专有词、不会撞上普通英文时用)。
          "keep_lines": {"path/x.v": [116]} —— 这些行的【注释】里的同名词不改(那一处说的是别的东西)。

前置条件(任何一条不满足就拒绝,不写盘):
  · new 不是关键字,且在作用域内【原先不存在】(否则反向映射不唯一,等于可能把两根线并成一根);
  · file 作用域且没写 port_of 时,old 不能是该文件里任何模块的端口;
  · old 不出现在该文件 include 的头文件里(头文件里的代码片段与模块共用名字空间);
  · 不改生成器的镜像输出(aivado_acc_flat_fuse.v / _pc.v)—— 那两份要改生成器后重生成。
另外会【报告】(不拦):old 在字符串里、在 .py/.tcl/.xdc/.md/.json/.sh/.c/.h 里、以及 file 作用域时
别的文件里出现的 `.old`(可能是 tb / 探针里的层次引用),由人逐条看。

字节保真:按 latin-1 读写,不动换行符与非 ASCII 字节。
"""
from __future__ import print_function
import json
import os
import re
import subprocess
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
RTL_ROOTS = ("src", "tb", "fpga", "formal", "tools", "gui")
RTL_EXT = (".v", ".vh", ".sv", ".svh")
OTHER_EXT = (".py", ".tcl", ".xdc", ".md", ".json", ".sh", ".c", ".h", ".S", ".ps1", ".f")
GENERATED = ("src/operator/top/aivado_acc_flat_fuse.v", "src/operator/top/aivado_acc_flat_pc.v")
SKIP_DIRS = {".git", "build", "__pycache__", "node_modules", ".Xil"}

KEYWORDS = set("""always always_comb always_ff always_latch and assign automatic begin bit buf bufif0 bufif1 byte case
casex casez cmos const deassign default defparam disable edge else end endcase endfunction endgenerate endmodule
endprimitive endspecify endtable endtask enum event for force forever fork function generate genvar highz0 highz1 if
ifnone initial inout input int integer join large localparam logic macromodule medium module nand negedge nmos nor
not notif0 notif1 or output packed parameter pmos posedge primitive pull0 pull1 pulldown pullup rcmos real realtime
reg release repeat return rnmos rpmos rtran rtranif0 rtranif1 scalared signed small specify specparam static string
strong0 strong1 struct supply0 supply1 table task time tran tranif0 tranif1 tri tri0 tri1 triand trior trireg typedef
unsigned vectored void wait wand weak0 weak1 while wire wor xnor xor""".split())
DIRECTIVES = ("define", "ifdef", "ifndef", "elsif", "undef")
IDENT = re.compile(r"[A-Za-z_][A-Za-z0-9_$]*")


def rel(p):
    return os.path.relpath(p, ROOT).replace("\\", "/")


def read(path):
    with open(os.path.join(ROOT, path), "rb") as f:
        return f.read().decode("latin-1")


def write(path, text):
    with open(os.path.join(ROOT, path), "wb") as f:
        f.write(text.encode("latin-1"))


def walk(exts):
    out = []
    for top in RTL_ROOTS if exts is RTL_EXT else (".",):
        for d, dirs, files in os.walk(os.path.join(ROOT, top)):
            #   archive/ 下是归档的旧脚本和旧 RTL 副本,记录当时的样子,不跟着改名
            dirs[:] = [x for x in dirs if x not in SKIP_DIRS and x != "archive" and not x.startswith("build_vl")]
            for f in files:
                if f.endswith(exts):
                    out.append(rel(os.path.join(d, f)))
    return sorted(set(out))


def segments(src):
    """Split Verilog text into (kind, start, end) with kind in code / comment / string. Offsets preserved."""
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


def code_mask(src):
    """Same length as src; comments and strings blanked (newlines kept)."""
    buf = list(src)
    for kind, a, b in segments(src):
        if kind != "code":
            for k in range(a, b):
                if buf[k] != "\n":
                    buf[k] = " "
    return "".join(buf)


def prev_nonspace(text, pos):
    k = pos - 1
    while k >= 0 and text[k] in " \t":
        k -= 1
    return text[k] if k >= 0 else ""


def directive_operand(text, pos):
    """True if the identifier at pos is the operand of `define/`ifdef/… (a bare macro name)."""
    k = pos - 1
    while k >= 0 and text[k] in " \t":
        k -= 1
    e = k + 1
    while k >= 0 and (text[k].isalnum() or text[k] == "_"):
        k -= 1
    return k >= 0 and text[k] == "`" and text[k + 1:e] in DIRECTIVES


def classify(text, pos):
    """macro / dotted / bare for the identifier starting at pos."""
    if pos > 0 and text[pos - 1] == "`":
        return "macro"
    if directive_operand(text, pos):
        return "macro"
    if prev_nonspace(text, pos) == ".":
        # `.name` = named port/parameter connection or hierarchical member. A real number like 1.5 has no ident after.
        return "dotted"
    return "bare"


def inst_spans(masked, module):
    """Character spans of every instantiation `module [#(...)] name [range] ( ... )` in code-masked text."""
    spans = []
    for m in re.finditer(r"(?<![\w$.`])" + re.escape(module) + r"(?![\w$])", masked):
        i = m.end()

        def skip_ws(i):
            while i < len(masked) and masked[i] in " \t\r\n":
                i += 1
            return i

        def skip_paren(i):
            depth = 0
            while i < len(masked):
                if masked[i] == "(":
                    depth += 1
                elif masked[i] == ")":
                    depth -= 1
                    if depth == 0:
                        return i + 1
                i += 1
            return i

        i = skip_ws(i)
        start = i
        if masked.startswith("#", i):
            i = skip_ws(i + 1)
            if not masked.startswith("(", i):
                continue
            i = skip_ws(skip_paren(i))
        mm = IDENT.match(masked, i)
        if not mm or mm.group(0) in KEYWORDS:
            continue
        i = skip_ws(mm.end())
        if masked.startswith("[", i):
            j = masked.find("]", i)
            i = skip_ws(j + 1)
        if not masked.startswith("(", i):
            continue
        spans.append((start, skip_paren(i)))
    return spans


def in_spans(pos, spans):
    return any(a <= pos < b for a, b in spans)


def module_ports(masked):
    """Identifiers declared as input/output/inout anywhere in the file (ANSI or non-ANSI style)."""
    ports = set()
    for m in re.finditer(r"\b(?:input|output|inout)\b([^;)]*?)(?=[;)]|\b(?:input|output|inout)\b)", masked, re.S):
        body = re.sub(r"\[[^\]]*\]", " ", m.group(1))
        body = re.sub(r"=[^,]*", " ", body)
        for w in IDENT.findall(body):
            if w not in KEYWORDS:
                ports.add(w)
    return ports


def includes(masked_with_strings):
    return re.findall(r'`include\s+"([^"]+)"', masked_with_strings)


class Plan(object):
    """All edits of one spec, computed against a given set of file texts (so it can run forward or backward)."""

    def __init__(self, spec, texts=None, reverse=False):
        self.moves = [(e["old"], e["new"]) for e in spec if e.get("kind") == "file"]
        self.manual = set()
        for e in spec:
            if e.get("kind") == "manual":
                self.manual |= set(e["files"])
        #   例化名条目先做:它们占住的位置(例化语句里的实例名),后面同名的模块改名(tree)要让开
        body = [e for e in spec if e.get("kind") not in ("file", "manual")]
        self.spec = [e for e in body if e.get("kind") == "instance"] + [e for e in body if e.get("kind") != "instance"]
        self.reverse = reverse
        self.claimed = set()   # (path, pos):已经被例化名条目改掉的位置
        self.rtl = walk(RTL_EXT)
        self._texts = dict(texts or {})
        self.errors, self.notes = [], []
        self.edits = {}        # path -> list of (pos, old, new)
        self.stats = []

    def here(self, path):
        """spec 里的路径(新旧都行)-> 当前工作区里的路径:正向时还没 git mv,用旧路径;反向时用新路径。"""
        path = path.replace("\\", "/")
        for old, new in self.moves:
            if self.reverse and path == old:
                return new
            if not self.reverse and path == new:
                return old
        return path

    def text(self, path):
        if path not in self._texts:
            self._texts[path] = read(path)
        return self._texts[path]

    _other = None
    _other_txt = {}

    def other_files(self):
        if Plan._other is None:
            Plan._other = walk(OTHER_EXT)
        return Plan._other

    def other_text(self, path):
        if path not in Plan._other_txt:
            try:
                Plan._other_txt[path] = read(path)
            except (IOError, OSError):
                Plan._other_txt[path] = ""
        return Plan._other_txt[path]

    def constraint_files(self):
        return [p for p in self.other_files() if p.endswith((".xdc", ".tcl")) and p.startswith(("fpga/", "src/"))]

    def add(self, path, pos, old, new):
        if (path, pos) in self.claimed:
            return
        self.edits.setdefault(path, []).append((pos, old, new))

    def instance_positions(self, path, name):
        """例化语句里实例名的位置(`TYPE [#(…)] name [范围] (`),以及本文件里以它开头的层次引用(`name.x`)。"""
        src = self.text(path)
        masked = code_mask(src)
        out = []
        for knd, pos in self.occurrences(path, name, ("code",)):
            if classify(src, pos) != "bare":
                continue
            j = pos + len(name)
            while j < len(masked) and masked[j] in " \t\r\n":
                j += 1
            if masked.startswith(".", j):
                out.append((pos, "hier")); continue
            if masked.startswith("[", j):
                j = masked.find("]", j) + 1
                while j < len(masked) and masked[j] in " \t\r\n":
                    j += 1
            if not masked.startswith("(", j):
                continue
            k = pos - 1
            while k >= 0 and masked[k] in " \t\r\n":
                k -= 1
            if k >= 0 and masked[k] == ")":
                # `#( … )` 参数表之后:往回配平括号,前面应是 '#'
                depth, q = 0, k
                while q >= 0:
                    if masked[q] == ")":
                        depth += 1
                    elif masked[q] == "(":
                        depth -= 1
                        if depth == 0:
                            break
                    q -= 1
                q -= 1
                while q >= 0 and masked[q] in " \t\r\n":
                    q -= 1
                if q >= 0 and masked[q] == "#":
                    out.append((pos, "inst"))
                continue
            e = k + 1
            while k >= 0 and (masked[k].isalnum() or masked[k] in "_$"):
                k -= 1
            prev = masked[k + 1:e]
            if prev and IDENT.fullmatch(prev) and prev not in KEYWORDS and (k < 0 or masked[k] not in ".`"):
                out.append((pos, "inst"))
        return out

    def run_instance(self, e, old, new, tag):
        """kind=instance:只改例化名(和以它开头的本文件层次引用),不碰同名的模块名 / 端口名 / 信号名。"""
        n = 0
        for f in e["files"]:
            path = self.here(f)
            src = self.text(path)
            if not self.reverse:
                for knd, pos in self.occurrences(path, new, ("code",)):
                    if classify(src, pos) == "bare":
                        self.errors.append("%s: 新名字已存在于 %s:%d" % (tag, path, src.count("\n", 0, pos) + 1)); break
            hits = self.instance_positions(path, old)
            if not any(k == "inst" for _, k in hits):
                self.errors.append("%s: %s 里没有叫这个名字的例化" % (tag, path))
            for pos, k in hits:
                self.edits.setdefault(path, []).append((pos, old, new))
                self.claimed.add((path, pos))
                n += 1
        self.stats.append((tag, "inst", n, 0, 0))

    _segs = {}

    def occurrences(self, path, name, kinds=("code", "comment")):
        src = self.text(path)
        if name not in src:
            return
        key = (path, id(src))
        if key not in self._segs:
            self._segs[key] = segments(src)
        for kind, a, b in self._segs[key]:
            if kind not in kinds:
                continue
            for m in re.finditer(r"(?<![\w$])" + re.escape(name) + r"(?![\w$])", src[a:b]):
                yield kind, a + m.start()

    def run(self):
        hdr_by_base = {}
        for p in self.rtl:
            hdr_by_base.setdefault(os.path.basename(p), []).append(p)
        for e in self.spec:
            old, new = (e["new"], e["old"]) if self.reverse else (e["old"], e["new"])
            scope, kind = e.get("scope", "file"), e.get("kind", "signal")
            do_comments = e.get("comments", True)
            tag = "%s -> %s" % (e["old"], e["new"])
            if not IDENT.fullmatch(new) or new in KEYWORDS:
                self.errors.append("%s: 新名字不是合法标识符或是关键字" % tag); continue
            if kind == "instance":
                self.run_instance(e, old, new, tag)
                continue
            files = self.rtl if scope == "tree" else [self.here(f) for f in e["files"]]
            if scope == "tree":
                files = [f for f in files if e.get("within") is None or f.startswith(tuple(e["within"]))]
            n_code = n_cmt = n_conn = 0
            for path in files:
                if path in GENERATED:
                    if any(True for _ in self.occurrences(path, old)):
                        self.notes.append("%s: %s 是生成器镜像,里面有这个名字 —— 改生成器后重生成" % (tag, path))
                    continue
                src = self.text(path)
                # collision: the new name must not already exist in this scope
                if not self.reverse:
                    for knd, pos in self.occurrences(path, new, ("code",)):
                        c = classify(src, pos)
                        if kind == "macro" and c != "macro":
                            continue
                        if kind != "macro" and (c == "macro" or (scope == "file" and c == "dotted")):
                            continue
                        ln = src.count("\n", 0, pos) + 1
                        self.errors.append("%s: 新名字已存在于 %s:%d" % (tag, path, ln)); break
                    # 注释也跟着改时,新名字不能已经出现在这个文件的注释里(否则反向映射不唯一,verify 过不了)
                    if do_comments and (kind != "macro" or e.get("comment_words")) \
                            and any(True for _ in self.occurrences(path, old, ("comment",))):
                        for knd, pos in self.occurrences(path, new, ("comment",)):
                            ln = src.count("\n", 0, pos) + 1
                            self.errors.append("%s: 新名字已出现在注释里 %s:%d(换个名字,或加 \"comments\": false)"
                                               % (tag, path, ln)); break
                if scope == "file" and kind != "macro" and not self.reverse:
                    masked = code_mask(src)
                    if "port_of" not in e and old in module_ports(masked):
                        self.errors.append("%s: %s 里它是端口,要写 port_of" % (tag, path))
                    for inc in includes(src):
                        for hp in hdr_by_base.get(os.path.basename(inc), []):
                            if any(classify(self.text(hp), pos) == "bare" for _, pos in self.occurrences(hp, old, ("code",))):
                                self.errors.append("%s: 该名字也出现在 %s include 的 %s 里" % (tag, path, hp))
                keep = set(e.get("keep_lines", {}).get(path, [])) if isinstance(e.get("keep_lines"), dict) else set()
                for knd, pos in self.occurrences(path, old):
                    if knd == "comment" and not do_comments:
                        continue
                    if keep and knd == "comment" and src.count("\n", 0, pos) + 1 in keep:
                        continue
                    c = classify(src, pos) if knd == "code" else "bare"
                    if kind == "macro":
                        if knd == "code" and c != "macro":
                            continue
                        if knd == "comment" and not e.get("comment_words") \
                                and not (pos > 0 and src[pos - 1] == "`") and not directive_operand(src, pos):
                            continue
                    else:
                        if c == "macro":
                            continue
                        if scope == "file" and c == "dotted":
                            continue
                    self.add(path, pos, old, new)
                    if knd == "code":
                        n_code += 1
                    else:
                        n_cmt += 1
            for path in [self.here(f) for f in e.get("also_dotted_in", [])]:
                # 层次引用(tb 里的 dut.u_x.old):该文件里所有 `.old` 一并改 —— 写这一项的人要先确认
                # 这个文件里的 `.old` 全都指向本条目的那个信号。
                src = self.text(path)
                hit = 0
                for knd, pos in self.occurrences(path, old, ("code",)):
                    if classify(src, pos) == "dotted":
                        self.add(path, pos, old, new); n_conn += 1; hit += 1
                if not hit:
                    self.errors.append("%s: also_dotted_in 的 %s 里没有 .%s" % (tag, path, old))
            if "port_of" in e:
                mod = e["port_of"]
                for path in self.rtl:
                    if path in GENERATED:
                        src = self.text(path)
                        spans = inst_spans(code_mask(src), mod)
                        if any(in_spans(pos, spans) and classify(src, pos) == "dotted"
                               for _, pos in self.occurrences(path, old, ("code",))):
                            self.notes.append("%s: 生成器镜像 %s 里例化了 %s 并连了这个端口 —— 改生成器后重生成" % (tag, path, mod))
                        continue
                    src = self.text(path)
                    if mod not in src:
                        continue
                    spans = inst_spans(code_mask(src), mod)
                    if not spans:
                        continue
                    for knd, pos in self.occurrences(path, old, ("code",)):
                        if in_spans(pos, spans) and classify(src, pos) == "dotted":
                            self.add(path, pos, old, new); n_conn += 1
                    if not self.reverse:
                        for knd, pos in self.occurrences(path, new, ("code",)):
                            if in_spans(pos, spans) and classify(src, pos) == "dotted":
                                self.errors.append("%s: %s 的例化里已有 .%s (%s)" % (tag, mod, new, path))
            self.stats.append((tag, scope, n_code, n_cmt, n_conn))
            if not self.reverse:
                self.report_elsewhere(e, old, files)
        return self

    def report_elsewhere(self, e, old, files):
        tag = "%s -> %s" % (e["old"], e["new"])
        scope = e.get("scope", "file")
        pat = re.compile(r"(?<![\w$])" + re.escape(old) + r"(?![\w$])")
        for path in files:
            for knd, pos in self.occurrences(path, old, ("string",)):
                src = self.text(path)
                self.notes.append("%s: 字符串里也有(不改) %s:%d" % (tag, path, src.count("\n", 0, pos) + 1))
        # 约束 / 构建脚本按名字找网表对象(get_cells / get_nets 的通配、ILA 探针名):出现就要人看
        for path in self.constraint_files():
            src = self.other_text(path)
            if old in src and re.search(r"(?<![A-Za-z0-9])" + re.escape(old) + r"(?![A-Za-z0-9])", src.replace("_reg", "")):
                self.notes.append("%s: 约束/构建脚本里出现这个名字,先看 %s" % (tag, path))
        if scope == "file" and e.get("kind", "signal") != "macro":
            fs = set(files) | set(self.here(f) for f in e.get("also_dotted_in", []))
            hits = []
            for path in self.rtl:
                if path in fs:
                    continue
                src = self.text(path)
                if old not in src:
                    continue
                spans = inst_spans(code_mask(src), e["port_of"]) if "port_of" in e else []
                for knd, pos in self.occurrences(path, old, ("code",)):
                    if classify(src, pos) == "dotted" and not in_spans(pos, spans):
                        hits.append("%s:%d" % (path, src.count("\n", 0, pos) + 1))
            if hits and not e.get("dotted_elsewhere_ok"):
                self.notes.append("%s: 别的文件里有 .%s(若是指向本模块的层次引用需手工处理): %s%s"
                                  % (tag, old, ", ".join(hits[:6]), " …共 %d 处" % len(hits) if len(hits) > 6 else ""))
        if e.get("scope") == "tree" or "port_of" in e or e.get("kind") == "macro":
            hits = []
            for path in self.other_files():
                src = self.other_text(path)
                if old in src and pat.search(src):
                    hits.append("%s(%d)" % (path, len(pat.findall(src))))
            if hits:
                self.notes.append("%s: 非 RTL 文件里也出现: %s%s" % (tag, ", ".join(hits[:8]),
                                                                " …共 %d 个文件" % len(hits) if len(hits) > 8 else ""))

    def result(self):
        """path -> new text. Overlapping/duplicate edits (same position from two entries) are an error."""
        out = {}
        for path, eds in self.edits.items():
            src = self.text(path)
            eds = sorted(set(eds))
            # 同一个文件里两个不同的旧名不能改成同一个新名(那等于把两根线并成一根)。
            # 例外:`.name(` 连接属于被例化模块的名字空间,与本文件的局部名互不相干,分开算。
            owner = {}
            for pos, old, new in eds:
                space = "dotted" if prev_nonspace(src, pos) == "." else "local"
                prev = owner.setdefault((space, new), old)
                if prev != old and not self.reverse:
                    self.errors.append("%s: %s 和 %s 都要改成 %s" % (path, prev, old, new))
                    owner[(space, new)] = old
            for (p1, o1, _), (p2, _, _) in zip(eds, eds[1:]):
                if p2 < p1 + len(o1):
                    self.errors.append("%s: 两条规则改到同一处(偏移 %d)" % (path, p1))
            buf, last = [], 0
            for pos, old, new in eds:
                assert src[pos:pos + len(old)] == old
                buf.append(src[last:pos]); buf.append(new); last = pos + len(old)
            buf.append(src[last:])
            out[path] = "".join(buf)
        return out


def tokens(src):
    """Code tokens only (comments dropped; strings kept as one token)."""
    out = []
    for kind, a, b in segments(src):
        if kind == "comment":
            continue
        if kind == "string":
            out.append(src[a:b]); continue
        out.extend(re.findall(r"[A-Za-z_][A-Za-z0-9_$]*|`[A-Za-z_][A-Za-z0-9_$]*|\d[\w']*|\S", src[a:b]))
    return out


def git_head(path):
    return subprocess.check_output(["git", "show", "HEAD:" + path], cwd=ROOT).decode("latin-1")


def write_table(spec, out_path, title):
    """对照表(给拿着旧名字来 grep 的人):按文件所在目录分节,一行一个改名。"""
    def where(e):
        if e.get("scope") == "tree":
            w = e.get("within")
            return "全树" if not w else "全树(限 " + "、".join(x.replace("src/operator/", "") for x in w) + ")"
        fs = [f.replace("\\", "/").replace("src/operator/", "") for f in e["files"]]
        return "<br>".join("`%s`" % f for f in fs)

    def section(e):
        if e.get("scope") == "tree":
            return "跨目录"
        p = e["files"][0].replace("\\", "/").replace("src/operator/", "").split("/")
        return "/".join(p[:2]) if len(p) > 2 else p[0] if len(p) > 1 else "(根目录)"

    kinds = {"signal": "信号"}
    groups = {}
    for e in spec:
        groups.setdefault(section(e), []).append(e)
    lines = ["# " + title, "",
             "由 `python scripts/rtl_rename.py table` 从同目录的改名规格(`.json`)生成,不要手改。",
             "拿着旧名字找不到东西时查这张表;「为什么」一栏是改名时写下的理由。",
             "", "共 %d 条。类别:局部 = 只在所列文件内;端口 = 该模块的端口或参数(所有例化处的连接一并改了);"
             "全树 = 所有文件里的同名标识符;宏 = `` `define `` 的名字。" % len(spec), ""]
    for sec in sorted(groups):
        lines += ["## " + sec, "", "| 旧名 | 新名 | 类别 | 在哪 | 为什么 |", "|---|---|---|---|---|"]
        for e in groups[sec]:
            kind = "宏" if e.get("kind") == "macro" else ("全树" if e.get("scope") == "tree" else
                                                         ("端口(`%s`)" % e["port_of"] if "port_of" in e else "局部"))
            #   `](` 会被当成 markdown 链接(理由里常有 `x[i](说明)` 这种写法),拆开
            why = (e.get("why") or "").replace("|", "\\|").replace("\n", " ").replace("](", "] (")
            lines.append("| `%s` | `%s` | %s | %s | %s |" % (e["old"], e["new"], kind, where(e), why))
        lines.append("")
    with open(out_path, "w", encoding="utf-8", newline="\n") as f:
        f.write("\n".join(lines))
    print("对照表 -> %s (%d 条, %d 节)" % (out_path, len(spec), len(groups)))


def main(argv):
    #   Windows 控制台默认代码页打不出这里的中文提示(会在最后一行 print 上抛 UnicodeEncodeError)
    for stream in (sys.stdout, sys.stderr):
        try:
            stream.reconfigure(encoding="utf-8")
        except (AttributeError, ValueError):
            pass
    if len(argv) >= 4 and argv[1] == "table":
        with open(argv[2], encoding="utf-8") as f:
            spec = [e for e in json.load(f) if not e.get("skip")]
        write_table(spec, argv[3], argv[4] if len(argv) > 4 else "RTL 改名对照表")
        return 0
    if len(argv) >= 3 and argv[1] == "comment-only":
        # 证明「相对某个提交,RTL 只动了注释和空白」:逐文件比去掉注释后的 token 流
        rev = argv[2]
        only = argv[3:] or None
        names = subprocess.check_output(["git", "diff", "--name-status", rev], cwd=ROOT).decode().split("\n")
        bad = n = 0
        for row in names:
            if not row.strip():
                continue
            st, path = row.split("\t")[0], row.split("\t")[-1]
            if not path.endswith(RTL_EXT) or (only and not path.startswith(tuple(only))):
                continue
            n += 1
            if st[0] in "AD":
                bad += 1; print("  [失败] 新增/删除了文件: " + path); continue
            old = subprocess.check_output(["git", "show", "%s:%s" % (rev, path)], cwd=ROOT).decode("latin-1")
            t0, t1 = tokens(old), tokens(read(path))
            if t0 != t1:
                bad += 1
                k = next((i for i, (a, b) in enumerate(zip(t0, t1)) if a != b), min(len(t0), len(t1)))
                print("  [失败] 代码 token 变了: %s  (第 %d 个 token: %r -> %r)"
                      % (path, k, " ".join(t0[k:k + 6]), " ".join(t1[k:k + 6])))
        print("comment-only vs %s: %d 个改动的 RTL 文件;%s" % (rev, n, "代码 token 全部相同" if not bad else "%d 个失败" % bad))
        return 1 if bad else 0
    if len(argv) != 3 or argv[1] not in ("plan", "apply", "verify"):
        print(__doc__); return 2
    mode = argv[1]
    with open(argv[2], encoding="utf-8") as f:
        spec = json.load(f)
    spec = [e for e in spec if not e.get("skip")]

    if mode in ("plan", "apply"):
        plan = Plan(spec).run()
        new = plan.result()
        for tag, scope, nc, nm, nn in plan.stats:
            print("  %-58s %-4s 代码 %3d  注释 %3d  例化连接 %3d" % (tag, scope, nc, nm, nn))
        for n in plan.notes:
            print("  [留意] " + n)
        for e in plan.errors:
            print("  [拒绝] " + e)
        zero = [s[0] for s in plan.stats if s[2] + s[4] == 0]
        for z in zero:
            print("  [拒绝] %s: 代码里一处都没匹配到(名字写错了?)" % z)
        bad_moves = []
        for old, newp in plan.moves:
            if not os.path.isfile(os.path.join(ROOT, old)):
                bad_moves.append("文件改名 %s -> %s: 旧文件不存在" % (old, newp))
            elif os.path.exists(os.path.join(ROOT, newp)) and old.lower() != newp.lower():
                bad_moves.append("文件改名 %s -> %s: 新文件已存在" % (old, newp))
        for e in bad_moves:
            print("  [拒绝] " + e)
        if plan.errors or zero or bad_moves:
            print("前置条件不满足,未写盘。"); return 1
        print("%d 条规则,%d 个文件,%d 处替换,%d 个文件改名"
              % (len(plan.spec), len(new), sum(len(v) for v in plan.edits.values()), len(plan.moves)))
        if mode == "apply":
            for path, text in new.items():
                write(path, text)
            for old, newp in plan.moves:
                os.makedirs(os.path.dirname(os.path.join(ROOT, newp)), exist_ok=True)
                if old.lower() == newp.lower():
                    #   只差大小写:Windows 上要分两步 git mv
                    subprocess.check_call(["git", "mv", old, newp + ".tmp_case"], cwd=ROOT)
                    subprocess.check_call(["git", "mv", newp + ".tmp_case", newp], cwd=ROOT)
                else:
                    subprocess.check_call(["git", "mv", old, newp], cwd=ROOT)
            print("已写盘。接着跑 verify。")
        return 0

    # verify: (1) reverse-apply to the working tree == HEAD, byte for byte; (2) independent token comparison
    changed = subprocess.check_output(["git", "diff", "--name-only", "--no-renames", "HEAD"], cwd=ROOT).decode().split()
    back = Plan(spec, reverse=True).run()
    moved_from = dict((new, old) for old, new in back.moves)
    moved_old = set(moved_from.values())
    bad = 0
    for old, new in back.moves:
        if not os.path.isfile(os.path.join(ROOT, new)) or (old.lower() != new.lower() and os.path.isfile(os.path.join(ROOT, old))):
            bad += 1; print("  [失败] 文件改名没做全: %s -> %s" % (old, new))
    changed = [c for c in changed if c.endswith(RTL_EXT) and c not in moved_old]
    restored = back.result()
    names = {}
    for e in back.spec:
        names.setdefault(e["old"], set()).add(e["new"])
    #   手改条目可以带 "tokens": {旧: 新}:工具认不出、只能手改的名字(例化名后跟 `else 之类),也只许按这张表变
    for e in spec:
        if e.get("kind") == "manual":
            for o, n in e.get("tokens", {}).items():
                names.setdefault(o, set()).add(n)
    for path in changed:
        if path in GENERATED:
            print("  (生成器镜像 %s 不在本证明范围内,由 gen-artifacts 自检覆盖)" % path); continue
        head = git_head(moved_from.get(path, path))
        got = restored.get(path, read(path))
        if got != head and path in back.manual:
            #   规格里登记成「手改」的文件(测试台里穿过好几层的层次路径):不要求反向映射能还原,
            #   只做下面的 token 比较 —— 变化的每个 token 仍必须是映射表里的一对
            print("  (手改文件,只比 token:%s)" % path)
        elif got != head:
            if tokens(got) != tokens(head):
                bad += 1; print("  [失败] 反向映射后与 HEAD 不同: " + path); continue
            #   代码 token 一致、只有注释对不回去:注释里另有手改(比如注释里带通配符的宏名),不算失败
            print("  (反向映射后只有注释与 HEAD 不同:%s)" % path)
        t0, t1 = tokens(head), tokens(read(path))
        if len(t0) != len(t1):
            bad += 1; print("  [失败] token 数不同: %s (%d vs %d)" % (path, len(t0), len(t1))); continue
        for a, b in zip(t0, t1):
            if a != b and b.lstrip("`") not in names.get(a.lstrip("`"), ()):
                bad += 1; print("  [失败] 映射表之外的 token 变化: %s  %s -> %s" % (path, a, b)); break
    untouched = [p for p in restored if p not in changed]
    for p in untouched:
        bad += 1; print("  [失败] 规则命中但文件没变(规则没应用全?): " + p)
    print("verify: %d 个改动的 RTL 文件;%s" % (len(changed), "全部通过" if not bad else "%d 处失败" % bad))
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
