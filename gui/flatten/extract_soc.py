#!/usr/bin/env python3
"""模块抽取器(内联器的反操作):从扁平 biriscv_soc 里,把指定一组实例 + 它们的胶合逻辑
抽成一个子模块(RiscvSoc),自动算端口边界(组内网=内部线;跨组网=子模块端口)。
配合 inline_soc.py 用:先 inline 成扁平,再 extract 出 RiscvSoc 块 → GUI↔RTL 绝对一致粒度。

只针对本仓库结构化 body(instance/assign/always/generate/wire-reg 声明),不是通用前端。
"""
import re, sys, os, glob

_WS = ' \t\n\r'

def _bal(s, i):
    """s[i]=='(' → 配对 ')' 之后下标。"""
    d = 1; i += 1
    while i < len(s) and d:
        if s[i] == '(': d += 1
        elif s[i] == ')': d -= 1
        i += 1
    return i

def _consume_stmt(s, i):
    """从 i 消费【一条】过程语句(begin-end / if-else / case / 单句;),返回其后下标。"""
    n = len(s)
    while i < n and s[i] in _WS: i += 1
    if i >= n: return i
    m = re.match(r'[A-Za-z_]\w*', s[i:])
    w = m.group(0) if m else ''
    if w in ('begin', 'case', 'casex', 'casez', 'fork'):
        opens = {'begin', 'case', 'casex', 'casez', 'fork'}
        closes = {'end', 'endcase', 'join'}
        bd = 1; i += len(w)
        while i < n and bd:
            if s[i] == '(': i = _bal(s, i); continue
            mm = re.match(r'[A-Za-z_]\w*', s[i:])
            if mm:
                ww = mm.group(0); i += len(ww)
                if ww in opens: bd += 1
                elif ww in closes: bd -= 1
                continue
            i += 1
        return i
    if w == 'if':
        i += len(w)
        while i < n and s[i] in _WS: i += 1
        if i < n and s[i] == '(': i = _bal(s, i)     # 条件
        i = _consume_stmt(s, i)                       # then 支
        j = i
        while j < n and s[j] in _WS: j += 1
        if s[j:j+4] == 'else' and (j+4 >= n or not (s[j+4].isalnum() or s[j+4] == '_')):
            i = _consume_stmt(s, j+4)                 # else 支(递归吃 else if)
        return i
    # 单句:到平衡的 ';'
    while i < n and s[i] != ';':
        if s[i] == '(': i = _bal(s, i); continue
        i += 1
    return i + 1 if i < n else i

def split_items(body):
    """把 module body 拆成顶层 item(instance/assign/always/generate/decl 各一条完整文本)。"""
    items = []; i = 0; n = len(body)
    while i < n:
        while i < n and body[i] in _WS: i += 1
        if i >= n: break
        start = i
        # 前置属性 (* ... *)
        while body[i:i+2] == '(*':
            e = body.find('*)', i); i = (e + 2) if e >= 0 else i + 2
            while i < n and body[i] in _WS: i += 1
        m = re.match(r'[A-Za-z_]\w*', body[i:])
        w = m.group(0) if m else ''
        if w in ('always', 'initial'):
            i += len(w)
            while i < n and body[i] in _WS: i += 1
            if i < n and body[i] == '@':
                i += 1
                while i < n and body[i] in _WS: i += 1
                if i < n and body[i] == '(': i = _bal(s=body, i=i)
            i = _consume_stmt(body, i)
        elif w == 'generate':                     # 平衡 generate/endgenerate(防嵌套)
            depth = 1; i += len('generate')
            while i < n and depth:
                if body[i] == '(': i = _bal(body, i); continue
                mm = re.match(r'[A-Za-z_]\w*', body[i:])
                if mm:
                    ww = mm.group(0); i += len(ww)
                    if ww == 'generate': depth += 1
                    elif ww == 'endgenerate': depth -= 1
                    continue
                i += 1
        elif w in ('function', 'task'):
            end = 'end' + w
            e = body.find(end, i); i = (e + len(end)) if e >= 0 else n
        else:
            # instance / assign / decl / localparam:到平衡 ';'
            while i < n and body[i] != ';':
                if body[i] == '(': i = _bal(body, i); continue
                i += 1
            i = i + 1 if i < n else i
        items.append(body[start:i].strip())
    return items

def item_kind(it):
    s = it.lstrip()
    s = re.sub(r'^\(\*.*?\*\)\s*', '', s, flags=re.S)     # 去前置属性
    if re.match(r'(wire|reg|logic|localparam|genvar|integer|parameter)\b', s): return 'decl'
    if re.match(r'assign\b', s): return 'assign'
    if re.match(r'(always|initial)\b', s): return 'always'
    if re.match(r'generate\b', s): return 'generate'
    if re.match(r'[A-Za-z_]\w*\s*(#\s*\(|[A-Za-z_])', s): return 'inst'   # Module (#(...))? inst (
    return 'other'

