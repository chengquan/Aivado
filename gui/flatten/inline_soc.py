#!/usr/bin/env python3
"""源码级结构内联器(我们自己的,不用 yosys):把 wrapper 模块的一个子实例,替换成子模块的 body,
产【干净可读】的单层 Verilog——子模块内部信号加实例名前缀防撞,子端口换成父连接线,参数代入值。
目标:biriscv_soc ← soc ← aivado_acc_flat 三层 wrapper 合成一层 biriscv_soc,叶子 IP 保留为实例。

只针对本仓库这三个结构化 wrapper(实例 + 连线 + assign + always + 一个 generate),不是通用前端。
【解析原语】(parse ports / find instance / conn map)是正确性的关键,要先做扎实。
"""
import re

# ---------- 词法:去注释(保留 (* attr *)),保留换行结构 ----------
def strip_comments(s):
    s = re.sub(r'/\*.*?\*/', '', s, flags=re.S)     # 块注释
    s = re.sub(r'//[^\n]*', '', s)                  # 行注释
    return s

# ---------- 取一个 module 的整段文本(module..endmodule)----------
#   性能:【先定位 module 头,再从该位置找第一个 endmodule】。module/endmodule 不嵌套,
#     结果与 `\bmodule\s+NAME\b(.*?)\bendmodule`(re.S)逐字相同,但没有非贪婪 `.*?` 逐字符展开的回溯
#     (建端口索引时每个模块调一次,约 2,286 次;回溯版让 `aivado generate` 多花约 7.5 秒)。
#     pos 让调用方把已经 finditer 出来的模块起点传进来,省掉「再从文件头扫一遍找同一个 module」。
_RE_ENDMODULE = re.compile(r'\bendmodule\b')

def get_module(src, name, pos=0):
    m = re.compile(r'\bmodule\s+' + re.escape(name) + r'\b').search(src, pos)
    if not m:
        return None
    e = _RE_ENDMODULE.search(src, m.start())
    return src[m.start():e.end()] if e else None

# ---------- 把 module 文本切成 (param_text, port_text, body) ----------
def split_module(mtext):
    i = mtext.find('module')
    j = re.search(r'\bmodule\s+\w+', mtext, re.S).end()   # 到模块名后
    rest = mtext[j:]
    param_text = ''
    k = 0
    # 可选 #( ... )
    mp = re.match(r'\s*#\s*\(', rest)
    if mp:
        depth = 0; a = rest.find('#'); p = rest.find('(', a)
        depth = 1; q = p + 1
        while q < len(rest) and depth:
            if rest[q] == '(': depth += 1
            elif rest[q] == ')': depth -= 1
            q += 1
        param_text = rest[p+1:q-1]
        rest = rest[q:]
    # 端口 ( ... )
    p = rest.find('('); depth = 1; q = p + 1
    while q < len(rest) and depth:
        if rest[q] == '(': depth += 1
        elif rest[q] == ')': depth -= 1
        q += 1
    port_text = rest[p+1:q-1]
    body = rest[q:]
    body = body[body.find(';')+1: body.rfind('endmodule')]
    return param_text, port_text, body

# ---------- 解析 ANSI 端口:[(name, dir, width_expr)] ----------
def parse_ports(port_text):
    out = []
    # 逐个 input/output/inout 声明(可能一行多个逗号分隔的同类型端口,少见,这里按单个处理)
    for m in re.finditer(
        r'\b(input|output|inout)\b\s*(?:reg|wire|logic)?\s*(\[[^\]]*\])?\s*([A-Za-z_]\w*)', port_text):
        out.append((m.group(3), m.group(1), (m.group(2) or '').strip()))
    return out

# ---------- 解析 #(parameter ...) 默认值:{name: default} ----------
def parse_params(param_text):
    d = {}
    for m in re.finditer(
        r'\bparameter\b\s*(?:integer|signed)?\s*(?:\[[^\]]*\]\s*)?([A-Za-z_]\w*)\s*=\s*([^,]+)', param_text):
        d[m.group(1)] = m.group(2).strip()
    return d

