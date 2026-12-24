# -*- coding: utf-8 -*-
"""i18n 拦截层:monkeypatch NodeGraphQt 的文字方法,让节点名/端口名/属性 label/属性值
自动过 T() 翻译。零侵入——不用逐处包 T(),import 本模块并调 install() 即可。

翻译时机:大多在方法调用当场(add_text_input 等);端口显示名靠 translate_node() 事后刷
(端口 name 是连线键,不能动;只改画布 text item)。切语言重建窗口 → 全部重新过 T()。
"""
import re

from i18n import T

_installed = False
_rev_cache = {}


def _EN():
    import i18n
    return i18n._EN


def _REV():
    """英文 → 中文原文(只取一一对应的;同一句英文对应多条中文的不收,免得反查错)。"""
    en = _EN()
    if _rev_cache.get("n") != len(en):
        import i18n
        rev, dup = {}, set()
        for k, v in en.items():
            #   T() 会去掉 emoji / 之类的符号:画布上存下来的是去过符号的那一版,两种都要认得
            for form in {v, i18n._strip_emoji(v), i18n._strip_emoji(k)}:
                if form == k:
                    continue
                if form in rev and rev[form] != k:
                    dup.add(form)
                rev[form] = k
        for v in dup:
            rev.pop(v, None)
        _rev_cache.clear()
        _rev_cache.update(n=len(en), rev=rev)
    return _rev_cache["rev"]

#   NodeGraphQt 给同名节点自动补的序号:"<节点名> 1"、"<节点名> 2" …
_NUM_SUFFIX = re.compile(r"^(.*\S) (\d+)$")


def T_name(name):
    """翻译节点显示名,认得 NodeGraphQt 自动补的序号后缀。

    同一种节点放第二个时,库会把名字改成 "<名字> 1"。直接拿它去查表查不到(表里只有不带序号的),
    于是 `T()` 回落原文 —— 画布上第一个 per-op resizer 是英文,第二个起全是中文。
    这里先整串查,查不到再拆掉序号查一次、把序号补回去。
    """
    if not isinstance(name, str):
        return name
    t = T(name)
    if t != name:
        return t
    m = _NUM_SUFFIX.match(name)
    if m:
        base = T(m.group(1))
        if base != m.group(1):
            return "%s %s" % (base, m.group(2))
    return t

_fmt_cache = {}
_IO_SUMMARY = re.compile(r"^(\d+) in · (\d+) out · (?:数据|data) (\S+)$")


def _fmt_regex(fmt):
    """'1 in · %d out · 控制 32b (1→%d)' → 整串匹配的正则;%d → 一串数字,%s / %.Nf → 任意文字。没有占位符返回 None。"""
    parts = re.split(r"(%%|%[-+ #0]*\d*(?:\.\d+)?[dsf])", fmt)
    if len(parts) == 1:
        return None
    out = []
    for p in parts:
        if p == "%%":
            out.append("%")
        elif p.startswith("%") and p[-1:] in "dsf" and len(p) > 1:
            out.append(r"(\d+)" if p.endswith("d") else r"(.+?)")
        else:
            out.append(re.escape(p))
    return re.compile("^" + "".join(out) + "$")


def _retranslate_formatted(val):
    """按词典里带占位符的条目反查一个**已经填好数**的串,换成当前语言;认不出返回 None。"""
    import i18n
    m = _IO_SUMMARY.match(val)          # refresh_io_summary 拼出来的:「N in · M out · 数据 X」
    if m:
        return "%s in · %s out · " % (m.group(1), m.group(2)) + T("数据 %s") % m.group(3)
    en = _EN()
    if _fmt_cache.get("n") != len(en):
        pats = []
        for k, v in en.items():
            if "%" not in k:
                continue
            for form in {k, v, i18n._strip_emoji(k), i18n._strip_emoji(v)}:
                rx = _fmt_regex(form)
                if rx is not None:
                    pats.append((rx, k))
        _fmt_cache.clear()
        _fmt_cache.update(n=len(en), pats=pats)
    for rx, k in _fmt_cache["pats"]:
        m = rx.match(val)
        if m:
            args = [int(g) if g.isdigit() else g for g in m.groups()]
            try:
                return T(k) % tuple(args)
            except (TypeError, ValueError):
                return None
    return None