def inst_name(it):
    """从一个 instance item 抽出 (module, inst)。平衡括号,不怕嵌套参数。"""
    s = re.sub(r'^\(\*.*?\*\)\s*', '', it.lstrip(), flags=re.S)
    m = re.match(r'([A-Za-z_]\w*)', s)
    if not m: return None, None
    mod = m.group(1); i = m.end(); n = len(s)
    while i < n and s[i] in _WS: i += 1
    if i < n and s[i] == '#':                     # 可选参数覆盖
        i += 1
        while i < n and s[i] in _WS: i += 1
        if i < n and s[i] == '(': i = _bal(s, i)
        while i < n and s[i] in _WS: i += 1
    mn = re.match(r'([A-Za-z_]\w*)', s[i:])
    if not mn: return None, None
    return mod, mn.group(1)

def idents(text):
    """一段文本里的所有标识符(去关键字/数字后缀留给调用者过滤)。"""
    # 去掉转义标识符里的内容单独处理:\name. → 当整体
    return set(re.findall(r'[A-Za-z_]\w*', text))


ACC_PFX = "u_soc__u_operator__"        # 加速器内部信号前缀(内联 aivado 时加的)

def _module_dirs_index(src_root):
    """扫 src,建 module 名 → {port: 'input'/'output'/'inout'} 索引(解析各叶子模块端口方向)。"""
    import os, glob
    sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
    import inline_soc as I
    idx = {}
    for f in glob.glob(os.path.join(src_root, "**", "*.v"), recursive=True):
        if os.sep + "tb" in f or "_tb.v" in f or "flash_model" in f: continue
        try: txt = I.strip_comments(open(f, encoding="utf-8", errors="ignore").read())
        except Exception: continue
        for mm in re.finditer(r'\bmodule\s+([A-Za-z_]\w*)', txt):
            name = mm.group(1)
            if name in idx: continue
            #   把已经 finditer 出来的模块起点传下去,省掉重复的全文件扫描
            #     (配合 get_module 去掉非贪婪回溯,本函数从 8.7s 降到毫秒级)。
            blk = I.get_module(txt, name, mm.start())
            if not blk: continue
            try:
                _, pt, _ = I.split_module(blk)
                idx[name] = {p: d for p, d, w in I.parse_ports(pt)}
            except Exception: pass
    return idx

def lhs_nets(item):
    """一个 assign/always item 里被【驱动】的网(assign LHS / <= 或 = 左侧,连续赋值)。"""
    out = set()
    for m in re.finditer(r'(?:assign\s+)?([A-Za-z_]\w*)\s*(?:\[[^\]]*\])?\s*(?:<=|=)(?!=)', item):
        out.add(m.group(1))
    return out

def conn_nets_by_dir(item, dirs):
    """一个 instance item:返回 (driven_nets, read_nets) —— 按被连模块的端口方向分。"""
    mod, nm = inst_name(item)
    pmap = dirs.get(mod, {})
    driven, read = set(), set()
    # 连接表
    ci = item.find('(', item.find(nm) if nm else 0)
    conn = item[ci:_bal(item, ci)] if ci >= 0 else ""
    for m in re.finditer(r'\.\s*(\w+)\s*\(\s*((?:[^()]|\([^()]*\))*?)\s*\)', conn):
        port, expr = m.group(1), m.group(2)
        nets = set(re.findall(r'[A-Za-z_]\w*', expr))
        d = pmap.get(port, '')
        if d == 'output': driven |= nets
        else: read |= nets            # input/inout/未知 都当读(保守)
    return driven, read


_KW_ALL = set(("wire reg logic input output inout parameter localparam assign always begin end module "
    "endmodule generate endgenerate genvar integer if else for while posedge negedge or and not xor "
    "case casex casez endcase default signed unsigned function endfunction task endtask initial fork join "
    "repeat forever return real time").split())

def _net_widths(decls, top_ports_decl):
    """从 decl 列表 + 顶层端口声明,建 net→width 串(如 '[31:0]' 或 '')。"""
    w = {}
    for it in decls:
        m = re.match(r'(?:wire|reg|logic)\s*(?:signed\s*)?(\[[^\]]*\])?\s*(.+);', it, re.S)
        if not m: continue
        width = (m.group(1) or '').strip()
        for nm in re.split(r'\s*,\s*', m.group(2)):
            nm = nm.strip()
            mm = re.match(r'([A-Za-z_]\w*)', nm)
            if mm: w[mm.group(1)] = width
    for p, d, wd in top_ports_decl:
        w.setdefault(p, wd)
    return w