# ---------- 在父 body 里找子实例:child #(...)? inst ( .p(n), ... ) ;(平衡括号匹配,不怕嵌套)----------
def _bal(s, i):
    """s[i]=='(' → 返回配对 ')' 之后的下标。"""
    depth = 1; i += 1
    while i < len(s) and depth:
        if s[i] == '(': depth += 1
        elif s[i] == ')': depth -= 1
        i += 1
    return i
def find_instance(parent_body, child_name):
    for m in re.finditer(r'\b' + re.escape(child_name) + r'\b', parent_body):
        i = m.end(); n = len(parent_body)
        while i < n and parent_body[i] in ' \t\n': i += 1
        param_text = ''
        if i < n and parent_body[i] == '#':
            i += 1
            while i < n and parent_body[i] in ' \t\n': i += 1
            if i < n and parent_body[i] == '(':
                a = i; i = _bal(parent_body, i); param_text = parent_body[a:i]
                while i < n and parent_body[i] in ' \t\n': i += 1
        mn = re.match(r'([A-Za-z_]\w*)', parent_body[i:])
        if not mn: continue
        inst = mn.group(1); i += mn.end()
        while i < n and parent_body[i] in ' \t\n': i += 1
        if i >= n or parent_body[i] != '(': continue     # 不是实例(可能是声明/引用)
        cs = i; i = _bal(parent_body, i)
        semi = parent_body.find(';', i)
        return {'start': m.start(), 'end': semi + 1, 'inst': inst,
                'param_text': param_text, 'conn_text': parent_body[cs+1:i-1]}
    return None

# ---------- 解析连接表 .port(net) → {port: net_expr} ----------
def parse_conns(conn_text):
    d = {}
    for m in re.finditer(r'\.\s*(\w+)\s*\(\s*((?:[^()]|\([^()]*\))*?)\s*\)', conn_text):
        d[m.group(1)] = m.group(2).strip()
    return d

# ---------- 解析参数覆盖 #(.P(v), ...) → {P: v} ----------
def parse_param_over(param_text):
    d = {}
    inner = param_text[param_text.find('(')+1: param_text.rfind(')')] if '(' in param_text else ''
    for m in re.finditer(r'\.\s*(\w+)\s*\(\s*((?:[^()]|\([^()]*\))*?)\s*\)', inner):
        d[m.group(1)] = m.group(2).strip()
    return d


# ---------- 条件预处理:解析 `ifdef/`ifndef/`else/`elsif/`endif(给定已定义宏集合)----------
#   宏(`FOO)原样保留(综合器解析);只消解【条件编译】,好让实例头/端口表连成一片可解析。
def preprocess(text, defined):
    out = []; stack = []   # stack: list of (active_now, any_taken)
    def emitting():
        return all(a for a, _ in stack)
    for line in text.split('\n'):
        s = line.strip()
        m = re.match(r'`(ifdef|ifndef|elsif|else|endif)\b\s*(\w+)?', s)
        if m:
            d = m.group(1); name = m.group(2)
            if d == 'ifdef':
                stack.append((name in defined, name in defined))
            elif d == 'ifndef':
                stack.append((name not in defined, name not in defined))
            elif d == 'elsif':
                act, taken = stack[-1]
                now = (not taken) and (name in defined)
                stack[-1] = (now, taken or now)
            elif d == 'else':
                act, taken = stack[-1]
                stack[-1] = (not taken, True)
            elif d == 'endif':
                if stack: stack.pop()
            continue        # 指令行本身不输出
        if emitting():
            out.append(line)
    return '\n'.join(out)

# ---------- 收集子 body 里要加前缀的内部名(信号/实例/genvar/generate 标签)----------
def collect_internals(body):
    names = set()
    for m in re.finditer(r'\b(?:wire|reg|logic|localparam|genvar|integer)\b\s*(?:signed\s*)?(?:\[[^\]]*\]\s*)?([A-Za-z_]\w*)', body):
        names.add(m.group(1))
    for m in re.finditer(r'\b(?:wire|reg|logic)\b\s*(?:signed\s*)?(?:\[[^\]]*\]\s*)?([A-Za-z_]\w*(?:\s*,\s*[A-Za-z_]\w*)+)\s*;', body):
        for nm in re.split(r'\s*,\s*', m.group(1)): names.add(nm.strip())
    for m in re.finditer(r'\b[A-Za-z_]\w*\s*(?:#\s*\((?:[^()]|\([^()]*\))*\)\s*)?(u_\w+|g_\w+|\w+_inst)\s*\(', body):
        names.add(m.group(1))
    for m in re.finditer(r'\bbegin\s*:\s*([A-Za-z_]\w*)', body): names.add(m.group(1))
    return names