def install():
    """打补丁。幂等,可多次调用。须在建 NodeGraph / 建节点之前调用最好(晚了也补 translate_node)。"""
    global _installed
    if _installed:
        return
    _installed = True
    try:
        from NodeGraphQt import BaseNode
    except Exception:
        return   # 没装 NodeGraphQt:不打补丁(界面随后会因为缺库起不来)

    # ---- 节点显示名:set_name 过 T() ----
    if hasattr(BaseNode, "set_name"):
        _orig_set_name = BaseNode.set_name
        def set_name(self, name=''):
            return _orig_set_name(self, T_name(name))
        BaseNode.set_name = set_name

    # ---- 属性面板 label / value:add_text_input 的 label(第2参) + text(第3参)过 T() ----
    if hasattr(BaseNode, "add_text_input"):
        _orig_ti = BaseNode.add_text_input
        def add_text_input(self, name, label='', text='', placeholder_text='', tooltip=None,
                           tab=None, **kw):
            return _orig_ti(self, name, T(label) if isinstance(label, str) else label,
                            T(text) if isinstance(text, str) else text,
                            placeholder_text, tooltip, tab, **kw)
        BaseNode.add_text_input = add_text_input

    # ---- 下拉 label + items 过 T() ----
    if hasattr(BaseNode, "add_combo_menu"):
        _orig_cm = BaseNode.add_combo_menu
        def add_combo_menu(self, name, label='', items=None, tooltip=None, tab=None, **kw):
            items2 = [T(i) if isinstance(i, str) else i for i in items] if items else items
            return _orig_cm(self, name, T(label) if isinstance(label, str) else label,
                            items2, tooltip, tab, **kw)
        BaseNode.add_combo_menu = add_combo_menu

    # ---- 复选框 label + text 过 T() ----
    if hasattr(BaseNode, "add_checkbox"):
        _orig_cb = BaseNode.add_checkbox
        def add_checkbox(self, name, label='', text='', state=False, tooltip=None, tab=None, **kw):
            return _orig_cb(self, name, T(label) if isinstance(label, str) else label,
                            T(text) if isinstance(text, str) else text, state, tooltip, tab, **kw)
        BaseNode.add_checkbox = add_checkbox


def translate_node(node):
    """事后刷一个节点的:显示名 + 端口显示名(text item,不动连线键)。
    用于 node_created / 加载后。端口 name 是连线键不能翻,只改画布 text item 显示。"""
    try:
        # 节点标题
        nm = node.name()
        tnm = T_name(nm)
        #   画布是按**当时的语言**存的(切语言时带过去的、存成 .quan 的),标题可能已经是英文。
        #     T() 只认中文原文 → 中文模式下英文标题原样留着。按节点类型的中文原名(NODE_NAME)认:
        #     标题是它的中文或英文(可带 NodeGraphQt 补的序号)→ 换成当前语言的那个。
        base = getattr(type(node), "NODE_NAME", None)
        if isinstance(base, str) and isinstance(nm, str):
            variants = {base, _EN().get(base, base)}
            core, suffix = nm, ""
            m = _NUM_SUFFIX.match(nm)
            if nm not in variants and m and m.group(1) in variants:
                core, suffix = m.group(1), " " + m.group(2)
            if core in variants:
                tnm = T(base) + suffix
        if tnm != node.view.name:
            node.view.name = tnm            # 直接设 view,不走 model(避免影响引用键)
    except Exception:
        pass   # 标题翻不了:保留原文
    # 下划线开头的只读说明文字(「AXI 位宽」「约束」…):同样可能是旧语言存下来的 → 反查原文再译
    try:
        for pname, wdg in getattr(node.view, "widgets", {}).items():
            if not pname.startswith("_"):
                continue
            val = wdg.get_value()
            if not isinstance(val, str) or not val:
                continue
            key = val if val in _EN() else _REV().get(val)
            if key is not None:
                new = T(key)
            else:
                new = _retranslate_formatted(val)      # 带数字的(「1 in · 4 out · 数据 128b」这类)
            if new is not None and new != val:
                node.set_property(pname, new, push_undo=False)
    except Exception:
        pass   # 说明文字翻不了:保留存下来的那种语言
    # 端口显示名:改 text item(get_input_text_item),不动 model.name
    try:
        nv = node.view
        for port in list(node.input_ports()) + list(node.output_ports()):
            try:
                getter = "get_input_text_item" if port.type_() == "in" else "get_output_text_item"
                ti = getattr(nv, getter)(port.view)
                if ti is None:
                    continue
                cur = ti.toPlainText()
                base = port.name()          # 连线键(纯名),不动
                # 端口标签可能已被 badge 改成 "名 [位宽]";只翻译名部分
                t_base = T(base)
                if cur == base and t_base != base:
                    ti.setPlainText(t_base)
                elif cur.startswith(base + " ") and t_base != base:
                    ti.setPlainText(t_base + cur[len(base):])
            except Exception:
                pass   # 这个端口没有文字图元
        for fn in ("align_ports", "draw_node", "update"):
            try: getattr(nv, fn)()
            except Exception: pass   # 重画失败:下一次重摆时会画
    except Exception:
        pass   # 端口名翻不了:保留原文