def extract(flat_text, group_insts, new_mod="RiscvSoc", src_root="."):
    """从扁平 biriscv_soc 抽出 RiscvSoc 子模块。返回 (top_text, submod_text, stats)。"""
    import inline_soc as I
    param_t, ports_t, body = I.split_module(flat_text)
    hm = re.search(r'(module\s+\w+.*?\);)', flat_text, re.S)   # 完整 module 头(含 #(参数) 和端口)
    mod_header = hm.group(1)
    preamble = flat_text[:flat_text.find('module')]            # `include/`define 前导
    body = I.strip_comments(body)
    items = split_items(body)
    dirs = _module_dirs_index(src_root)
    GROUP = set(group_insts)
    top_ports_decl = I.parse_ports(ports_t)
    top_ports = {p for p, d, w in top_ports_decl}

    g_items, t_items, decls, lparams = [], [], [], []
    for it in items:
        if re.match(r'\s*(?:localparam|parameter)\b', it):   # 模块级常量→两个模块都要一份
            lparams.append(it); continue
        k = item_kind(it)
        if k == 'decl':
            # 带初始化的声明 wire X = expr; 是【连续赋值】(既声明又驱动)→ 当 glue 归属;纯声明才进 decls
            if re.search(r'(?<![<>=!])=(?![=])', it):
                (t_items if ACC_PFX in it else g_items).append((it, 'wassign'))
            else:
                decls.append(it)
        elif k == 'inst':
            _, nm = inst_name(it); (g_items if nm in GROUP else t_items).append((it, k))
        elif k == 'generate': t_items.append((it, k))
        elif k in ('assign', 'always'):
            (t_items if ACC_PFX in it else g_items).append((it, k))
        else: g_items.append((it, k))

    def item_ids(it): return {n for n in re.findall(r'[A-Za-z_]\w*', it) if n not in _KW_ALL}
    g_nets = set().union(*[item_ids(it) for it, k in g_items]) if g_items else set()
    t_nets = set().union(*[item_ids(it) for it, k in t_items]) if t_items else set()

    g_driven = set()
    for it, k in g_items:
        if k == 'inst': g_driven |= conn_nets_by_dir(it, dirs)[0]
        else: g_driven |= lhs_nets(it)

    widths = _net_widths(decls, top_ports_decl)
    # 边界网 = 组内也被组外(顶层实例/generate/acc-glue)引用,或 = 顶层端口
    boundary = ((g_nets & t_nets) | (g_nets & top_ports))
    boundary = {n for n in boundary if n in widths or n in top_ports}
    # RiscvSoc 端口方向:组驱动=output,否则 input
    riscv_ports = []
    for n in sorted(boundary):
        d = "output" if n in g_driven else "input"
        riscv_ports.append((n, d, widths.get(n, '')))

    group_only = (g_nets - boundary) - top_ports          # RiscvSoc 内部线
    def _declname(it):
        m = re.match(r'(?:wire|reg|logic)\s*(?:signed\s*)?(?:\[[^\]]*\]\s*)?([A-Za-z_]\w*)', it)
        return m.group(1) if m else None
    # ---- 组装子模块 RiscvSoc(带 DRAM_DW 参数,因某些端口宽用 DRAM_DW 表达式)----
    pl = ",\n     ".join(f"{d} {w+' ' if w else ''}{n}".strip() for n, d, w in riscv_ports)
    lp = "\n".join(lparams)
    # 顶层的全部参数都给 RiscvSoc 一份(boot 的 QSPI_BOOT_DST/LEN 等在组内用),实例按名透传
    pnames = re.findall(r'parameter\s*(?:\[[^\]]*\]\s*)?(?:integer\s+|signed\s+)?([A-Za-z_]\w*)\s*=', param_t)
    pconn = ", ".join(f".{p}({p})" for p in pnames)
    sub_body = [it for it in decls if _declname(it) in group_only] + [it for it, k in g_items]
    submod = (f"module {new_mod}\n#(\n     {param_t.strip()}\n)\n(\n     {pl}\n);\n"
              + lp + "\n" + I.hoist_decls("\n".join(sub_body)) + "\nendmodule\n")

    # ---- 组装新顶层 ----
    conns = ",\n    ".join(f".{n}({n})" for n, d, w in riscv_ports)
    top_body = ([it for it in decls if _declname(it) not in group_only]
                + [f"{new_mod} #({pconn}) u_riscvsoc\n(\n    {conns}\n);"]
                + [it for it, k in t_items])
    topmod = preamble + mod_header + "\n" + lp + "\n" + I.hoist_decls("\n".join(top_body)) + "\nendmodule\n"

    stats = dict(group_items=len(g_items), top_items=len(t_items),
                 riscv_ports=len(riscv_ports), group_only_nets=len(group_only),
                 out_ports=sum(1 for _, d, _ in riscv_ports if d == 'output'),
                 in_ports=sum(1 for _, d, _ in riscv_ports if d == 'input'))
    return topmod, submod, stats


if __name__ == "__main__":
    import sys, os
    sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
    import inline_soc as I
    flat = open(os.path.join(os.path.dirname(__file__), "biriscv_soc_flat.v"), encoding="utf-8").read()
    _, _, body = I.split_module(flat)
    items = split_items(body)
    from collections import Counter
    kinds = Counter(item_kind(it) for it in items)
    print("body item 总数:", len(items), "| 分类:", dict(kinds))
    print("=== 实例 item(模块 实例名)===")
    insts = [inst_name(it) for it in items if item_kind(it) == 'inst']
    for mod, nm in insts:
        print(f"   {mod:22s} {nm}")
    print("实例总数:", len([x for x in insts if x[0]]))