_KW = set("wire reg logic input output inout parameter localparam assign always begin end module endmodule "
          "generate endgenerate genvar integer if else for posedge negedge or and not case endcase default "
          "signed unsigned function endfunction task endtask initial".split())

def word_sub(text, name, repl):
    if name in _KW: return text
    return re.sub(r'(?<![\w.`])' + re.escape(name) + r'(?![\w])', lambda m: repl, text)

def _ports_of(ports_text):
    return parse_ports(ports_text)

# ---------- 核心:把 parent 里的 child 实例内联成 child body ----------
def inline_child(parent_mtext, child_mtext, child_name, defined):
    parent_mtext = preprocess(parent_mtext, defined)
    child_mtext  = preprocess(child_mtext, defined)
    _, _, pbody = split_module(parent_mtext)
    cparam, cports_t, cbody = split_module(child_mtext)
    inst = find_instance(pbody, child_name)
    if not inst:
        raise RuntimeError("未找到 %s 实例" % child_name)
    conns = parse_conns(inst['conn_text'])
    povr  = parse_param_over(inst['param_text'])
    cdefault = parse_params(cparam)
    pvals = {k: povr.get(k, cdefault.get(k)) for k in cdefault}
    prefix = inst['inst'] + "__"
    cport_names = set(p[0] for p in _ports_of(cports_t))
    internals = collect_internals(cbody) - cport_names - set(cdefault)
    nb = cbody
    for pn, pv in pvals.items():                 # 参数代入(简单标识符/数字不加多余括号,防嵌套括号)
        if pv is None: continue
        pv = pv.strip()
        rep = pv if re.fullmatch(r"[\w'`.]+", pv) else "(" + pv + ")"
        nb = word_sub(nb, pn, rep)
    for nm in sorted(internals, key=len, reverse=True):   # 内部名加前缀(长的先,防子串)
        nb = word_sub(nb, nm, prefix + nm)
    aliases = []
    for cp, net in conns.items():                # 子端口 → 父连接线
        net = (net or "").strip()
        if re.fullmatch(r'[A-Za-z_]\w*', net):
            nb = word_sub(nb, cp, net)
        elif net == "":
            nb = word_sub(nb, cp, prefix + cp + "_nc")
            aliases.append("  wire " + prefix + cp + "_nc;")
        else:
            al = prefix + cp + "_al"
            aliases.append("  wire [1023:0] " + al + ";  assign " + al + " = " + net + ";")
            nb = word_sub(nb, cp, al)
    inlined = ("  // ===== 内联 %s(实例 %s)=====\n" % (child_name, inst['inst'])
               + "\n".join(aliases) + "\n" + nb + "\n  // ===== 内联结束 =====\n")
    new_pbody = pbody[:inst['start']] + inlined + pbody[inst['end']:]
    # 用新 body 重装 parent(保留 parent 头部到端口 ');')
    head = parent_mtext[:parent_mtext.find(';', parent_mtext.rfind(')', 0, parent_mtext.find(pbody)))+1] \
        if pbody in parent_mtext else None
    hm = re.search(r'(module\s+\w+.*?\);)', parent_mtext, re.S)
    return hm.group(1) + "\n" + new_pbody + "\nendmodule\n"


# ---------- 取文件里 module 之前的【前导】(`include / `define / `ifdef 宏定义)----------
def file_preamble(raw, modname):
    m = re.search(r'\bmodule\s+' + re.escape(modname) + r'\b', raw)
    return raw[:m.start()] if m else ""

