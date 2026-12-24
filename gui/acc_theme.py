#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""节点编辑器的外观:配色、全局 QSS、NodeGraphQt 的卡片风节点、自绘标题栏。
"""
from __future__ import annotations

import os

from PySide6 import QtCore, QtGui, QtWidgets

from i18n import T


# =====================================================================
# Vivado IP Integrator(Block Design)风格主题:浅色。灰白画布 + 蓝色 IP 标题栏。
# 集中所有配色,改这一处即改全局。
# =====================================================================
class Theme:
    CANVAS   = "#f0f0f0"   # 画布底(Vivado 官方 240,240,240)
    GRID     = "#e0e0e0"   # 网格线(浅灰)
    PANEL    = "#ececec"   # 面板/下栏底(浅灰)
    PANEL2   = "#ffffff"   # 次级面板(输入框/列表 白底)
    BAR      = "#dfe1e5"   # 标题栏/工具栏底(浅灰蓝)
    BORDER   = "#b8bcc2"   # 分隔/边框
    LINE     = "#a8adb3"   # 控件描边
    TEXT     = "#202020"   # 主文字(深)
    TEXT_DIM = "#6a6f75"   # 次文字(中灰)
    ACCENT   = "#3b78c3"   # Vivado 蓝(选中/hover/焦点/连线)
    ACCENT_D = "#2c5f9e"   # 蓝按下
    NODE_HDR = "#5b9bd5"   # IP 块标题栏蓝(节点 header)
    OK       = "#2e8b57"   # 成功绿
    WARN     = "#c07a00"   # 警告黄
    ERR      = "#c0392b"   # 错误红

def _app_stylesheet():
    """全局 QSS:整个外壳统一到 Vivado IP Integrator 浅色(灰白面板 + Vivado 蓝强调)。"""
    T = Theme
    return f"""
    QWidget {{ background:{T.PANEL}; color:{T.TEXT}; font-size:12px; }}
    QLabel#aivNodeNote {{ background:transparent; border:none; color:rgba(15,15,15,175); }}
    QMainWindow, QSplitter {{ background:{T.BAR}; }}
    QGroupBox {{ background:{T.PANEL}; border:1px solid {T.BORDER}; border-radius:3px;
                 margin-top:8px; padding-top:6px; }}
    QGroupBox::title {{ subcontrol-origin:margin; left:8px; padding:0 4px;
                        color:{T.ACCENT_D}; font-weight:bold; }}
    QPlainTextEdit, QTextEdit, QListWidget, QTreeWidget, QLineEdit, QSpinBox, QComboBox {{
        background:{T.PANEL2}; color:{T.TEXT}; border:1px solid {T.LINE}; border-radius:2px;
        selection-background-color:{T.ACCENT}; selection-color:#ffffff; }}
    QComboBox:hover, QLineEdit:focus, QSpinBox:focus {{ border:1px solid {T.ACCENT}; }}
    QComboBox QAbstractItemView {{ background:{T.PANEL2}; color:{T.TEXT}; border:1px solid {T.LINE};
        selection-background-color:{T.ACCENT}; selection-color:#ffffff; }}
    QPushButton, QToolButton {{ background:qlineargradient(x1:0,y1:0,x2:0,y2:1,
        stop:0 #fbfbfb, stop:1 #e4e6e9); color:{T.TEXT};
        border:1px solid {T.LINE}; border-radius:3px; padding:4px 12px; }}
    QPushButton::menu-indicator, QToolButton::menu-indicator {{ image:none; width:0px; }}
    QPushButton:hover, QToolButton:hover {{ background:#dce8f6; border:1px solid {T.ACCENT}; }}
    QPushButton:pressed, QToolButton:pressed {{ background:{T.ACCENT}; color:#ffffff; }}
    QPushButton:disabled {{ color:{T.TEXT_DIM}; background:{T.PANEL}; border:1px solid {T.BORDER}; }}
    QTabBar::tab {{ background:{T.PANEL}; color:{T.TEXT_DIM}; padding:5px 12px;
        border:1px solid {T.BORDER}; border-bottom:none; }}
    QTabBar::tab:selected {{ background:{T.PANEL2}; color:{T.ACCENT_D};
        border-top:2px solid {T.ACCENT}; }}
    QMenu {{ background:{T.PANEL2}; color:{T.TEXT}; border:1px solid {T.LINE}; }}
    QMenu::item:selected {{ background:{T.ACCENT}; color:#ffffff; }}
    QScrollBar:vertical {{ background:{T.PANEL}; width:13px; margin:0; }}
    QScrollBar::handle:vertical {{ background:{T.LINE}; border-radius:5px; min-height:24px; }}
    QScrollBar::handle:vertical:hover {{ background:{T.ACCENT}; }}
    QScrollBar:horizontal {{ background:{T.PANEL}; height:13px; margin:0; }}
    QScrollBar::handle:horizontal {{ background:{T.LINE}; border-radius:5px; min-width:24px; }}
    QScrollBar::handle:horizontal:hover {{ background:{T.ACCENT}; }}
    QScrollBar::add-line, QScrollBar::sub-line {{ height:0; width:0; }}
    QSplitter::handle {{ background:{T.BORDER}; }}
    QSplitter::handle:hover {{ background:{T.ACCENT}; }}
    QStatusBar {{ background:{T.BAR}; color:{T.TEXT_DIM}; }}
    QScrollArea {{ border:none; }}
    QCheckBox::indicator:checked {{ background:{T.ACCENT}; border:1px solid {T.ACCENT_D}; }}
    QHeaderView::section {{ background:{T.PANEL}; color:{T.TEXT}; border:1px solid {T.BORDER};
        padding:3px; }}
    /* ★强调按钮(objectName="primary"):Vivado 蓝渐变,给主行动按钮用(如 DSE 的 Run) */
    QPushButton#primary, QToolButton#primary {{ background:qlineargradient(x1:0,y1:0,x2:0,y2:1,
        stop:0 #eaf2fb, stop:1 #d5e6f8); color:{T.ACCENT_D};
        border:1px solid {T.ACCENT}; border-radius:3px; padding:5px 14px; font-weight:bold; }}
    QPushButton#primary:hover {{ background:#cfe2f6; }}
    QPushButton#primary:pressed {{ background:{T.ACCENT}; color:#ffffff; }}
    QToolTip {{ background:{T.PANEL2}; color:{T.TEXT}; border:1px solid {T.ACCENT}; padding:3px 6px; }}
    QTableWidget {{ background:{T.PANEL2}; gridline-color:#e7ebef; }}
    QTableWidget::item:selected {{ background:{T.ACCENT}; color:#ffffff; }}
    """

def _theme_nodegraph_constants():
    """建 graph 之前把 NodeGraphQt 的连线/端口/网格默认色改成 Vivado 青蓝一套。
    枚举成员 value 不可赋值,但 object.__setattr__(member,'_value_',...) 可绕过(实测 0.6.44 有效);
    新建的 pipe/port 在 __init__ 读常量,故须早于建图设置。"""
    def _set(member, rgba):
        try:
            object.__setattr__(member, "_value_", rgba)
        except Exception:
            pass   # 这个常量设不了:保留库默认值
    try:
        from NodeGraphQt.constants import PipeEnum, PortEnum, ViewerEnum
        _c = lambda h: QtGui.QColor(h).getRgb()
        # 连线:Vivado Block Design 是深灰蓝细线;选中/hover 亮蓝
        _set(PipeEnum.COLOR,           _c("#5a6b82"))           # 静态连线 深灰蓝
        _set(PipeEnum.HIGHLIGHT_COLOR, _c(Theme.ACCENT))        # 选中/hover Vivado 蓝
        # 端口:卡片风 → 白底 + Vivado 蓝环(呼应 HTML mockup 的端口圆点)
        _set(PortEnum.COLOR,               _c("#ffffff"))       # 引脚填充 白
        _set(PortEnum.BORDER_COLOR,        _c(Theme.ACCENT))    # 引脚描边 Vivado 蓝
        _set(PortEnum.ACTIVE_BORDER_COLOR, _c(Theme.ACCENT))
        _set(PortEnum.HOVER_BORDER_COLOR,  _c(Theme.ACCENT))
        # 画布底 + 网格(浅色)
        _set(ViewerEnum.BACKGROUND_COLOR, QtGui.QColor(Theme.CANVAS).getRgb()[:3])
        _set(ViewerEnum.GRID_COLOR,       QtGui.QColor(Theme.GRID).getRgb()[:3])
    except Exception:
        pass   # 库版本的常量结构不同:保留库默认的配色


def _node_text_fit_on():
    """节点里文字框的放宽 / 折行开不开(环境变量 AIVADO_NODE_TEXT_FIT=0 关掉,回到库的 140 px 单行框)。"""
    return os.environ.get("AIVADO_NODE_TEXT_FIT", "1") != "0"


class _InfoPopup(QtWidgets.QLabel):
    """点一下被截断的说明,弹出来的全文(可以选中复制;点别处或按 Esc 关掉)。"""

    def __init__(self, text, parent=None):
        super().__init__(parent, QtCore.Qt.Popup)
        self.setWordWrap(True)
        self.setTextFormat(QtCore.Qt.PlainText)
        self.setTextInteractionFlags(QtCore.Qt.TextSelectableByMouse)
        self.setText(text)
        self.setMargin(8)
        self.setStyleSheet("QLabel{background:#ffffff;color:#202020;border:1px solid %s;}" % Theme.ACCENT)
        fm = self.fontMetrics()
        w = min(560, max(240, fm.horizontalAdvance(text) + 24))
        self.setFixedWidth(w)
        self.adjustSize()


class _InfoLineEdit(QtWidgets.QLineEdit):
    """节点上只读的说明文字(属性名以下划线开头的那些:「AXI 位宽」「约束」「说明」…)。

    库给的是单行输入框:文字比框长就只看得见开头,而且没有任何提示说后面还有。这里仍然是 QLineEdit
    (取值、存画布、别处按 QLineEdit 认它的代码都不用动),只换显示:
      · 按框的宽度折行,最多 AIV_MAX_LINES 行(框很窄时多给一行),框的高度跟着行数走;
      · 折完还放不下的,最后一行以「…」结尾;
      · 悬停提示是全文;点一下截断的框弹出全文(可选中复制)。
    只读:这些文字是程序写上去的说明,能点进去改的话,改了也不起任何作用。
    宽度由 CardNodeItem 在摆放控件时给(aiv_fit)。
    """
    AIV_MAX_LINES = 3
    AIV_NARROW = 170          # 框窄于这个宽度时多给一行
    _PAD_X = 6

    def __init__(self, *args):
        super().__init__(*args)
        self.setReadOnly(True)
        self.setFocusPolicy(QtCore.Qt.NoFocus)
        self.setCursor(QtCore.Qt.ArrowCursor)
        self._aiv_lines = None            # 折好的各行;None = 还没给过宽度,按单行画
        self._aiv_cut = False
        self._aiv_w = 0
        self._aiv_h1 = None               # 单行时的高度(= 库里单行框的高度)
        self._aiv_popup = None
        #   显示用的那层:输入框自己只画边框和底色(它的文字颜色在样式表里设成透明),折好的几行放在盖在上面的一个标签里。
        #   不重写 paintEvent:试过自己画,正常退出没事,但进程被硬杀(os._exit,测试脚本都这么收尾)时会在卸载阶段访问违例。
        self._aiv_label = QtWidgets.QLabel(self)
        self._aiv_label.setAttribute(QtCore.Qt.WA_TransparentForMouseEvents, True)
        self._aiv_label.setAlignment(QtCore.Qt.AlignCenter)
        self._aiv_label.setTextFormat(QtCore.Qt.PlainText)
        #   标签不单独设样式表(每个框多解析一份,铺一张画布要多花 0.1 秒):透明底和字色在全局样式表里按对象名给(_app_stylesheet)
        self._aiv_label.setObjectName("aivNodeNote")
        self._aiv_label.setSizePolicy(QtWidgets.QSizePolicy.Ignored, QtWidgets.QSizePolicy.Ignored)   # 标签不反过来撑大输入框
        lay = QtWidgets.QHBoxLayout(self)
        lay.setContentsMargins(self._PAD_X, 0, self._PAD_X, 0)
        lay.setSizeConstraint(QtWidgets.QLayout.SetNoConstraint)
        lay.addWidget(self._aiv_label)
        self.textChanged.connect(self._aiv_text_changed)

    # ---- 给测试和别处问的 ----
    def aiv_full_text(self):
        return self.text()

    def aiv_shows_all(self):
        """现在这个宽度下,全文是不是都画出来了。"""
        if self._aiv_lines is None:
            return self.fontMetrics().horizontalAdvance(self.text()) <= self.width() - 2 * self._PAD_X
        return not self._aiv_cut

    def aiv_has_marker(self):
        """截断时最后一行是不是以省略号结尾(= 用户看得出后面还有)。"""
        return bool(self._aiv_cut and self._aiv_lines and self._aiv_lines[-1].endswith("…"))

    def aiv_natural_width(self):
        """不折行、全文放得下所需的框宽。"""
        return self.fontMetrics().horizontalAdvance(self.text()) + 2 * self._PAD_X + 6

    # ---- 折行 ----
    def aiv_fit(self, width):
        """框宽定成 width:折行、定高。"""
        self._aiv_w = int(width)
        self._aiv_relayout()

    def _aiv_text_changed(self, _=None):
        self.setToolTip(self.text())
        if self._aiv_w:
            self._aiv_relayout()
        else:
            self._aiv_label.setText(self.text())       # 还没给过宽度:先单行放着

    def _aiv_relayout(self):
        fm = self.fontMetrics()
        if self._aiv_h1 is None:
            self._aiv_h1 = max(self.sizeHint().height(), fm.lineSpacing() + 6)
        avail = max(20, self._aiv_w - 2 * self._PAD_X)
        text = self.text()
        max_lines = self.AIV_MAX_LINES + (1 if self._aiv_w < self.AIV_NARROW else 0)
        lines, cut = [], False
        if fm.horizontalAdvance(text) <= avail:
            lines = [text]
        else:
            tl = QtGui.QTextLayout(text, self.font())
            opt = QtGui.QTextOption()
            opt.setWrapMode(QtGui.QTextOption.WrapAtWordBoundaryOrAnywhere)
            tl.setTextOption(opt)
            tl.beginLayout()
            spans = []
            while True:
                ln = tl.createLine()
                if not ln.isValid():
                    break
                ln.setLineWidth(avail)
                spans.append((ln.textStart(), ln.textLength()))
            tl.endLayout()
            if len(spans) <= max_lines:
                lines = [text[a:a + n].strip() for a, n in spans]
            else:
                lines = [text[a:a + n].strip() for a, n in spans[:max_lines - 1]]
                rest = text[spans[max_lines - 1][0]:].strip()
                last = fm.elidedText(rest, QtCore.Qt.ElideRight, avail)
                if not last.endswith("…"):
                    last = last.rstrip() + "…"
                lines.append(last)
                cut = True
        self._aiv_lines, self._aiv_cut = lines, cut
        self._aiv_label.setText("\n".join(lines))
        self.setProperty("aiv_more_marker", bool(cut))
        h = self._aiv_h1 + (len(lines) - 1) * fm.lineSpacing()
        if self.minimumHeight() != h or self.maximumHeight() != h:
            self.setFixedHeight(h)
        self.setCursor(QtCore.Qt.PointingHandCursor if cut else QtCore.Qt.ArrowCursor)
        self.update()

    # ---- 点一下看全文 ----
    def mousePressEvent(self, ev):
        if self._aiv_cut and ev.button() == QtCore.Qt.LeftButton:
            self.aiv_show_full()
            ev.accept()
            return
        ev.ignore()                        # 没截断:不抢这次点击,落到节点上(选中 / 拖动)

    def mouseDoubleClickEvent(self, ev):
        ev.ignore()                        # 双击照旧落到节点上(打开配置框)

    def aiv_show_full(self, pos=None):
        pop = _InfoPopup(self.text())
        pos = pos or QtGui.QCursor.pos()
        pop.move(pos + QtCore.QPoint(8, 12))
        pop.show()
        self._aiv_popup = pop              # 留一个引用,不然马上被回收
        return pop


class NodeTextFit(object):
    """节点图元的混入:把节点里的文字框 / 勾选框摆进节点里本来就空着的地方,说明文字折行。

    库把每个控件的组框钉在 140 px 宽,而节点的宽度是「两倍的最长端口名 + 140」,端口名只占最上面一两行,
    往下整行都是空的 —— 文字框却还是 140,稍长的说明只看得见头十几个字。这里:
      · 节点的**宽度**照库的规矩算(文字框按 140 计),不随文字变,所以列式布局的各列不动;
      · 摆放时把文字框放宽到「这一行左右两侧的端口名之间」,文字短的不放宽;
      · 放宽后还放不下的说明(_InfoLineEdit)折行,最多三行(框很窄时四行),再放不下的以「…」结尾、点一下弹全文;
      · 说明要折行、而它所在的行两侧有端口名时,整个挪到端口名下面去,用整行的宽度;
      · 所以节点的**高度**随说明的行数变。
    卡片节点(CardNodeItem)和边界端口(acc_nodes.PortNodeItem)都用它;放在 NodeItem 前面继承。
    环境变量 AIVADO_NODE_TEXT_FIT=0 关掉(回到库的 140 px 单行框)。"""
    _AIV_STOCK_W = 140
    _aiv_skip = 0.0                       # 这一次摆放里,为了躲开端口名而空出来的高度

    def _aiv_managed(self, w):
        """这个控件归不归这里管:单行文字框和勾选框(库给它们定的上限都是 140)。"""
        try:
            inner = w.get_custom_widget()
        except Exception:
            return None                   # 库的控件没有内嵌 QWidget(不是这里要管的那几种)
        return inner if isinstance(inner, (QtWidgets.QLineEdit, QtWidgets.QCheckBox)) else None

    def _aiv_set_width(self, w, px):
        """把一个控件的组框定成 px 宽;里面是说明文字(_InfoLineEdit)时按这个宽度折行,组框的高度跟着行数走。"""
        gb = w.widget()
        if gb is None:
            return
        inner = self._aiv_managed(w)
        info = isinstance(inner, _InfoLineEdit)
        if not info and abs(gb.width() - px) < 1:
            return
        #   一个节点建起来要重摆几十次(每加一个控件库就 draw_node 一次),而大多数控件这一次和上一次要的宽度、文字都一样:
        #   一样就什么都不做。不加这一条,铺默认示例从 0.8 秒变成 1.6 秒(g14_loadtime.py)。
        key = (px, inner.text() if info else None)
        if getattr(w, "_aiv_key", None) == key and abs(gb.width() - px) < 1:
            return
        gb.setMinimumWidth(0)
        gb.setMaximumWidth(max(px, self._AIV_STOCK_W))
        h = gb.height()
        if info:
            inner.aiv_fit(px - 4)                             # 组框左右各 1 px 内边距 + 1 px 余量
            lay = gb.layout()
            if lay is not None:
                lay.activate()
            h = max(gb.minimumSizeHint().height(), gb.sizeHint().height())
        if abs(gb.width() - px) >= 1 or abs(gb.height() - h) >= 1:
            gb.resize(px, h)
        if abs(w.size().width() - px) >= 1 or abs(w.size().height() - h) >= 1:
            w.resize(px, h)
        w._aiv_key = key

    def _aiv_rows(self, width, v_offset):
        """按节点宽 width 把每个文字框 / 勾选框的宽度定下来(说明文字顺带折行、定高),返回各控件的 (控件, 左界, 右界, y)。

        _calc_size_horizontal(算节点高度)和 _align_widgets_horizontal(摆放)都走这里,两边看到的是同一组尺寸。
        端口名占的行数按端口个数算,不读端口现在的位置:算节点大小时端口还没摆。"""
        ins = [p for p in self.inputs if p.isVisible()]
        outs = [p for p in self.outputs if p.isVisible()]

        def side(ports, items):
            """这一侧端口名占到哪一行为止、最宽的端口名多宽。"""
            if not ports:
                return 0.0, 0.0
            bottom = v_offset + len(ports) * (ports[0].boundingRect().height() + 1.0) - 1.0
            wide = max([t.boundingRect().width() for p, t in items.items() if p.isVisible() and t.isVisible()] or [0.0])
            return bottom, wide + ports[0].boundingRect().width() / 2.0

        in_bottom, in_w = side(ins, self._input_items)
        out_bottom, out_w = side(outs, self._output_items)
        pad = 10.0
        y = v_offset
        rows = []
        skip = 0.0
        for w in self._widgets.values():
            if not w.isVisible():
                continue
            inner = self._aiv_managed(w)
            left = pad + (in_w if y < in_bottom else 0.0)
            right = width - pad - (out_w if y < out_bottom else 0.0)
            if inner is not None:
                if isinstance(inner, _InfoLineEdit):
                    need = inner.aiv_natural_width() + 4
                    labels_bottom = max(in_bottom if in_w else 0.0, out_bottom if out_w else 0.0)
                    if need > right - left and y < labels_bottom:
                        #   这一行两侧有端口名,说明放不下要折行:挪到端口名下面,用整行的宽度
                        skip += labels_bottom + 2.0 - y
                        y = labels_bottom + 2.0
                        left, right = pad, width - pad
                elif isinstance(inner, QtWidgets.QLineEdit):
                    need = inner.fontMetrics().horizontalAdvance(inner.text()) + 18
                else:
                    need = inner.sizeHint().width() + 6
                want = max(float(self._AIV_STOCK_W), min(float(need), right - left))
                self._aiv_set_width(w, int(want))
            rows.append((w, left, right, y))
            y += w.boundingRect().height()
        self._aiv_skip = skip
        return rows

    def _calc_size_horizontal(self):
        width, height = super(NodeTextFit, self)._calc_size_horizontal()
        vis = [w for w in self._widgets.values() if w.isVisible()]
        if not vis:
            return width, height
        now = max(w.boundingRect().width() for w in vis)
        stock = max(min(w.boundingRect().width(), self._AIV_STOCK_W) if self._aiv_managed(w) is not None
                    else w.boundingRect().width() for w in vis)
        width -= max(0.0, now - stock)                         # 节点的宽度照库的规矩(文字框按 140 算),不随文字变
        if _node_text_fit_on():
            #   说明文字折成几行取决于框宽,框宽取决于节点宽 —— 所以先定宽、把各框折好,再重新量一遍高度。
            try:
                from NodeGraphQt.constants import NodeEnum
                min_w = NodeEnum.WIDTH.value
            except Exception:
                min_w = 160                                     # 取不到库的常数时用它的默认值
            self._aiv_rows(max(width, min_w), self._text_item.boundingRect().height() + 4.0)
            _w2, height = super(NodeTextFit, self)._calc_size_horizontal()
            height += self._aiv_skip * 1.05
        return width, height

    def _align_widgets_horizontal(self, v_offset):
        if not self._widgets or not _node_text_fit_on():
            return super(NodeTextFit, self)._align_widgets_horizontal(v_offset)
        rect = self.boundingRect()
        ins = [p for p in self.inputs if p.isVisible()]
        outs = [p for p in self.outputs if p.isVisible()]
        for w, left, right, y in self._aiv_rows(rect.width(), v_offset):
            left += rect.left()
            right += rect.left()
            ww = w.boundingRect().width()
            if not ins:
                x, align = rect.left() + 10.0, 'left'
            elif not outs:
                x, align = rect.right() - ww - 10.0, 'right'
            else:
                x = rect.center().x() - ww / 2.0             # 居中;放宽后要是压到某一侧的端口名,就挪进空着的那一段
                x = min(max(x, left), max(left, right - ww))
                align = 'center'
            #   setTitleAlign 每次都重设一遍组框的样式表(Qt 要重新解析),一个节点重摆几十次;标题的对齐方式和有没有标题没变就不重设
            akey = (align, bool(w.widget().title()))
            if getattr(w, "_aiv_align", None) != akey:
                w.widget().setTitleAlign(align)
                w._aiv_align = akey
            w.setPos(x, rect.y() + y)



def _install_card_nodes():
    """把 NodeGraphQt 默认节点外观换成"卡片"风(白身 + 蓝渐变标题栏 + 细边框),
    对齐我们的 HTML mockup。做法:monkeypatch base_node 模块里的默认 NodeItem 类
    → 所有 BaseNode 子类(本工程全部算子/基础设施节点)自动用它,零改每个节点类。
    ★须在建图/建节点【之前】调用。任何异常都吞掉 → 回落库默认外观(不致命)。
    实现照 NodeGraphQt 0.6.44 的 NodeItem._paint_horizontal 原逻辑,只换配色:
      原:body=self.color 圆角 + 顶部半透明黑条(标题栏)+ 边框;
      新:body=白(极淡竖向渐变)+ 顶部蓝渐变标题栏(Theme.NODE_HDR)+ 细蓝灰边框。"""
    try:
        from NodeGraphQt.qgraphics.node_base import NodeItem
        from NodeGraphQt.constants import NodeEnum
        from NodeGraphQt.nodes import base_node as _bn

        class CardNodeItem(NodeTextFit, NodeItem):
            def auto_switch_mode(self):
                """关掉 NodeGraphQt 的「缩得太小就切简化显示」(proxy mode)。

                库的做法是在 **paint() 里面** 量节点在屏幕上的宽度,小于 70 px 就把节点的
                控件/文字/端口标签逐个 setVisible(False) —— 也就是在绘制过程中改场景。
                铺完画布自动「适配全图」后,7 个算子的画布正好把节点缩到这个阈值以下,
                随后清画布(进子图 / 换示例)时进程直接 access violation 退出,没有 Python 异常可抓。
                我们的画布最多二十几个节点,不需要这个性能优化,所以整个不要。
                ⚠ 这个崩溃【只在真显示平台上】复现(Windows 原生平台实测必现:铺全算子画布 →
                  适配全图 → 进子图);`QT_QPA_PLATFORM=offscreen` 下不真正绘制,复现不出来 ——
                  所以 scripts/check_gui_smoke.py 守不住它,改这里要在真窗口上手验。
                """
                return

            def _paint_horizontal(self, painter, option, widget):
                painter.save()
                painter.setRenderHint(QtGui.QPainter.Antialiasing, True)
                painter.setPen(QtCore.Qt.NoPen)
                painter.setBrush(QtCore.Qt.NoBrush)
                margin = 1.0
                br = self.boundingRect()
                rect = QtCore.QRectF(br.left() + margin, br.top() + margin,
                                     br.width() - margin * 2, br.height() - margin * 2)
                radius = 6.0
                # body:白卡片(竖向淡渐变)
                body = QtGui.QLinearGradient(rect.topLeft(), rect.bottomLeft())
                body.setColorAt(0.0, QtGui.QColor("#ffffff"))
                body.setColorAt(1.0, QtGui.QColor("#eef2f8"))
                painter.setBrush(QtGui.QBrush(body))
                painter.drawRoundedRect(rect, radius, radius)
                # 选中:整卡浅蓝叠加(body 侧,标题栏之前画,保持标题栏干净)
                if self.selected:
                    painter.setBrush(QtGui.QColor(59, 120, 195, 30))
                    painter.drawRoundedRect(rect, radius, radius)
                # 标题栏:蓝渐变,只圆【上面两个角】、下缘平 —— 更像 Vivado IP 块标题栏
                th = self._text_item.boundingRect().height() + 6.0
                hx, hy, hw, r = rect.x(), rect.y(), rect.width(), radius
                hp = QtGui.QPainterPath()
                hp.moveTo(hx, hy + th)
                hp.lineTo(hx, hy + r)
                hp.quadTo(hx, hy, hx + r, hy)
                hp.lineTo(hx + hw - r, hy)
                hp.quadTo(hx + hw, hy, hx + hw, hy + r)
                hp.lineTo(hx + hw, hy + th)
                hp.closeSubpath()
                grad = QtGui.QLinearGradient(QtCore.QPointF(hx, hy), QtCore.QPointF(hx, hy + th))
                grad.setColorAt(0.0, QtGui.QColor("#79aede"))
                grad.setColorAt(1.0, QtGui.QColor(Theme.NODE_HDR))
                painter.fillPath(hp, QtGui.QBrush(grad))
                # 标题栏下缘细分隔线(比标题深一档的蓝)
                painter.setPen(QtGui.QPen(QtGui.QColor("#4a86c4"), 1.0))
                painter.drawLine(QtCore.QPointF(hx, hy + th), QtCore.QPointF(hx + hw, hy + th))
                painter.setPen(QtCore.Qt.NoPen)
                # 边框:细蓝灰;选中 → Vivado 蓝加粗
                if self.selected:
                    bw, bc = 1.8, QtGui.QColor(Theme.ACCENT)
                else:
                    bw, bc = 1.0, QtGui.QColor("#9fb4cc")
                pen = QtGui.QPen(bc, bw)
                try:
                    pen.setCosmetic(self.viewer().get_zoom() < 0.0)
                except Exception:
                    pass   # 取不到缩放比例:边框按默认线宽画
                path = QtGui.QPainterPath()
                path.addRoundedRect(rect, radius, radius)
                painter.setBrush(QtCore.Qt.NoBrush)
                painter.setPen(pen)
                painter.drawPath(path)
                painter.restore()

        _bn.NodeItem = CardNodeItem

        # ---- 说明文字用能折行的框(属性名以下划线开头的 add_text_input)----
        from NodeGraphQt.widgets import node_widgets as _nw

        class AivNodeLineEdit(_nw.NodeLineEdit):
            """add_text_input 建的控件。名字以下划线开头的是程序写上去的只读说明 → 里面放 _InfoLineEdit(折行、省略号、点开看全文);
            其余(用户能填的位宽之类)原样用库的单行框。类型名、取值 / 赋值都和库的 NodeLineEdit 相同。"""

            def __init__(self, parent=None, name='', label='', text='', placeholder_text=''):
                if not (_node_text_fit_on() and isinstance(name, str) and name.startswith("_")):
                    super(AivNodeLineEdit, self).__init__(parent, name, label, text, placeholder_text)
                    return
                _nw.NodeBaseWidget.__init__(self, parent, name, label)
                bg = _nw.ViewerEnum.BACKGROUND_COLOR.value
                grid = _nw.ViewerEnum.GRID_COLOR.value
                ledit = _InfoLineEdit()
                ledit.setText(text)
                ledit.setToolTip(text)
                #   color 透明:文字由 _InfoLineEdit 里盖在上面的标签显示(折行后的),输入框自己那一行不画
                ledit.setStyleSheet("QLineEdit {\n  background:rgba(%d,%d,%d,20);\n  border:1px solid rgb(%d,%d,%d);\n  border-radius:3px;\n"
                                    "  color:rgba(0,0,0,0);\n  selection-color:rgba(0,0,0,0);\n  selection-background-color:rgba(0,0,0,0);\n}\n"
                                    % (bg[0], bg[1], bg[2], grid[0], grid[1], grid[2]))
                ledit.setAlignment(QtCore.Qt.AlignCenter)
                ledit.editingFinished.connect(self.on_value_changed)
                self.set_custom_widget(ledit)
                self.widget().setMaximumWidth(140)

        _bn.NodeLineEdit = AivNodeLineEdit
    except Exception:
        pass   # 换不了卡片外观(库版本不同):用库默认的节点外观,功能不受影响

def _blacken_node(n):
    """把一个节点的名字 + 端口标签文字全设纯黑(Vivado IP 块黑字)。须在节点建好后调。
    库默认 text_color=(255,255,255,180) 白字,在淡蓝底上看不清;这里覆盖成黑。"""
    try:
        v = n.view
        v.text_color = (0, 0, 0, 255)     # setter 会刷节点名 + 已建端口文字
        for grp in (getattr(v, "inputs", []), getattr(v, "outputs", [])):
            for p in grp:
                t = getattr(p, "text", None)
                if t is not None:
                    t.setDefaultTextColor(QtGui.QColor(0, 0, 0))
    except Exception:
        pass   # 字色没改成:节点文字是库默认的浅色,只影响观感
    _show_text_heads(n)


def _refit_text_widths(n):
    """节点里某个文字框的文字变了(切语言、改 Tout 刷新摘要):空闲时把这个节点重摆一遍,让文字框的宽度跟上。
    一个节点一次只排一个(一串 setText 只重摆一回);放到空闲再做 —— 不在绘制过程里动场景。节点的大小不会变。"""
    try:
        v = n.view
    except Exception:
        return                                         # 节点已经从画布上删掉
    if getattr(v, "_aiv_refit_pending", False):
        return
    v._aiv_refit_pending = True

    def _do():
        v._aiv_refit_pending = False
        try:
            if v.scene() is not None:                  # 排队期间节点被删(清画布、换示例)就不做
                v.draw_node()
        except RuntimeError:
            pass                                       # 底层的 Qt 对象已经销毁
    QtCore.QTimer.singleShot(0, _do)


def _show_text_heads(n):
    """节点上的只读文字框(「M_AXI 位宽」「当前配置」…)显示**开头**,全文放进悬停提示。
    QLineEdit.setText 之后光标停在末尾 → 框窄时只看得见结尾,
      于是 100% 缩放下节点上是「…2b / data = 8×Tout = 64b」「ICIF_conv…」这种半截字。
      文字每次被改(切语言、改 Tout 刷新摘要)都要重来一遍,所以挂在 textChanged 上。"""
    #   节点标题不让就地改名:库的默认行为是「双击标题文字 = 进入改名」,于是双击节点最显眼的地方(标题)打不开配置框,
    #   而在标题以外的地方双击才是配置。这里的节点名是类型名(导出按类型,不按名字),改名没有意义;
    #   锁上之后标题上的双击落到节点上,和别处一样打开配置框。
    try:
        n.view._text_item.set_locked(True)
    except Exception:
        pass   # 库版本的标题图元没有这个开关:保持库的默认行为(双击标题是改名)
    try:
        widgets = list(getattr(n.view, "widgets", {}).values())
    except Exception:
        return   # 节点没有内嵌控件
    for wdg in widgets:
        try:
            le = wdg.get_custom_widget()
        except Exception:
            continue   # 不是带内嵌 QWidget 的控件
        if not isinstance(le, QtWidgets.QLineEdit):
            continue

        def _head(_=None, le=le, n=n):
            le.setCursorPosition(0)
            le.setToolTip(le.text())
            _refit_text_widths(n)
        _head()
        if not getattr(le, "_aiv_head_hooked", False):
            le.textChanged.connect(_head)
            le._aiv_head_hooked = True


def _apply_canvas_theme(graph):
    """把 NodeGraphQt 画布调成 Vivado 深灰 + 细网格线 + 青蓝连线。"""
    try:
        v = graph.viewer()
        v.setBackgroundBrush(QtGui.QBrush(QtGui.QColor(Theme.CANVAS)))
        # 网格改线状(Vivado 是细线网格,不是点)
        try:
            from NodeGraphQt.constants import ViewerEnum
            v._grid_mode = ViewerEnum.GRID_DISPLAY_LINES.value
        except Exception:
            pass   # 库版本没有线状网格:保持点状
        v.scene().setBackgroundBrush(QtGui.QBrush(QtGui.QColor(Theme.CANVAS)))
        v.update()
    except Exception:
        pass   # 画布底色 / 网格没设上:用库默认的


class _TitleBar(QtWidgets.QWidget):
    """★自绘标题栏(无边框窗口用):WSLg 不把系统标题栏双击转发给程序,
    只能把标题栏做成客户区——双击最大化/还原、按住拖动、右侧最小化/最大化/关闭。
    注意事件处理必须子类方法定义(PySide6 下实例属性猴子补丁不进虚函数分发)。"""

    def __init__(self, win):
        super().__init__(win)
        self._win = win
        self._drag = None
        self.setFixedHeight(34)
        self.setObjectName("appTitleBar")
        self.setStyleSheet(
            "#appTitleBar{background:#d0d7e0;}"                              # 浅灰蓝标题栏
            "QLabel{color:#1a2a3a;font-weight:bold;}"                       # 深字
            "QToolButton{color:#1a2a3a;border:none;padding:4px 14px;font-size:13px;background:transparent;}"
            "QToolButton:hover{background:#b8c4d4;}"
            "QToolButton#btnClose:hover{background:#c0392b;color:#ffffff;}")
        lay = QtWidgets.QHBoxLayout(self)
        lay.setContentsMargins(12, 0, 0, 0); lay.setSpacing(0)
        self._title = QtWidgets.QLabel(win.windowTitle())
        lay.addWidget(self._title)
        lay.addStretch(1)
        for name, txt, cb in (("btnMin", "–", win.showMinimized),
                              ("btnMax", "▢", win._toggle_max_restore),
                              ("btnClose", "✕", win.close)):
            b = QtWidgets.QToolButton(self); b.setObjectName(name); b.setText(txt)
            b.clicked.connect(cb); lay.addWidget(b)

    def set_title(self, text):
        self._title.setText(text)

    def add_right_widget(self, w):
        """在最小化按钮左边放一个小控件(语言切换)。"""
        lay = self.layout()
        w.setParent(self)
        w.setStyleSheet("QComboBox{background:#ffffff;border:1px solid #9aa7b6;border-radius:2px;padding:1px 6px;min-width:44px;}")
        lay.insertWidget(lay.count() - 3, w)          # 后三个是最小化 / 最大化 / 关闭
        lay.insertSpacing(lay.count() - 3, 10)

    def mouseDoubleClickEvent(self, ev):
        if ev.button() == QtCore.Qt.LeftButton:
            self._win._toggle_max_restore()

    def mousePressEvent(self, ev):
        if ev.button() != QtCore.Qt.LeftButton:
            return
        self._drag = None
        moved = False
        wh = self._win.windowHandle()
        if wh is not None and hasattr(wh, "startSystemMove"):
            try:
                moved = bool(wh.startSystemMove())   # Wayland/X11 标准拖动
            except Exception:
                moved = False
        if not moved:   # 平台不支持时手动拖(X11 老路兜底;Wayland 不会走到这)
            self._drag = ev.globalPosition().toPoint() - self._win.frameGeometry().topLeft()

    def mouseMoveEvent(self, ev):
        if self._drag is not None and (ev.buttons() & QtCore.Qt.LeftButton):
            self._win.move(ev.globalPosition().toPoint() - self._drag)

    def mouseReleaseEvent(self, ev):
        self._drag = None
