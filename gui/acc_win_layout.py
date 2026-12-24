#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""MainWindow 的一部分 —— 画布布局:列式排布、拖动后的碰撞消解、一键整理、子图的分层布局。

以 mixin 的形式并入 acc_app.MainWindow:方法通过 self 访问主窗口的画布、状态栏和其它方法。
"""
from __future__ import annotations

from PySide6 import QtCore, QtGui, QtWidgets

import i18n_hook
from i18n import T
from acc_theme import _blacken_node


class LayoutMixin:
    """画布布局(混入 acc_app.MainWindow,不单独实例化)"""

    # ---- 总览标签:画布缩小到节点标题读不出时,每个节点上方显示一条屏幕上大小固定的短名字 ----
    OVERVIEW_BELOW = 0.62          # 视图缩放比例小于它时显示总览标签(此时节点标题的字高不到 7 像素)
    LAYOUT_GAP = 230               # _layout 排版时块与块之间留的空白;要大于 _resolve_overlaps 的 margin(200),排完它才不用再推

    @staticmethod
    def _overview_text(view):
        """节点名的简短形式:去掉括号里的实例名和末尾的 RTL 模块名,最多 34 个字符。"""
        try:
            s = str(view.name)
        except Exception:
            return ""   # 取不到节点名:这个节点不显示总览标签
        for cut in (" (", "(", "  "):
            if cut in s:
                s = s.split(cut)[0]
        toks = s.split()
        while len(toks) > 1 and "_" in toks[-1]:      # 末尾的 RTL 模块名(axi_width_resizer 这种)在总览里不要
            toks.pop()
        s = " ".join(toks)
        return s if len(s) <= 34 else s[:33] + "…"

    def _add_overview_label(self, node):
        try:
            v = node.view
            if getattr(v, "_aiv_ovl", None) is not None:
                return
            lab = QtWidgets.QGraphicsSimpleTextItem(v)
            lab.setFlag(QtWidgets.QGraphicsItem.ItemIgnoresTransformations, True)   # 屏幕上大小固定
            f = lab.font()
            f.setPointSize(9)
            f.setBold(True)
            lab.setFont(f)
            lab.setBrush(QtGui.QColor("#16365c"))
            lab.setTransform(QtGui.QTransform.fromTranslate(0, -(QtGui.QFontMetrics(f).height() + 2)))  # 放在节点上沿之上
            lab.setZValue(50)
            lab.setAcceptedMouseButtons(QtCore.Qt.NoButton)        # 不挡鼠标:点的还是节点
            lab.setVisible(False)
            v._aiv_ovl = lab
        except Exception:
            return   # 总览标签建不出来:缩小时这个节点上方没有名字,其余照常
        if getattr(self, "_ovl_timer", None) is None:
            self._ovl_timer = QtCore.QTimer(self)
            self._ovl_timer.timeout.connect(self._refresh_overview_labels)
            self._ovl_timer.start(250)

    @staticmethod
    def _fit_info_widgets(node):
        """节点体里的说明框:把全文放进悬停提示(放宽之后仍然放不下的长说明,悬停能看到全文)。文字没变就什么都不做。
        框的宽度不在这里管:acc_theme.CardNodeItem._align_widgets_horizontal 摆放控件时,把文字框放宽到节点里空着的地方
        (节点自己的大小不变)。早先在这里直接加宽输入框,承载它的代理控件不跟着变,反而被裁得更多。"""
        for wd in list(getattr(node.view, "widgets", {}).values()):
            try:
                le = wd.get_custom_widget()
            except Exception:
                continue   # 不是带内嵌 QWidget 的控件
            if isinstance(le, QtWidgets.QLineEdit) and getattr(le, "_aiv_txt", None) != le.text():
                le._aiv_txt = le.text()
                le.setToolTip(le.text())
                le.setCursorPosition(0)            # 从头显示,不要停在截断处的中间

    def _refresh_overview_labels(self):
        """按当前缩放决定总览标签显不显示,并把文字跟上节点名(切语言之后节点名会变)。"""
        try:
            scale = self.graph.viewer().transform().m11()
            show = scale < self.OVERVIEW_BELOW
            nodes = list(self.graph.all_nodes())
            #   同一排、靠得近的两个节点,左边那个的标签会压到右边那个的标签上(「Accelerator DMA final r…」):
            #   每个标签最多占到「右边最近的同排节点」之前,放不下就以「…」结尾。位置和缩放没变就不重算。
            rects = [n.view.sceneBoundingRect() for n in nodes] if show else []
            key = (round(scale, 4), tuple((round(r.left()), round(r.top())) for r in rects), tuple(n.view.name for n in nodes))
            relimit = show and key != getattr(self, "_ovl_key", None)
            self._ovl_key = key if show else None
            for i, n in enumerate(nodes):
                self._fit_info_widgets(n)
                lab = getattr(n.view, "_aiv_ovl", None)
                if lab is None:
                    continue
                if show and (relimit or not lab.isVisible()):
                    t = self._overview_text(n.view)
                    fm = QtGui.QFontMetrics(lab.font())
                    row = 26.0 / max(scale, 1e-6)                    # 标签那一行的高度(场景单位)
                    room = None
                    for j, r in enumerate(rects):
                        #   右边那个节点挡得到这条标签的两种情形:它的标签和这条在同一行(两个节点上沿差不到一行);
                        #   或者它的节点体(连同它自己的标签)竖直方向盖住这条标签所在的那一行 —— 右邻的节点比这个高出一截时
                        #   就是这样。
                        if j != i and r.left() > rects[i].left() and (r.top() - row) < rects[i].top() and r.bottom() > (rects[i].top() - row):
                            gap = (r.left() - rects[i].left()) * scale - 12.0
                            room = gap if room is None else min(room, gap)
                    if room is not None and fm.horizontalAdvance(t) > room:
                        t = fm.elidedText(t, QtCore.Qt.ElideRight, int(max(room, 30)))
                    if lab.text() != t:
                        lab.setText(t)
                if lab.isVisible() != show:
                    lab.setVisible(show)
        except Exception:
            pass   # 定时刷新里出错(多半是节点正在被删):下一轮再来

    def _hook_node_collision(self, node):
        """给节点的图形项挂 mouseReleaseEvent hook:松手(拖动结束)→ 碰撞消解,
        把与它重叠/太近的块推开(松手时整理,拖动过程自由,不卡)。"""
        self._add_overview_label(node)
        # Vivado IP 块观感:淡蓝底 + 纯黑字/黑引脚。块底比纯白蓝一档(#d6e4f5),
        #   各算子只留极微色相辨识(几乎看不出)。
        try:
            #   只上一次色:撤销删除 / 重做添加时 NodeGraphQt 会对同一个节点再发 node_created,每次都混色的话颜色会一点点漂
            if getattr(node, "_aiv_tinted", False):
                raise StopIteration
            node._aiv_tinted = True
            r, g, b = node.color()[:3]
            # 主体拉到淡蓝底(214,228,245):92% 淡蓝 + 8% 原色
            nr = int(214*0.92 + r*0.08)
            ng = int(228*0.92 + g*0.08)
            nb = int(245*0.92 + b*0.08)
            node.set_color(nr, ng, nb)
            # 黑字 + i18n 翻译须在节点【完全建好后】设(node_created 太早);延迟到空闲再刷。
            QtCore.QTimer.singleShot(0, lambda _n=node: (_blacken_node(_n), i18n_hook.translate_node(_n)))
        except Exception:
            pass   # 已经上过色的走这里(上面用 StopIteration 跳出);真出错也只是少一次上色
        try:
            v = node.view
            if getattr(v, "_collision_hooked", False):
                return
            orig = v.mouseReleaseEvent
            orig_press = v.mousePressEvent
            def pressed(ev, _orig=orig_press, _n=node):
                try:
                    _n._press_pos = tuple(_n.pos())     # 记下按下时的位置,松开时用来判断是不是真拖动过
                except Exception:
                    _n._press_pos = None
                _orig(ev)
            def wrapped(ev, _orig=orig, _n=node):
                _orig(ev)                       # 先走原逻辑(完成拖动/选择)
                try:
                    #   只在这个节点真被拖动过之后才消解碰撞:默认示例的间距本身不满足 margin,
                    #   每次松开鼠标都做的话,单击一下别的节点就被推开、画布变成「已修改」。
                    moved = getattr(_n, "_press_pos", None) is not None and tuple(_n.pos()) != _n._press_pos
                    if moved:
                        self._resolve_overlaps(list(self.graph.all_nodes()))
                except Exception:
                    pass   # 松手后的整理出错:节点留在松手的位置
            v.mousePressEvent = pressed
            v.mouseReleaseEvent = wrapped
            v._collision_hooked = True
        except Exception:
            pass   # 挂不上拖动钩子:这个节点松手后不自动推开重叠,可以用「整理布局」

    def _resolve_overlaps(self, nodes, margin=200, iters=80):
        """碰撞消解:每块 = 真实 boundingRect + 外扩 margin。若两块外扩区重叠,沿重叠较小的
        轴把它们对推开,直到任意两块外扩区都不重叠。迭代法(节点少,几十次够收敛)。
        margin=外扩一圈的像素(保证块与块之间至少留 margin 空白)。"""
        def rect_of(n):
            try:
                r = n.view.boundingRect(); x, y = n.pos()
                w, h = r.width(), r.height()
            except Exception:
                x, y = n.pos(); w, h = 400.0, 250.0
            # 外扩 margin/2(两块各扩一半 → 块间距 = margin)
            m = margin / 2.0
            return [x - m, y - m, w + margin, h + margin]   # [x,y,w,h]
        ns = [n for n in nodes if n is not None]
        for _ in range(iters):
            moved = False
            for i in range(len(ns)):
                for j in range(i + 1, len(ns)):
                    a, b = rect_of(ns[i]), rect_of(ns[j])
                    # 两轴的重叠量
                    ox = min(a[0]+a[2], b[0]+b[2]) - max(a[0], b[0])
                    oy = min(a[1]+a[3], b[1]+b[3]) - max(a[1], b[1])
                    if ox > 0 and oy > 0:   # 外扩区重叠
                        acx, acy = a[0]+a[2]/2, a[1]+a[3]/2
                        bcx, bcy = b[0]+b[2]/2, b[1]+b[3]/2
                        if ox < oy:   # 沿 x 推开(重叠较小的轴,动得少)
                            d = (ox/2 + 1)
                            sign = 1 if bcx >= acx else -1
                            self._nudge(ns[i], -sign*d, 0); self._nudge(ns[j], sign*d, 0)
                        else:         # 沿 y 推开
                            d = (oy/2 + 1)
                            sign = 1 if bcy >= acy else -1
                            self._nudge(ns[i], 0, -sign*d); self._nudge(ns[j], 0, sign*d)
                        moved = True
            if not moved:
                break

    def _nodes_overlap(self):
        """画布上有没有两个节点真的压在一起(按图元的实际大小,不留间距)。"""
        rs = []
        for n in self.graph.all_nodes():
            r = n.view.boundingRect()
            x, y = n.pos()
            rs.append(QtCore.QRectF(x, y, r.width(), r.height()))
        return any(rs[i].intersects(rs[j]) for i in range(len(rs)) for j in range(i + 1, len(rs)))

    def _nudge(self, n, dx, dy):
        try:
            x, y = n.pos(); n.set_pos(x + dx, y + dy)
        except Exception:
            pass   # 节点正在被删:不推它

    def _tidy_layout(self):
        """一键整理:从当前画布按 is_* 标记找出各节点,重组 _layout 参数,列式重排。
        修"节点挤成一坨"(进出子画布/手动拖动/加载后坐标堆叠)。找不到的节点位当无(_layout 会跳过)。"""
        try:
            nodes = list(self.graph.all_nodes())
            def find(attr, want=True):
                for n in nodes:
                    if getattr(type(n), attr, None) == want:
                        return n
                return None
            def find_all(attr, want=True):
                return [n for n in nodes if getattr(type(n), attr, None) == want]

            riscv = find("is_riscv") or next((n for n in nodes if type(n).__name__ == "RiscvSocNode"), None)
            ctrl  = find("is_ctrl_xbar")
            data  = find("is_data_xbar")
            dram  = find("is_dram")
            # 算子节点 = 有 op_key 的
            op_nodes = [n for n in nodes if getattr(n, "op_key", None)]
            # per-op resizer:is_axi_resizer 且不是 cpu_upsizer/dma_wide(那俩是尾链件)
            rsz = [n for n in nodes if getattr(type(n), "is_axi_resizer", False)
                   and not getattr(type(n), "is_cpu_upsizer", False)
                   and not getattr(type(n), "is_dma_wide", False)]
            # 尾链件(统一宽路):wrsz(wrapper resizer,=第一个 per-op 之外的 resizer 不好分,用位置近似)
            dmaw = find("is_dma_wide")
            rdsp = find("is_rd_split")     # 加速器读 4KB 拆分器
            asram = find("is_acc_sram")    # 加速器片上 scratchpad SRAM
            upsz = find("is_cpu_upsizer")
            warb = find("is_wide_arb")
            arb  = next((n for n in nodes if type(n).__name__ == "SocArbNode"), None)
            # wrsz(wrapper 128 resizer):is_axi_resizer 里既不是 per-op(数量多)也不是 upsz/dmaw 的那个。
            #   简化:rsz_for 只映射能一一对应算子的;wrsz 交给 _layout 的 None 兜底(它会跳过定位)。
            rsz_for = {}
            for i, opn in enumerate(op_nodes):
                if i < len(rsz):
                    rsz_for[opn] = rsz[i]
            wrsz = rsz[len(op_nodes)] if len(rsz) > len(op_nodes) else None

            if dmaw or upsz or warb:   # 统一宽路(有宽路件)
                tail = (wrsz, dmaw, rdsp, arb, upsz, warb) if rdsp else (wrsz, dmaw, arb, upsz, warb)
            else:
                tail = (wrsz, None, arb)
            if riscv and dram:
                self._layout(riscv, ctrl, data, dram, op_nodes, rsz_for, tail=tail, asram=asram)
                self._resolve_overlaps(nodes)   # 按真实体积+外扩 margin 消解重叠(保证外扩区无别的块)
                try: self.graph.fit_to_selection() if hasattr(self.graph, "fit_to_selection") else None
                except Exception: pass   # 缩放失败:布局已经排好,只是视图没跟过去
        except Exception as e:
            try:
                QtWidgets.QMessageBox.information(self, T("整理布局"), T("整理时出错(不影响画布):\n{e}").format(e=e))
            except Exception:
                pass   # 连提示框都弹不出(窗口正在关):放过

    def _layout(self, riscv, ctrl, data, dram, op_nodes, rsz_for=None, tail=None, asram=None):
        """显式列式布局(WSLg 下 auto_layout 不可靠),各列/各行留足间距,**保证零 overlap**。
        完整数据通路(与 RTL 一致),按 DRAM_DW 两条尾链:
          公共段: RISC-V → 控制 crossbar → 算子(竖排) → per-op resizer 列 → 数据 crossbar(Nto1)
                  → wrapper resizer(u_rsz_out,→128)
          DRAM_DW=32 尾链 tail=(wrsz, w32, arb):wrsz → 128→32 → axi4_arb(4→1) → DRAM(取指/访存进 arb)。
          DRAM_DW>32 尾链 tail=(wrsz, dmaw, arb, upsz, warb):
              wrsz → u_dma_wide(128→DRAM_DW) ┐                  axi4_arb(CPU合流) → u_cpu_upsizer ┐
                                              └→ axi_arb_wide(2→1, in1=加速器宽) ← in0=CPU升宽 ┘ → DRAM
        rsz_for: {op_node: per-op resizer} —— 每算子一个,放它右侧、与它同高。
        tail: 3 元(32b 路)或 5 元(宽路)—— 数据 crossbar 之后到 DRAM 的几级。
        """
        rsz_for = rsz_for or {}
        tail = tail or (None, None, None)
        wide = len(tail) >= 5
        rdsp = None
        if wide:
            if len(tail) == 6:                       # 宽路带读拆分器 u_acc_rd_split
                wrsz, dmaw, rdsp, arb, upsz, warb = tail
            else:                                    # 兼容旧 5 元(无 rd_split)
                wrsz, dmaw, arb, upsz, warb = tail
            w32 = None
        else:
            wrsz, w32, arb = tail
            dmaw = upsz = warb = None
        # 列的 x、行的 y 都按节点现在的大小排,块与块之间留 LAYOUT_GAP:排完本身就满足 _resolve_overlaps 的间距。
        #   写死列坐标的话,比列距还宽的节点(RISC-V、片上 SRAM)会互相压着,推开之后连线绕成一团。
        GAP = self.LAYOUT_GAP

        def size(nd):
            if nd is None:
                return 0.0, 0.0
            try:
                nd.view.draw_node()            # 文字刚改过的节点,重摆是排在空闲时做的;这里要的是现在的大小
                r = nd.view.boundingRect()
                return r.width(), r.height()
            except Exception:
                return 400.0, 250.0            # 量不到(图元还没建好)时按一个典型大小排,_resolve_overlaps 兜底

        def col_w(*nds):
            return max([size(nd)[0] for nd in nds if nd is not None] or [0.0])

        def centered(nd, x):
            nd.set_pos(x, -size(nd)[1] / 2.0)

        try:
            x = 0.0
            centered(riscv, x)
            x += size(riscv)[0] + GAP
            # 控制 crossbar;加速器片上 SRAM(配置路)在它下面,同一列
            ch = size(ctrl)[1]
            if asram is not None:
                tot = ch + GAP + size(asram)[1]
                ctrl.set_pos(x, -tot / 2.0)
                asram.set_pos(x, -tot / 2.0 + ch + GAP)
            else:
                centered(ctrl, x)
            x += col_w(ctrl, asram) + GAP
            # 算子竖排;每个算子的 per-op resizer 在它右边一列、与它顶端对齐
            rszs = [rsz_for.get(o) for o in op_nodes]
            rows = [max(size(o)[1], size(rz)[1]) for o, rz in zip(op_nodes, rszs)]
            y = -(sum(rows) + GAP * max(0, len(rows) - 1)) / 2.0
            x_rsz = x + col_w(*op_nodes) + GAP
            for o, rz, rh in zip(op_nodes, rszs, rows):
                o.set_pos(x, y)
                if rz is not None:
                    rz.set_pos(x_rsz, y)
                y += rh + GAP
            if op_nodes:
                x = x_rsz + ((col_w(*rszs) + GAP) if any(rz is not None for rz in rszs) else 0.0)
            centered(data, x)
            x += size(data)[0] + GAP
            if wrsz is not None:
                centered(wrsz, x)
                x += size(wrsz)[0] + GAP
            if wide:
                # 宽路:上半路 u_dma_wide → 读 4KB 拆分器,下半路 axi4_arb(CPU 合流)→ CPU 升宽器,两路汇到 axi_arb_wide,再到 DRAM
                x_top = x_bot = x
                for nd in (dmaw, rdsp):
                    if nd is not None:
                        nd.set_pos(x_top, -GAP / 2.0 - size(nd)[1])
                        x_top += size(nd)[0] + GAP
                for nd in (arb, upsz):
                    if nd is not None:
                        nd.set_pos(x_bot, GAP / 2.0)
                        x_bot += size(nd)[0] + GAP
                x = max(x_top, x_bot)
                if warb is not None:
                    centered(warb, x)
                    x += size(warb)[0] + GAP
            else:
                for nd in (w32, arb):                 # 32b 路:128→32,再 axi4_arb(4→1)
                    if nd is not None:
                        centered(nd, x)
                        x += size(nd)[0] + GAP
            centered(dram, x)
        except Exception:
            try:
                self.graph.auto_layout_nodes()
            except Exception:
                pass   # 连库的自动布局也失败:节点留在原处,后面的 _resolve_overlaps 兜底

    def _layout_internal(self, spec, made):
        """分层布局内部节点图:depth(数据流层级)→ y;同层并排 → x 居中。"""
        ids = [b[0] for b in spec["blocks"]]
        edges = spec["edges"]
        succ = {i: [] for i in ids}
        indeg = {i: 0 for i in ids}
        for a, c in edges:
            if a in succ and c in indeg:
                succ[a].append(c); indeg[c] += 1
        # 最长路径深度(拓扑)——源(入度0)深度0,其余 = max(前驱深度)+1
        depth = {i: 0 for i in ids}
        # 用 Kahn 拓扑序推进最长路径
        from collections import deque
        dq = deque([i for i in ids if indeg[i] == 0])
        ind = dict(indeg)
        order = []
        while dq:
            u = dq.popleft(); order.append(u)
            for v in succ[u]:
                if depth[v] < depth[u] + 1: depth[v] = depth[u] + 1
                ind[v] -= 1
                if ind[v] == 0: dq.append(v)
        # 没拓扑到的(理论不会)按出现序兜底
        for i in ids:
            if i not in order: order.append(i)
        # 按 depth 分组,组内按 blocks 原序
        from collections import defaultdict
        layers = defaultdict(list)
        for i in ids:
            layers[depth[i]].append(i)
        # 左→右横向数据流:depth → x(往右推进);同层并排 → y(纵向居中铺开)。
        COL_W = 320      # 层间距(横向数据流方向)
        ROW_H = 150      # 同层并排间距(纵向)
        for d in sorted(layers):
            col = layers[d]
            n = len(col)
            for j, i in enumerate(col):
                x = d * COL_W
                y = (j - (n - 1) / 2.0) * ROW_H      # 同层居中铺开
                try: made[i].set_pos(x, y)
                except Exception: pass   # 这个块没建出来:不摆