# ---------- 声明提顶:把 depth-0 的纯声明(wire/reg [w]? a,b,c;)提到 body 最前,消 use-before-declare ----------
def hoist_decls(body):
    depth = 0; decls = []; rest = []
    for ln in body.split('\n'):
        s = ln.strip()
        code = s.split('//')[0]
        is_decl = (depth == 0 and re.match(r'^(wire|reg)\b', s) and '=' not in code
                   and '(' not in code and code.rstrip().endswith(';'))
        (decls if is_decl else rest).append(ln)
        for t in re.findall(r'\b(begin|generate|case[xz]?|function|task|fork|end|endgenerate|endcase|endfunction|endtask|join)\b', code):
            if t in ('begin', 'generate', 'function', 'task', 'fork') or t.startswith('case'): depth += 1
            else: depth -= 1
    return "  // ---- 声明提顶(消 use-before-declare)----\n" + '\n'.join(decls) + '\n' + '\n'.join(rest)

# ---------- 一把梭:把 biriscv_soc←soc←aivado_acc_flat 内联成扁平 biriscv_soc(带前导宏)----------
def flatten(src_root, defines, acc_file="src/operator/top/aivado_acc_flat_pc.v"):
    import os
    def RAW(p): return open(os.path.join(src_root, p), encoding="utf-8", errors="ignore").read()
    def MOD(p, name): return get_module(strip_comments(RAW(p)), name)
    biriscv = MOD("src/soc/biriscv_soc.v", "biriscv_soc")
    socm    = MOD("src/soc/soc.v", "soc")
    accm    = MOD(acc_file, "aivado_acc_flat")
    step1 = inline_child(biriscv, socm, "soc", defines)
    step2 = inline_child(step1, accm, "aivado_acc_flat", defines)
    # 声明提顶:消 use-before-declare(Vivado 对首用未声明网会假定 1-bit → 截断总线)
    hm = re.search(r'(module\s+\w+.*?\);)', step2, re.S)
    body = step2[hm.end(): step2.rfind('endmodule')]
    step2 = hm.group(1) + "\n" + hoist_decls(body) + "\nendmodule\n"
    # 前导:合并 soc + acc 的 module 前文本(`include/`define),`include 去重
    incs, rest = [], []
    for path, name in (("src/soc/soc.v", "soc"), (acc_file, "aivado_acc_flat")):
        for line in file_preamble(RAW(path), name).split("\n"):
            st = line.strip()
            if st.startswith("`include"):
                if st not in incs: incs.append(st)
            elif st.startswith("`") or (st and not st.startswith("//")):
                rest.append(line)
    header = ("// biriscv_soc_flat.v —— biriscv_soc←soc←aivado_acc_flat 结构内联(纯 Python,勿 yosys)。\n"
              "//   所有叶子 IP(CPU/算子/AXI/外设)平铺在同一层,层次 = GUI 画布。保留 biriscv_soc 参数。\n"
              + "\n".join(incs) + "\n" + "\n".join(rest) + "\n")
    return header + step2


if __name__ == "__main__":
    import sys, os
    ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
    def L(p): return strip_comments(open(os.path.join(ROOT, p), encoding="utf-8", errors="ignore").read())
    biriscv = get_module(L("src/soc/biriscv_soc.v"), "biriscv_soc")
    soc     = get_module(L("src/soc/soc.v"), "soc")
    print("=== 解析原语自检 ===")
    bp, bpo, bb = split_module(biriscv)
    print("biriscv_soc 端口数:", len(parse_ports(bpo)), "| 参数:", list(parse_params(bp).keys()))
    sp, spo, sb = split_module(soc)
    print("soc 端口数:", len(parse_ports(spo)), "| 参数:", list(parse_params(sp).keys()))
    inst = find_instance(bb, "soc")
    if inst:
        conns = parse_conns(inst['conn_text'])
        print("biriscv 里 soc 实例名:", inst['inst'], "| 连接口数:", len(conns),
              "| 参数覆盖:", parse_param_over(inst['param_text']))
        # 抽查:soc 端口是否都能在连接表里找到
        soc_ports = set(p[0] for p in parse_ports(spo))
        missing = [p for p in soc_ports if p not in conns]
        print("soc 端口未在实例连接表出现的:", missing[:10], "(共", len(missing), ")")
    else:
        print("✗ 没找到 soc 实例")
    inst2 = find_instance(sb, "aivado_acc_flat")
    print("soc 里 aivado_acc_flat 实例:", inst2['inst'] if inst2 else "✗ 没找到")
