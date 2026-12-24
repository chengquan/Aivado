#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""QSoC007_AXI 加速器 — 节点编辑器 GUI(NodeGraphQt + PySide6)。

拖拽独立 AXI 算子节点搭 SoC → 「导出工程」产出可独立编译验证的完整工程文件夹。
模型 = 「独立 AXI 算子 + 双参数化 crossbar」(本工程的组装式 block 化,区别于旧裁剪式 socgen)。

后端:导出时调 src/operator/top/gen_acc_top.py --keys <算子key列表>
  生成平铺顶层 aivado_acc_flat.v(N_SLV/N_MST 随算子数自动撑开),再由 export_project.py 打包整套
  RTL/driver/tb/run_sim 成自包含工程(顶层名/功能列表/driver 窗口位都按所选算子自动适配)。

GUI 完全自包含于 QSoC007_AXI,不依赖任何外部工程(仅借鉴 NodeGraphQt 用法)。
运行:gui/.venv/bin/python gui/acc_app.py
"""
from __future__ import annotations

import json
import os
import subprocess
import sys

from NodeGraphQt import NodeGraph, PropertiesBinWidget
from PySide6 import QtCore, QtGui, QtWidgets

import acc_nodes
import custom_ops
import i18n_hook
from acc_nodes import (
    BUILTIN_NODES, CtrlXbarNode, DataXbarNode, RiscvSocNode, DramNode, AxiResizerNode,
    WrapperResizerNode, SocArbNode,
    CpuUpsizerNode, WideArbNode, DmaWideNode,   # 方案② 宽路节点(DRAM_DW>32)
    RdSplitNode,                                # 加速器读 4KB 拆分器(u_acc_rd_split,在 dmaw 读口↔宽arb in1 之间)
    AccSramNode,                                # 加速器片上 scratchpad SRAM(u_acc_mmio,tap output7 MMIO)
)
from i18n import T, set_lang, current_lang
from acc_common import (
    DEFAULT_DRAM_DW, DEFAULT_EXAMPLE_KEYS, EXAMPLES, GEN, HERE, MODELS_DIR, ROOT, TOP_DIR,
    _CSR_WIN_AUTO, _HEADLESS_PLATFORMS, _node_has_prop, _rmtree_force, assign_ctrl_windows, report_problem,
    window_gaps, window_table,
)
from acc_theme import (
    Theme, _TitleBar, _app_stylesheet, _apply_canvas_theme, _blacken_node, _install_card_nodes,
    _show_text_heads, _theme_nodegraph_constants,
)
from acc_dse_dialog import DSEDialog
from acc_win_project import ProjectMixin
from acc_win_layout import LayoutMixin
from acc_win_dialogs import DialogsMixin
from acc_win_checks import ChecksMixin
from acc_win_export import ExportMixin

#   ↑ 上面有些名字本文件自己不用(如 Theme、EXAMPLES、DSEDialog):自检脚本和文档按 `acc_app.<名字>` 引用,
#     所以在这里重新导出。


#   >0 = 撤销栈正在执行撤销 / 重做,这期间任何 set_property 都不许再往栈里压(见 _install_undo_filter)
_UNDO_RUNNING = [0]
#   这些属性的改动不是「用户的编辑」:颜色(新节点上色)、选中、位置(程序摆放 / 碰撞消解;
#   用户拖动走的是 NodeGraphQt 自己的「移动」命令,不经这里)、名字(翻译时改的)
_NO_UNDO_PROPS = {"color", "text_color", "selected", "pos", "name"}


def _install_undo_filter():
    """撤销 / 重做(Ctrl+Z / Ctrl+Y)的过滤:下划线开头的属性(`_axi_m`「当前配置」「控制窗口」…)
    是程序按别的属性**算出来**的说明文字,改它们不该进撤销栈 —— 否则改一次 Tout,Ctrl+Z 先撤掉的
    是一行说明文字,而不是 Tout。NodeGraphQt 的 set_property 本来就有 push_undo 参数,这里统一把
    `_` 开头的改成 False。只装一次。
    ★另外两条:
      · 撤销 / 重做执行当中一律不压栈。NodeGraphQt 在撤销 / 重做里会发 node_created,我们挂在上面的
        钩子给节点上色(set_color → set_property("color"))—— 在撤销栈执行命令时往里压命令,
        正在执行的那条被删掉,进程崩溃(0xC0000005;「添加 IP → Ctrl+Z ×4 → Ctrl+Y → Ctrl+Z」6 步就能复现)。
      · 颜色 / 选中 / 位置 / 名字也不进栈:否则加一个 IP 要按 4 次 Ctrl+Z,第 3 次还会把节点挪回 (0,0)。"""
    from NodeGraphQt import BaseNode, NodeObject
    for cls in (NodeObject, BaseNode):
        orig = cls.__dict__.get("set_property")
        if orig is None or getattr(orig, "_aiv_no_undo_for_derived", False):
            continue

        def _sp(self, name, value, push_undo=True, _orig=orig):
            if _UNDO_RUNNING[0] or (isinstance(name, str)
                                    and (name.startswith("_") or name in _NO_UNDO_PROPS)):
                push_undo = False
            return _orig(self, name, value, push_undo=push_undo)
        _sp._aiv_no_undo_for_derived = True
        cls.set_property = _sp


_install_undo_filter()


class MainWindow(ProjectMixin, LayoutMixin, DialogsMixin, ChecksMixin, ExportMixin,
                 QtWidgets.QMainWindow):
    """主窗口:画布 + 工具栏 + 下方的属性/报告面板。

    只留【画布本身】的事在这里:建窗口、工具栏、增删节点、铺示例、进出子图、读画布状态。
    其余按职责放在几个 mixin 里(各一个文件):
      ProjectMixin  acc_win_project.py   未保存判断 / 保存 / 打开
      LayoutMixin   acc_win_layout.py    布局与碰撞消解
      DialogsMixin  acc_win_dialogs.py   算子配置、AXI 配置、地址映射、注册/导入算子
      ChecksMixin   acc_win_checks.py    检查 AXI 参数
      ExportMixin   acc_win_export.py    导出工程 / 自由网表
    """
    def __init__(self, restore=None):
        """restore:切语言时由旧窗口交过来的状态(见 _on_lang_changed),平时为 None。"""
        super().__init__()
        self._restore = restore or {}
        self._project_path = None       # 当前 .quan 的路径;None = 还没存过
        self._example_args = None       # 上一次 _load_example 的参数(切语言时照样重铺)
        self._clean_fp = None           # 上次加载/保存时的画布指纹(见 _canvas_fingerprint)
        self._touched = False           # 指纹看不出来、但确实算改动的(DSE 生成、切语言带过来的)
        self._dse_bind = None           # 「DSE → 画布」留下的导出参数(见 ExportMixin._export_params)
        self._skip_close_prompt = False
        self.setWindowTitle(T("Aivado — 拖块搭 AI SoC"))
        self.resize(1280, 800)
        # 无边框 + 自绘标题栏(setMenuWidget 置顶整行):双击最大化/还原、拖动、三按钮。
        #   缩放靠右下角 QSizeGrip(状态栏自带)+ 最大化切换,系统边框已去除。
        self.setWindowFlag(QtCore.Qt.FramelessWindowHint, True)
        self.setMenuWidget(_TitleBar(self))
        self.statusBar().setSizeGripEnabled(True)

        i18n_hook.install()                  # i18n 拦截层:节点名/端口名/属性自动过 T()
        _theme_nodegraph_constants()         # 建图前:连线/端口/网格默认色 → 青蓝(须早于 NodeGraph())
        _install_card_nodes()                # 建图前:节点外观 → 卡片风(白身+蓝渐变标题栏),须早于建节点
        self.graph = NodeGraph()
        _apply_canvas_theme(self.graph)      # 画布 Vivado 深灰 + 细网格线
        try:
            self.graph.set_acyclic(False)   # 算子↔DRAM 双向数据流会成环,关掉环检测
        except Exception as e:
            report_problem(T("画布的环检测没能关掉:连成环的线(算子 ↔ DRAM)可能被拒绝。"), e)
        self.base_classes = [RiscvSocNode, CtrlXbarNode, DataXbarNode, DramNode,
                             AxiResizerNode, WrapperResizerNode, SocArbNode,
                             # 方案② 宽路节点(DRAM_DW>32 时手动/示例添加):CPU 升宽器、宽 arb、加速器宽末级
                             CpuUpsizerNode, WideArbNode, DmaWideNode, RdSplitNode, AccSramNode]
        # 内置算子 + GUI 注册的自定义算子(gui/custom_ops.json)动态生成的节点
        self.op_classes = list(BUILTIN_NODES) + acc_nodes.load_custom_nodes()
        self.all_node_classes = self.base_classes + self.op_classes
        for cls in self.all_node_classes:
            self.graph.register_node(cls)

        self.props = PropertiesBinWidget(node_graph=self.graph)
        self.props.setWindowFlags(QtCore.Qt.Widget)
        # 双击:算子节点 → 进它的内部架构子画布;其它节点 → 编辑属性
        self.graph.node_double_clicked.connect(self._on_node_dclick)
        # 拖拽碰撞:每个新节点挂 mouseReleaseEvent hook,松手→碰撞消解(推开重叠)。
        try:
            self.graph.node_created.connect(self._hook_node_collision)
        except Exception as e:
            report_problem(T("节点的拖动整理没接上:新节点不会自动上色,松手后也不会推开重叠。"), e)
        # 连接约束校验:位宽不匹配 / 超过 crossbar 扇入扇出上限 → 拒绝(回退连线 + 提示)。
        self._validating = True          # _load_example 程序化连线时置 False,跳过校验(本就合法)
        self.graph.port_connected.connect(self._on_port_connected)
        #   一口一线的口上再连一根时,NodeGraphQt 会先**悄悄**断掉已有那根:这里提示出来
        try:
            self.graph.port_disconnected.connect(self._on_port_disconnected)
        except Exception:
            pass   # 接不上只是少一句「已断开」的提示,连线本身不受影响
        # 可配但受约束:改 resizer 等位宽下拉后,重校验该节点的连线 + 限定合法值。
        try:
            self.graph.property_changed.connect(self._on_node_property_changed)
        except Exception as e:
            report_problem(T("参数联动没接上:改位宽、Tout、外设勾选之后,端口和说明不会自动刷新。"), e)
        # 子画布状态:None=主画布;否则=当前正在看的算子 key。_saved_session 存主画布
        self._subview_op = None
        self._saved_session = None
        self._internal_registered = set()   # 已 register 过的内部节点类(避免重复注册)

        # 面板在画布下方:下栏内部左右并排(节点参数 | 生成结果)。
        bottom = QtWidgets.QSplitter(QtCore.Qt.Horizontal)
        props_box = QtWidgets.QGroupBox(T("节点参数(双击节点编辑)"))
        pl = QtWidgets.QVBoxLayout(props_box)
        #   上面是「选中节点的信息」(配置摘要、位宽、窗口、连线)。算子的参数都是隐藏属性(双击弹框改),
        #     所以 NodeGraphQt 的属性面板只留给 RISC-V 节点这类没有配置框的节点,库自带的那排控件(显示上限 / Lock / Clear)藏起来。
        self._node_info = QtWidgets.QTextBrowser()
        self._node_info.setOpenLinks(False)
        self._node_info.setPlaceholderText(T("单击节点看它的信息;双击算子 / 接口节点打开配置框。"))
        pl.addWidget(self._node_info, 3)
        pl.addWidget(self.props, 2)
        self.props.hide()          # 平时没用;双击没有配置框的节点(如 RISC-V)时才露出来
        for w in (getattr(self.props, "_limit", None), getattr(self.props, "_btn_lock", None)):
            if w is not None:
                w.hide()
        for b in self.props.findChildren(QtWidgets.QPushButton):
            if b.text() in ("Clear", "Lock", "Unlock"):
                b.hide()
        try:
            self.graph.node_selection_changed.connect(lambda *_: self._show_node_info())
        except Exception:
            pass   # 接不上:单击节点时信息栏不更新,双击配置照常
        report_box = QtWidgets.QGroupBox(T("生成结果 / 配置预览"))
        rl = QtWidgets.QVBoxLayout(report_box)
        self.report = QtWidgets.QPlainTextEdit(); self.report.setReadOnly(True)
        self.report.setStyleSheet("font-family: monospace; font-size: 12px;")
        rl.addWidget(self.report)
        import acc_common
        acc_common.PROBLEM_SINK = self._on_problem       # 「没做成但没让界面停下来」的事由这个窗口显示(见 acc_common.report_problem)
        bottom.addWidget(props_box); bottom.addWidget(report_box)
        bottom.setSizes([420, 860])

        split = QtWidgets.QSplitter(QtCore.Qt.Vertical)
        split.addWidget(self.graph.widget); split.addWidget(bottom)
        split.setSizes([640, 200])      #画布多给一点(原 560/300,下栏占三分之一多)
        self.setCentralWidget(split)

        self._build_toolbar()
        self._install_delete_shortcut()
        self._install_context_menus()
        self.statusBar().showMessage(T("从「添加 IP」放节点 → 连成链路 → 「导出工程」产出可独立验证的工程。"))

        QtCore.QTimer.singleShot(300, self._initial_load)
        self._start_dirty_watch()          # 标题栏的未保存标记(acc_win_project)

    def _initial_load(self):
        """窗口起来后铺第一张画布:切语言带过来的画布 > 带过来的示例 > 默认示例。"""
        r = self._restore
        if r.get("session"):
            self._restore_session(r["session"])
            self._project_path = r.get("project_path")
            self._example_args = r.get("example")
            self._mark_clean()
            self._touched = bool(r.get("dirty"))
            self._update_title()
        elif r.get("example"):
            self._load_example(*r["example"])
        else:
            self._load_example(list(DEFAULT_EXAMPLE_KEYS))
        #   切语言带过来的「DSE → 画布」绑定(_load_example 会清掉它,所以放在最后恢复)
        if r.get("dse_bind"):
            self._dse_bind = r["dse_bind"]

    def closeEvent(self, ev):
        if self._skip_close_prompt or self._confirm_discard():
            ev.accept()
        else:
            ev.ignore()

    def _fit_all(self):
        """整张图刚好显示(不管当前选中了什么),并清掉选中。"""
        try:
            nodes = self.graph.all_nodes()
            if not nodes:
                return
            #   直接按全部节点缩放,不碰选中状态:NodeGraphQt 的 select_all / clear_selection 各往撤销栈里压一条宏,
            #     引用的是当时的节点,换一张画布之后再 Ctrl+Y 会访问已删的节点、进程崩溃。
            #   四周留一圈边(上边多留一点):最上面一排节点的总览标签画在节点上沿之上,贴边会被裁掉。
            #   做的事与 viewer.zoom_to_nodes 相同,只是把范围放大了一圈。
            v = self.graph.viewer()
            rect = v._combined_rect([n.view for n in nodes])
            v._scene_range = rect.adjusted(-30, -90, 30, 30)     # 场景单位;上边 90 ≈ 缩到 0.2 倍时标签那一行的高度
            v._update_scene()
            if v.get_zoom() > 0.1:
                v.reset_zoom(v._scene_range.center())
            #   最右边那个节点的总览标签比节点宽时会伸出视口被裁掉(「DRAM 端口 · AXI maste」):
            #   按缩放后的比例算出它多出来多少,右边再让出这么多,重排一次。
            try:
                scale = v.transform().m11()
                over = 0.0
                for n in nodes:
                    lab = getattr(n.view, "_aiv_ovl", None)
                    if lab is None or scale <= 0 or scale >= self.OVERVIEW_BELOW:
                        continue
                    fm = QtGui.QFontMetrics(lab.font())
                    need = fm.horizontalAdvance(self._overview_text(n.view)) / scale        # 标签在场景里占的宽度
                    over = max(over, n.view.sceneBoundingRect().left() + need - rect.right())
                if over > 30:
                    v._scene_range = rect.adjusted(-30, -90, over + 20, 30)
                    v._update_scene()
            except Exception as e:
                report_problem(T("适配视图时没能给最右边的节点名留出位置(可能被裁掉一截)。"), e)
            v.setUpdatesEnabled(True)             # 铺画布期间关着重绘(_begin_canvas_build),到这里才第一次画
            for n in self.graph.selected_nodes():
                n.view.setSelected(False)
        except Exception:
            try:
                self.graph.reset_zoom()
                self.graph.center_on(self.graph.all_nodes())
            except Exception:
                pass   # 连回退的缩放也失败:视图保持原样

    def _polish_after_load(self):
        """铺完画布后、空闲时:节点黑字 + 节点文字翻译(要等节点完全建好)。这一步也会改节点名,
        不算用户操作 —— 做完再清一次撤销栈(_after_canvas_load 清的时候它还没跑)。"""
        for n in self.graph.all_nodes():
            _blacken_node(n)
            i18n_hook.translate_node(n)
        try:
            self.graph.clear_undo_stack()
        except Exception:
            pass   # 清不掉撤销栈(库版本不带这个接口):Ctrl+Z 里会多出几步改名字的记录

    def _begin_canvas_build(self):
        """开始铺一张画布:先不重绘画布,等铺完、适配好视图再画(_fit_all 末尾打开)。
        不这样做的话,窗口出来的头一两秒画布是没适配的样子(只看得到左上角两三个节点),然后才跳到全图。"""
        try:
            self.graph.viewer().setUpdatesEnabled(False)
            QtCore.QTimer.singleShot(4000, lambda: self.graph.viewer().setUpdatesEnabled(True))   # 保险:铺的过程出错也要放开
        except Exception as e:
            report_problem(T("铺画布前没能暂停重绘(只影响观感:铺的过程会被看到)。"), e)

    def _clear_canvas(self):
        """清空画布(换示例 / 新建 / 进出子图之前)。
        清的过程中库会逐条发「连线断开」的信号,这些不是用户断的线:期间关掉连线校验,
        不然状态栏会留下一句「已断开:A → B(…要找回按 Ctrl+Z)」—— 换个示例就看到它,以为自己弄断了什么。"""
        was = getattr(self, "_validating", True)
        self._validating = False
        try:
            try:
                self.graph.clear_session()
            except Exception:
                for nd in list(self.graph.all_nodes()):       # 库的 clear_session 出错时逐个删,结果一样
                    self.graph.delete_node(nd)
        finally:
            self._validating = was

    def _after_canvas_load(self):
        """程序化铺完一张画布后的收尾:清选中 + 适配全图。

        ★清选中不是洁癖:`create_node` 默认把新建的节点设成选中,铺完之后最后建的那个
          (per-op resizer)一直亮着;而「适配视图 (F)」的规则是"有选中就只适配选中",
          于是启动后第一次按 F 是放大到那一个 resizer,而不是显示全图。
        """
        self._clear_sel()
        #   只读文字框显示开头(打开工程 / 子图返回 / 切语言带过来的画布不经 _blacken_node);
        #   节点信息栏跟着刷新。
        QtCore.QTimer.singleShot(0, lambda: ([_show_text_heads(n) for n in self.graph.all_nodes()],
                                             self._show_node_info()))
        #   铺画布本身(几十次 create_node / 连线)不算用户操作:清掉撤销栈,
        #   否则 Ctrl+Z 会把刚打开的示例一块一块拆掉。
        try:
            self.graph.clear_undo_stack()
        except Exception:
            pass   # 同上;清不掉时 Ctrl+Z 会把刚铺的画布一步步拆掉,只能放过
        QtCore.QTimer.singleShot(0, self._fit_all)

    # ----------------------------------------------------------- 工具栏
    def _toggle_max_restore(self):
        """最大化/还原切换(双击标题栏或工具栏空白处触发)。"""
        if self.isMaximized():
            self.showNormal()
        else:
            self.showMaximized()

    def event(self, ev):
        # 双击窗口标题栏(非客户区)→ 最大化/还原。标题栏由窗口系统绘制,常规鼠标事件
        #   到不了 Qt;NonClientAreaMouseButtonDblClick 是专门透传进来的通道(平台支持则触发,
        #   不支持时由系统自己的标题栏双击行为兜底)。
        if ev.type() == QtCore.QEvent.NonClientAreaMouseButtonDblClick:
            self._toggle_max_restore()
            return True
        return super().event(ev)

    def _fit_toolbar_texts(self):
        """窗口放不下工具栏的全名时,右半边五个按钮换成短名字(悬停提示不变);放得下再换回全名。
        不这样做的话 Qt 会把放不下的按钮折进最右的溢出箭头:1000 px 宽时「钻入 / 返回」就在箭头里。"""
        tb, acts = getattr(self, "_tb", None), getattr(self, "_compact_acts", None)
        if tb is None or not acts:
            return
        try:
            for act, full, _short in acts:
                if act.text() != full:
                    act.setText(full)
            if tb.sizeHint().width() > self.width():
                for act, _full, short in acts:
                    act.setText(short)
        except Exception:
            pass   # 换不了名字只是窄窗口下有按钮进溢出箭头,功能都在

    def resizeEvent(self, ev):
        super().resizeEvent(ev)
        self._fit_toolbar_texts()

    def _build_toolbar(self):
        tb = self.addToolBar(T("主工具栏")); tb.setMovable(False)
        # (工具栏双击最大化已撤——最大化/还原归自绘标题栏 _TitleBar 管)

        # 「文件 ▾」放工具栏最左(像 Vivado/常规软件的 File 菜单):新建/保存/打开工程(.quan)。
        #   新建=清空画布只留 RISC-V+DRAM 底座;保存=画布状态存文件(可再编辑);打开=读回。
        #   与「导出工程」正交(那个是生成可综合 RTL/tb)。
        #
        # 工具栏只留【每次都要点】的;其余收进「文件 ▾ / 添加 IP ▾ / 视图 ▾」三个菜单。
        #   全摊在一行时英文界面要 1772 px,放不下的被 Qt 折进溢出箭头(DSE 入口、适配视图都会被藏起来)。
        #   scripts/check_gui_smoke.py 守着「两种语言都放得下」。
        def _menu_button(text):
            btn = QtWidgets.QToolButton(); btn.setText(text)
            btn.setPopupMode(QtWidgets.QToolButton.InstantPopup)
            menu = QtWidgets.QMenu(btn)
            btn.setMenu(menu); tb.addWidget(btn)
            return menu

        def _menu_action(menu, text, slot, shortcut=None):
            act = menu.addAction(text)
            act.triggered.connect(lambda _=False: slot())
            if shortcut:
                act.setShortcut(QtGui.QKeySequence(shortcut))
                act.setShortcutContext(QtCore.Qt.WindowShortcut)
                self.addAction(act)     # 菜单没展开时快捷键也要生效 → 动作得挂在窗口上
            return act

        file_menu = _menu_button(T("文件 ▾"))
        _menu_action(file_menu, T("🆕 新建工程(空白画布)"), self._new_blank, "Ctrl+N")
        _menu_action(file_menu, T("📂 打开工程…"), self._open_project, "Ctrl+O")
        ex_menu = file_menu.addMenu(T("打开示例"))
        for ex in EXAMPLES:
            label, ops = ex[0], ex[1]
            wr = ex[2] if len(ex) > 2 else False
            tm = ex[3] if len(ex) > 3 else None
            dw = ex[4] if len(ex) > 4 else None   # DRAM_DW:示例没写就按定理前提取最窄的合法宽度(_load_example)
            act = ex_menu.addAction(T(label))
            act.triggered.connect(
                lambda _=False, o=ops, r=wr, t=tm, d=dw: self._open_example(o, r, t, d))
        file_menu.addSeparator()
        _menu_action(file_menu, T("💾 保存工程"), self._save_project, "Ctrl+S")
        _menu_action(file_menu, T("💾 另存为…"), self._save_project_as, "Ctrl+Shift+S")
        file_menu.addSeparator()
        _menu_action(file_menu, T("📦 导出工程…"), self._export, "Ctrl+E")
        # 自由原理图捕获:把画布【拓扑】(节点+连线)直接发射成结构 RTL 网表(GUI→RTL),
        #   连什么就生成什么(纯 Python,无 yosys)。附 DRC。
        _menu_action(file_menu, T("⚡ 导出自由网表 (GUI→RTL)…"), self._export_freeform)

        #   「编辑 ▾」:撤销 / 重做(接 NodeGraphQt 的撤销栈)、全选、删除。
        edit_menu = _menu_button(T("编辑 ▾"))
        _menu_action(edit_menu, T("撤销"), self._undo, "Ctrl+Z")
        _menu_action(edit_menu, T("重做"), self._redo, "Ctrl+Y")
        _sc_redo2 = QtGui.QShortcut(QtGui.QKeySequence("Ctrl+Shift+Z"), self)
        _sc_redo2.activated.connect(self._redo)
        edit_menu.addSeparator()
        _menu_action(edit_menu, T("全选"), self._select_all, "Ctrl+A")
        _menu_action(edit_menu, T("删除选中 (Del)"), self._delete_selected)

        #   「从 JSON 导入算子」放在「添加 IP ▾」的末尾:导入完,新算子就出现在这同一个菜单里。
        #   (Register New Op 按钮已移除——统一用 Import from JSON 批量导入;_register_new_op 保留备用)
        self._add_menu = _menu_button(T("添加 IP ▾"))
        self._rebuild_add_menu()

        view_menu = _menu_button(T("视图 ▾"))
        # 整理布局:一键把当前画布节点按 _layout 列式重排(修"节点挤成一坨")。
        tidy = _menu_action(view_menu, T("🧹 整理布局"), self._tidy_layout)
        tidy.setToolTip(T("把画布上所有节点按标准列式布局重新排开(零重叠),修节点挤在一起"))
        _menu_action(view_menu, T("👁 预览配置"), self._refresh)
        view_menu.setToolTipsVisible(True)

        # 阵列 Tout 每个算子单独配(双击算子的配置框 / 节点上的「阵列 Tout」),没有全局下拉。
        #   导出时:全局编译档固定 8(总线 128),各算子按自己的 Tout 经各自 converter 收到 128。
        #   这样语义干净:一个算子一个尺寸,像 Vivado 配 IP。
        tb.addSeparator()
        # 检查所有 AXI 接口参数是否正确(位宽匹配/扇入扇出/悬空/合法值),像"编译检查"。
        #   悬停提示说清它查什么,不重复按钮上的字
        def _tip(act, text):
            act.setToolTip(text)
            return act
        _tip(tb.addAction(T("🔧 检查 AXI 参数")),
             T("核对画布:连线位宽、crossbar 扇入扇出、悬空口、CSR 窗口;再试导出一次,"
               "确认 GUI 上的设置真写进了工程、仿真与综合档位一致")).triggered.connect(self._check_axi)
        _tip(tb.addAction(T("📦 导出工程")),
             T("生成可独立仿真、出 bit 的工程目录(RTL + CPU/SoC + 裸机驱动 + 仿真脚本 + FPGA 脚本)"
               "(Ctrl+E)")).triggered.connect(self._export)
        tb.addSeparator()
        # DSE(设计空间探索):接 models/dse.py,扫阵列/缓存/复用出逐层最优 latency。
        #   排在「地址映射」和视图那几个按钮前面:窗口窄(800 px)时工具栏放不下的进溢出箭头,入口级的功能要留在外面。
        self._tb = tb
        self._compact_acts = []           # [(动作, 全名, 短名)]:窗口窄时换短名,见 _fit_toolbar_texts
        _dse_act = tb.addAction(T("📊 DSE 设计空间探索"))
        self._compact_acts.append((_dse_act, T("📊 DSE 设计空间探索"), T("📊 DSE")))
        _tip(_dse_act,
             T("载入模型 JSON,扫阵列 / 缓存 / DRAM 宽度 / 复用方案,估逐层延迟;"
               "「生成 → 画布」按 ZCU102 预算摆出推荐的 SoC")).triggered.connect(self._open_dse)
        tb.addSeparator()
        _map_act = tb.addAction(T("🗺 地址映射"))
        self._compact_acts.append((_map_act, T("🗺 地址映射"), T("🗺 地址")))
        _tip(_map_act,
             T("每个算子的控制窗口 / CSR 基址 / 私有 SRAM 口")).triggered.connect(self._show_addr_map)
        # 适配视图:有选中→适配选中;没选中→适配全部(整张图刚好显示)。快捷键 F。
        _fit_act = tb.addAction(T("适配视图 (F)"))
        self._compact_acts.append((_fit_act, T("适配视图 (F)"), T("适配 (F)")))
        _tip(_fit_act,
             T("有选中就缩放到选中的节点,否则显示整张图")).triggered.connect(self._fit_view)
        # X = 钻入选中算子的内部架构子图;Z = 返回主体工程(与快捷键 X/Z 等价,放 F 旁边)。
        #   主画布:X 可用、Z 灰;子画布:X 灰、Z 可用(由 _enter/_exit_subview 切换)。
        self._xin_act  = tb.addAction(T("🔍 钻入算子 (X)"))
        self._xin_act.setToolTip(T("看选中算子的内部架构(只读子图)"))
        self._xin_act.triggered.connect(self._enter_subview_selected)
        self._zout_act = tb.addAction(T("⬆ 返回主体 (Z)"))
        self._zout_act.setToolTip(T("从算子内部架构回到 SoC 画布"))
        self._zout_act.triggered.connect(self._exit_subview)
        self._zout_act.setEnabled(False)      # 初始在主画布,Z 不可用
        self._compact_acts.append((self._xin_act, T("🔍 钻入算子 (X)"), T("🔍 钻入 (X)")))
        self._compact_acts.append((self._zout_act, T("⬆ 返回主体 (Z)"), T("⬆ 返回 (Z)")))

        # ---- 语言下拉(EN / 中文):切换后重建窗口让所有 T() 重新求值 ----
        self._lang_combo = QtWidgets.QComboBox()
        self._lang_combo.addItem("EN", "en")
        self._lang_combo.addItem("中文", "zh")
        self._lang_combo.setCurrentIndex(0 if current_lang() == "en" else 1)
        self._lang_combo.currentIndexChanged.connect(self._on_lang_changed)
        self._lang_combo.setToolTip(T("Language / 语言"))
        #   语言切换放进标题栏(最小化按钮左边):放在工具栏最右时,窗口 1000 px 宽就被挤进溢出箭头里。
        #   没有自绘标题栏的平台上退回工具栏最右。
        bar = self.menuWidget()
        if hasattr(bar, "add_right_widget"):
            bar.add_right_widget(self._lang_combo)
        else:
            spacer = QtWidgets.QWidget()
            spacer.setSizePolicy(QtWidgets.QSizePolicy.Expanding, QtWidgets.QSizePolicy.Preferred)
            tb.addWidget(spacer)                  # 把语言选择器推到最右
            tb.addWidget(self._lang_combo)

    def _open_dse(self):
        """打开 DSE(设计空间探索)窗口 —— 接 models/dse.py。非模态,存引用防被回收。"""
        try:
            self._dse_dialog = DSEDialog(self)
        except Exception as e:
            QtWidgets.QMessageBox.warning(self, "DSE", "Cannot open DSE window: %s" % e)
            return
        self._dse_dialog.show()
        self._dse_dialog.raise_()

    def _on_lang_changed(self, idx):
        """切语言:set_lang 后重建主窗口(大量 T() 在构造时求值,重建最干净、无缝)。"""
        lang = self._lang_combo.itemData(idx)
        if lang == current_lang():
            return
        # 切语言 = 重建窗口,画布要带过去(新窗口默认会铺示例,不带过去用户正在搭的画布就没了):
        #   · 没动过的内置示例:把示例参数带过去重铺一遍(说明文字随之换成新语言);
        #   · 其余(改过的 / 打开的工程):把画布原样带过去,连同「是否未保存」与工程路径。
        #     ⚠ 这种情况下节点上那些只读说明文字(下划线开头的属性)是存在画布里的,
        #       会停留在切换前的语言,直到下次重铺 —— 比丢画布好,但不是完全无缝。
        dirty = self._is_dirty()
        if self._subview_op is not None:
            self._exit_subview()
        if not dirty and not self._project_path and self._example_args:
            restore = {"example": self._example_args}
        else:
            restore = {"session": self._ordered_session(), "dirty": dirty,
                       "project_path": self._project_path, "example": self._example_args}
        restore["dse_bind"] = self._dse_bind
        set_lang(lang)
        try:
            QtCore.QSettings("Aivado", "gui").setValue("lang", lang)   # 下次启动沿用
        except Exception:
            pass   # 设置存不下:这次照常切换,只是下次启动不记得
        # 重建一个新窗口替换当前(保留位置/大小),旧窗口关闭
        geo = self.geometry()
        new = MainWindow(restore=restore)
        new.setGeometry(geo)
        new.show()
        # 让全局引用指向新窗口(避免被 GC),挂到 app
        QtWidgets.QApplication.instance()._main_window = new
        self._skip_close_prompt = True       # 画布已经交给新窗口了,这里不用再问
        self.close()

    def _fit_view(self):
        """让画布内容刚好全显示:有选中节点就适配选中,否则适配【全部】节点。"""
        try:
            if self.graph.selected_nodes():
                self.graph.fit_to_selection()
                return
        except Exception:
            pass   # 取选中 / 按选中缩放失败:改成显示整张图(下一行)
        self._fit_all()

    def _install_delete_shortcut(self):
        for key in (QtCore.Qt.Key_Delete, QtCore.Qt.Key_Backspace):
            sc = QtGui.QShortcut(QtGui.QKeySequence(key), self.graph.widget)
            sc.activated.connect(self._delete_selected)
        # X = 进入选中算子的内部子图;Z = 退出返回主体工程(像"钻进/钻出")。
        sc_x = QtGui.QShortcut(QtGui.QKeySequence(QtCore.Qt.Key_X), self.graph.widget)
        sc_x.activated.connect(self._enter_subview_selected)
        sc_z = QtGui.QShortcut(QtGui.QKeySequence(QtCore.Qt.Key_Z), self.graph.widget)
        sc_z.activated.connect(self._exit_subview)
        # F = 适配视图(所有东西刚好显示)。NodeGraphQt 的 viewer(QGraphicsView)有自己的
        #   keyPressEvent 会吃掉按键,QShortcut 装在 widget 上拿不到 → 改用 viewer 上的事件过滤器。
        try:
            self._viewer = self.graph.viewer()
            self._viewer.installEventFilter(self)
            self._viewport = self._viewer.viewport()          # 鼠标事件是发给视口的:标题上的双击在 eventFilter 里接
            self._viewport.installEventFilter(self)
        except Exception:
            # 退路:仍在主窗口装个 QShortcut(焦点在画布外时也能用)
            scf = QtGui.QShortcut(QtGui.QKeySequence(QtCore.Qt.Key_F), self)
            scf.activated.connect(self._fit_view)

    def eventFilter(self, obj, event):
        """拦截画布 viewer 的 F 键 → 适配视图(viewer 自己的 keyPressEvent 会吃键,故用过滤器)。"""
        try:
            if (obj is getattr(self, "_viewer", None)
                    and event.type() == QtCore.QEvent.KeyPress
                    and event.key() == QtCore.Qt.Key_F
                    and not event.modifiers()):
                self._fit_view()
                return True   # 消费掉,不再下传
            #   双击节点的【标题文字】:库把它当成「就地改名」,不发 node_double_clicked —— 于是双击节点最显眼的地方打不开配置框
            #   (标题以外的地方双击是正常的)。在这里接住,按双击节点处理。
            if (obj is getattr(self, "_viewport", None)
                    and event.type() == QtCore.QEvent.MouseButtonDblClick
                    and event.button() == QtCore.Qt.LeftButton):
                item = self._viewer.itemAt(event.position().toPoint())
                if type(item).__name__ == "NodeTextItem":
                    view = item.parentItem()
                    node = next((n for n in self.graph.all_nodes() if n.view is view), None)
                    if node is not None:
                        QtCore.QTimer.singleShot(0, lambda n=node: self._on_node_dclick(n))   # 等这次鼠标事件走完再弹框
                        return True
        except Exception:
            pass   # 按键判断出错:当作没拦到,交给默认处理
        return super().eventFilter(obj, event)

    def _enter_subview_selected(self):
        """X 键:把当前选中的算子节点钻进它的内部架构子画布。
        没选中算子 / 已在子画布 → 友好提示,不动作。"""
        if self._subview_op is not None:
            self.statusBar().showMessage(T("已在内部子图 — 按 Z 返回主体工程"))
            return
        sel = [n for n in self.graph.selected_nodes()
               if getattr(n, "op_key", "") in acc_nodes.OP_INTERNALS]
        if not sel:
            self.statusBar().showMessage(T("先选中一个算子节点,再按 X 看它的内部架构"))
            return
        n = sel[0]
        self._enter_subview(n.op_key, n)

    def _install_context_menus(self):
        """右键菜单:
        空白处 → 撤销 / 重做 / 适配视图 / 整理布局 / 检查 AXI 参数 / 导出工程;
        节点上 → 配置… / 看内部架构(算子)/ 删除。都调已有的方法,不另写逻辑。"""
        try:
            gm = self.graph.get_context_menu("graph")
            #   NodeGraphQt 自己往空白处菜单塞了「&Undo / &Redo」(直接调撤销栈,绕过本窗口的
            #   子图保护和刷新)。拿掉它们和后面那条分隔线,用下面自己的。
            acts = gm.qmenu.actions()
            for i, a in enumerate(acts):
                if a.text().replace("&", "") in ("Undo", "Redo"):
                    gm.qmenu.removeAction(a)
                    if i + 1 < len(acts) and acts[i + 1].isSeparator():
                        gm.qmenu.removeAction(acts[i + 1])
            for label, fn in ((T("撤销"), self._undo), (T("重做"), self._redo), (None, None),
                              (T("适配视图 (F)"), self._fit_view), (T("🧹 整理布局"), self._tidy_layout),
                              (None, None),
                              (T("🔧 检查 AXI 参数"), self._check_axi), (T("📦 导出工程…"), self._export)):
                if label is None:
                    gm.add_separator()
                else:
                    gm.add_command(label, (lambda _g, f=fn: f()))
        except Exception:
            pass   # 右键菜单装不上(库版本的菜单接口不同):菜单栏和快捷键里有同样的功能
        for cls in self.all_node_classes:
            self._add_node_context_menu(cls)

    def _add_node_context_menu(self, cls):
        """给一类节点挂右键菜单(自定义算子注册时也调)。"""
        try:
            nm = self.graph.get_context_menu("nodes")
            nm.add_command(T("配置…"), (lambda _g, n: self._on_node_dclick(n)), node_class=cls)
            if getattr(cls, "op_key", ""):
                #   和 X 键同一套判据(自定义算子没有内部架构图)
                nm.add_command(T("看内部架构 (X)"),
                               (lambda _g, n: (self._select_only(n), self._enter_subview_selected())),
                               node_class=cls)
            nm.add_command(T("删除"), (lambda _g, n: (self._select_only(n), self._delete_selected())),
                           node_class=cls)
        except Exception:
            pass   # 这一类节点的右键菜单装不上:双击配置、X 键、Delete 键照常可用

    def _undo(self):
        """撤销(Ctrl+Z)。子图是只读的内部架构图,不在那里撤销。"""
        if self._subview_op is not None:
            return
        _UNDO_RUNNING[0] += 1
        try:
            self.graph.undo_stack().undo()
        except Exception as e:
            report_problem(T("撤销没有做成"), e)
            return
        finally:
            _UNDO_RUNNING[0] -= 1
        self._resync_xbar_ports(grow_only=True)
        self._refresh()

    def _redo(self):
        """重做(Ctrl+Y / Ctrl+Shift+Z)。"""
        if self._subview_op is not None:
            return
        _UNDO_RUNNING[0] += 1
        try:
            self.graph.undo_stack().redo()
        except Exception as e:
            report_problem(T("重做没有做成"), e)
            return
        finally:
            _UNDO_RUNNING[0] -= 1
        self._resync_xbar_ports(grow_only=True)
        self._refresh()

    # ---- 选中:直接改图形项,不走 NodeGraphQt 的 select_all / clear_selection ----
    #   那两个各往撤销栈压一条宏(引用当时的节点):一次操作要多按几次 Ctrl+Z,换画布后又成了悬空引用。
    def _clear_sel(self):
        for n in self.graph.selected_nodes():
            try:
                n.view.setSelected(False)
            except Exception:
                pass   # 节点正在被删:跳过

    def _select_only(self, node):
        self._clear_sel()
        try:
            node.view.setSelected(True)
        except Exception:
            pass   # 节点正在被删:选不上就算了

    def _select_all(self):
        for n in self.graph.all_nodes():
            try:
                n.view.setSelected(True)
            except Exception:
                pass   # 节点正在被删:跳过

    def _delete_selected(self):
        sel = list(self.graph.selected_nodes())
        #   底座(biRISC-V SoC)节点不可删:留下它,其余选中的照常删,并在状态栏说明。
        base = [n for n in sel if getattr(type(n), "is_undeletable", False)]
        if base:
            sel = [n for n in sel if n not in base]
            for n in base:
                try:
                    n.view.setSelected(False)
                except Exception:
                    pass   # 节点正在被删:取消不了选中就算了
            self.statusBar().showMessage(
                (T("「%s」是每个工程都要有的底座,不能删(其余选中的节点照常删除)。") if sel
                 else T("「%s」是每个工程都要有的底座,不能删。")) % self._node_label(base[0]), 8000)
        deleted_op = any(getattr(n, "op_key", "") for n in sel)
        if not sel:
            return
        #   一次删多个 = 撤销栈里一步(Ctrl+Z 一次全回来)
        try:
            self.graph.begin_undo(T("删除 %d 个节点") % len(sel))
        except Exception:
            pass   # 库版本没有 begin_undo:这次删除在撤销栈里是一步一步的,不影响删除本身
        try:
            for n in sel:
                self.graph.delete_node(n)
        finally:
            try:
                self.graph.end_undo()
            except Exception:
                pass   # 和上面的 begin_undo 配对:库版本没有就跳过
        # 删掉算子 → 不强制收缩 crossbar 口(自由模式:尊重手动设的口数;空口导出时按算子数忽略)。
        #   要收口用户双击 crossbar 手动调。grow_only 保证至少够剩余算子用。
        if deleted_op:
            self._resync_xbar_ports(grow_only=True)
        self._refresh()

    # ----------------------------------------------------------- 节点操作
    def _node_cls_path(self, cls):
        return f"{cls.__identifier__}.{cls.__name__}"

    def _add_node(self, cls):
        if self._subview_op is not None:
            #   子图是只读的内部架构图,返回主体时会整张换回去 —— 加进来的节点会悄悄丢掉
            self.statusBar().showMessage(T("现在在算子内部架构图里(只读);先按 Z 返回主体工程再添加 IP"), 8000)
            return
        # 基础设施节点(RISC-V 底座 / 两个 crossbar / 片外 DRAM)是固定单例:
        # 本架构拓扑 = 单 CPU + 单 DRAM + 双 crossbar + N 个算子,只有算子可多个。
        # crossbar 端口数随算子数自动撑开,DRAM/CPU 是工程固定 RTL,加第 2 个无意义且会误导。
        # 顶层固定单例的 IP:RISC-V / 片外 DRAM / 控制 crossbar / 数据 crossbar —— 顶层 acc_<N>op_top
        #   就这 4 类各一个(单 CPU 配 CSR、单片外 DRAM、双 crossbar)。其余 IP(resizer/arb/宽路件)可多个。
        SINGLETON = (RiscvSocNode, DramNode, CtrlXbarNode, DataXbarNode)
        if cls in SINGLETON:
            exist = [n for n in self.graph.all_nodes() if type(n).__name__ == cls.__name__]
            if exist:
                # Vivado 风格引导:不是"禁止",是"已有一个,选中它即可"——并帮用户选中已有的那个。
                try:
                    self._select_only(exist[0])
                    self.graph.center_on([exist[0]])
                except Exception: pass   # 选不中 / 居不了中:提示照发(下一行)
                self.statusBar().showMessage(
                    T('「%s」顶层只需 1 个(已帮你选中现有的)。顶层 = 单 RISC-V + 单 DRAM + 双 crossbar;resizer/arb 等可多个。') % T(cls.NODE_NAME), 8000)
                return
        # 算子节点:每种算子也只能一个。当前架构 OP_LIBRARY 里实例名(u_conv)、
        # mem idx(Conv 用 mem0/1)都写死,同种算子放 2 个会实例名撞车、抢同片 SRAM,
        # 生成的 RTL 编译失败。(导出本就按 op_key 去重忽略重复,这里直接挡住、不误导。)
        op_key = getattr(cls, "op_key", "")
        if op_key:
            on_canvas = {getattr(n, "op_key", "") for n in self.graph.all_nodes()}
            if op_key in on_canvas:
                QtWidgets.QMessageBox.information(
                    self, T("算子已存在"),
                    T('「%s」已在画布上,每种算子只能一个。\n'
                      '\n'
                      '当前架构每种算子的实例名/私有 SRAM 口是固定的,同种放 2 个会冲突。\n'
                      '需要并行多个同种算子(如 2 个 Conv)需先扩展 gen_acc_top 的算子库\n'
                      '(区分实例名 + 错开 mem 口 + 各占独立控制窗口)。') % T(cls.NODE_NAME))
                return
            # 互斥算子:如 ConvInt8 与 Conv 抢同一片 mem0/mem1 + 同款 MCIF,不能共存
            conflicts = [c for c in getattr(cls, "conflict_keys", []) if c in on_canvas]
            if conflicts:
                QtWidgets.QMessageBox.information(
                    self, T("算子互斥"),
                    T('「%s」与画布上的 %s 互斥,不能同时存在。\n'
                      '\n'
                      '它们共享同一片私有 SRAM(mem0/mem1)和同款 MCIF,同时例化会抢资源、\n'
                      '生成的顶层编译失败。请先删掉冲突算子再添加。') % (T(cls.NODE_NAME), conflicts))
                return
        others = list(self.graph.all_nodes())
        node = self.graph.create_node(self._node_cls_path(cls))
        #   新节点放到当前视图中心附近的空处,并选中、居中显示它(不给位置时都落在 (0,0),叠在底座上)。
        try:
            self._place_new_node(node, others)
        except Exception:
            pass   # 放不到空处(取不到视图范围):节点留在库给的默认位置,可以手动拖开
        # 新加的若是算子 → crossbar 口补到至少够用(grow_only:不动用户手动多设的口)。
        if op_key:
            self._resync_xbar_ports(grow_only=True)
        self._refresh()

    def _place_new_node(self, node, others, gap=80):
        """把刚建的节点挪到视图中心附近、不与已有节点重叠的位置(往下找空,找不到就放到所有节点右边)。"""
        def rect(n):
            try:
                br = n.view.boundingRect(); x, y = n.pos()
                return x, y, br.width(), br.height()
            except Exception:
                x, y = n.pos(); return x, y, 400.0, 250.0
        rs = [rect(n) for n in others]
        _, _, w, h = rect(node)
        try:
            v = self.graph.viewer()
            c = v.mapToScene(v.viewport().rect().center())
            x, y = c.x() - w / 2, c.y() - h / 2
        except Exception:
            x, y = 0.0, 0.0

        def hit(x, y):
            return any(x < rx + rw + gap and rx < x + w + gap and y < ry + rh + gap and ry < y + h + gap
                       for rx, ry, rw, rh in rs)
        #   在视图中心周围按网格找离中心最近的空位(同样近时先右后下),连着加几个也散在中心附近。
        sx, sy = w + gap, h + gap
        cells = sorted(((i, j) for i in range(-6, 7) for j in range(-6, 7)),
                       key=lambda c: (abs(c[0]) + abs(c[1]), -c[0], -c[1]))
        for i, j in cells:
            if not hit(x + i * sx, y + j * sy):
                x, y = x + i * sx, y + j * sy
                break
        else:
            if rs:
                x = max(rx + rw for rx, _, rw, _ in rs) + gap * 2
                y = min(ry for _, ry, _, _ in rs)
        node.set_pos(x, y)
        self._select_only(node)
        try:
            self.graph.center_on([node])
        except Exception:
            pass   # 居中显示失败:节点已经放好并选中,只是视图没跟过去

    # 数据总线(crossbar/DRAM)固定位宽 = 128（= 16×8）。算子对外 = 16×Tout。
    BUS_DW = 128

    @staticmethod
    def _premise_min_dram(op_keys, tout_map, tin_map):
        try:
            import premise_check
            return premise_check.min_dram_dw(list(op_keys), op_tout={k: int(tout_map.get(k, 8)) for k in op_keys},
                                             op_tin=dict(tin_map or {}))
        except Exception as e:     # 登记表读不出来时退回老的缺省,导出时还会再查一遍
            report_problem(T("按定理前提算 DRAM_DW 失败,用缺省 %s") % DEFAULT_DRAM_DW, e)
            return DEFAULT_DRAM_DW

    def _load_example(self, op_keys, with_resizer=False, tout_map=None, dram_dw=None, tin_map=None):
        """清画布 → 放完整数据通路,忠实反映 RTL(平铺顶层 aivado_acc_flat + biriscv_soc):
        平铺:加速器顶层是单层 aivado_acc_flat.v
          (crossbar/算子/resizer/mmio/CSR-intercept/IRQ 全平铺同级);画布每块=平铺顶层里一个平级模块。

          控制面: RISC-V → 控制 crossbar(1toN) → 各算子 S_AXI
          数据面(公共段): 各算子 M_AXI → per-op resizer(u_rsz_k,每算子1个,仲裁前)
                  → 数据 crossbar(Nto1) → 仲裁后 resizer(u_rsz_out,仲裁后,收到 128)
          (以上件全在 aivado_acc_flat 内,同级)

        ★末级随 DRAM_DW(顶层参数,biriscv_soc #(.DRAM_DW)→soc→aivado_acc_flat #(.DMA_DW(DRAM_DW))):
          架构统一:不管 DRAM_DW 多少都走【宽路】(DRAM_DW==32 也一样,没有单独的 32b 路径)。
              仲裁后 resizer u_rsz_out → u_dma_wide(128→DRAM_DW,=32 降/=128 直通/>128 升)→ 加速器 DMA 引出 SoC ┐
              CPU 取指/访存/boot → axi4_arb(3→1,32b:jtag/I$/D$)→ u_cpu_upsizer(32→DRAM_DW,=32 时直通)┤
                                                              → axi_arb_wide(2→1,in0=CPU升宽 in1=加速器DMA)
              → 片外 DRAM(DRAM_DW)。加速器恒旁路 32b axi4_arb,直走宽路(DRAM_DW=32 时各 resizer 降/直通,逐位等价)。

        ★与生成器逐一对应:gen_acc_top 对每个算子都例化 axi_width_resizer(S_DW=op_dw 随该算子
          Tout,M_DW=BUS_DW=128);S_DW==128 时它内部直通(零回归),S_DW==256(Tout16)时下采。
        with_resizer 参数保留兼容(现忽略:per-op resizer 总是画,直通与否由 S_DW 标注)。
        tout_map={op_key:Tout} 预置该算子节点的阵列 Tout 档(演示 per-op 混合档)。
        dram_dw=None → 用 DEFAULT_DRAM_DW(32)。架构统一:不管 DRAM_DW 多少都建宽路尾链
        (加速器旁路 32b arb,独立宽 DMA + WideArb 2→1 → DRAM),与 RTL 一致。"""
        self._example_args = (list(op_keys), with_resizer, dict(tout_map) if tout_map else None, dram_dw,
                              dict(tin_map) if tin_map else None)
        self._leave_subview_state()                           # 重铺的永远是主画布
        self._dse_bind = None             # 新画布;「DSE → 画布」在铺完之后自己再绑上
        self._begin_canvas_build()
        tout_map = tout_map or {}
        tin_map = tin_map or {}
        #   顶层 DRAM_DW:没指定时取满足定理前提「读口不窄于算子口的一半」的最窄一档(models/premise_check.min_dram_dw;
        #     原来一律 32:默认画布的 conv / matrix / elem 是 128 位口,128 拍的突发降到 32 位要 512 拍,超过 AXI 的 256 拍,
        #     Lean 的 rzd_len_128_to_32 就是这个反例),各算子 Tout 按 tout_map(没给的是 8)
        ddw = int(dram_dw) if dram_dw else self._premise_min_dram(op_keys, tout_map, tin_map)
        wide = True                                          # 恒走宽路(加速器恒独立 + 2→1)
        self._clear_canvas()
        self._validating = False   # 程序化种子连线本就合法,临时关校验(末尾恢复)
        try:
            riscv = self.graph.create_node(self._node_cls_path(RiscvSocNode))
            ctrl  = self.graph.create_node(self._node_cls_path(CtrlXbarNode))
            data  = self.graph.create_node(self._node_cls_path(DataXbarNode))
            wrsz  = self.graph.create_node(self._node_cls_path(WrapperResizerNode))   # u_rsz_out(仲裁后,→128)
            arb   = self.graph.create_node(self._node_cls_path(SocArbNode))           # axi4_arb 4→1 32b
            dram  = self.graph.create_node(self._node_cls_path(DramNode))
            asram = self.graph.create_node(self._node_cls_path(AccSramNode))          # u_acc_mmio 片上 scratchpad
            try: dram.set_property("dram_dw", str(ddw))   # 把 DRAM_DW 档写到 DRAM 节点(下拉同步)
            except Exception as e: report_problem(T("DRAM 节点的 DRAM_DW 没能设成 %s") % ddw, e)
            # 控制面:配置流(32b) → 控制 crossbar
            self._safe_link(riscv, 0, ctrl, 0)
            # CPU 取指(cpu_i)+ 访存(cpu_d)→ axi4_arb(4→1,32b)。两条路进各自独立 inport
            #   (与 RTL inport 映射一致:inport1=cpu_d 访存 · inport2=cpu_i 取指 · inport0=外部留空)。
            self._safe_link(riscv, 1, arb, 2)           # 取指 cpu_i → arb inport2
            self._safe_link(riscv, 2, arb, 1)           # 访存 cpu_d → arb inport1
            self._safe_link(riscv, 3, arb, 0)           # JTAG 调试 dbg → arb inport0(原悬空,现补上)
            self._safe_link(riscv, 4, asram, 0)         # 加速器 SRAM MMIO(tap output7)→ u_acc_mmio 片上 scratchpad
            # 公共数据段:数据 crossbar → wrapper resizer(收到 128)
            self._safe_link(data, 0, wrsz, 0)
            # 统一宽路(不分档):加速器恒独立旁路 32b arb,CPU 三路过 arb→升宽器→2→1宽arb→DRAM。
            #   ddw=32 时升宽器/末级=直通/128→32 下采,逐位等价老 32b 路(已验 POOL/conv/mvm/softmax/MNIST)。
            dmaw  = self.graph.create_node(self._node_cls_path(DmaWideNode))      # u_dma_wide 128→DRAM_DW
            rdsp  = self.graph.create_node(self._node_cls_path(RdSplitNode))      # u_acc_rd_split 读突发 4KB 拆分
            upsz  = self.graph.create_node(self._node_cls_path(CpuUpsizerNode))   # u_cpu_upsizer 32→DRAM_DW
            warb  = self.graph.create_node(self._node_cls_path(WideArbNode))      # axi_arb_wide 2→1 DRAM_DW
            for nd in (dmaw, upsz):
                try: nd.set_property("m_dw", str(ddw))
                except Exception as e: report_problem(T("%s 的 M_DW 没能设成 %s") % (self._node_label(nd), ddw), e)
            try: rdsp.set_property("dram_dw", str(ddw))
            except Exception as e: report_problem(T("%s 的位宽没能设成 %s") % (self._node_label(rdsp), ddw), e)
            try: warb.set_property("dram_dw", str(ddw))
            except Exception as e: report_problem(T("%s 的位宽没能设成 %s") % (self._node_label(warb), ddw), e)
            # 加速器宽路:wrapper resizer(128) → u_dma_wide(128→DRAM_DW) → 读4KB拆分器 → 宽 arb in1
            self._safe_link(wrsz, 0, dmaw, 0)
            self._safe_link(dmaw, 0, rdsp, 0)       # 加速器宽 DMA 读口(DRAM_DW) → u_acc_rd_split
            self._safe_link(rdsp, 0, warb, 1)       # 拆分器(DRAM_DW) → axi_arb_wide in1
            # CPU 三路:axi4_arb(3→1, 32b 合流) → u_cpu_upsizer(32→DRAM_DW) → 宽 arb in0
            self._safe_link(arb, 0, upsz, 0)        # CPU 32b 合并流 → 升宽器
            self._safe_link(upsz, 0, warb, 0)       # CPU 升宽(DRAM_DW) → axi_arb_wide in0
            self._safe_link(warb, 0, dram, 0)       # 宽 arb 合流(DRAM_DW) → 宽 DRAM
            tail = (wrsz, dmaw, rdsp, arb, upsz, warb)

            by_key = {getattr(c, "op_key", ""): c for c in self.op_classes}
            # 先建好所有算子节点(才知道 N),再把两个 crossbar 真撑成 N 个独立口,逐一对接。
            valid_keys = [k for k in op_keys if k in by_key]
            Nops = max(1, len(valid_keys))
            # crossbar 端口按算子数 N 真撑开:控制 xbar 出 N 个 S_AXI[i]、数据 xbar 进 N 个 M_AXI[i]。
            #   每个算子连自己专属的口(win i),而不是 N 根线全堆一个 multi 口。
            try: ctrl.set_fanout(Nops)
            except Exception as e: report_problem(T("控制 crossbar 没能撑成 %d 个口") % Nops, e)
            try: data.set_fanin(Nops)
            except Exception as e: report_problem(T("数据 crossbar 没能撑成 %d 个口") % Nops, e)
            op_nodes = []
            rsz_for = {}     # op_node -> 它的 per-op resizer 节点(每算子都有,与生成器一致)
            max_op_dw = self.BUS_DW
            for i, k in enumerate(valid_keys):
                    n = self.graph.create_node(self._node_cls_path(by_key[k]))
                    op_nodes.append(n)
                    # 预置 per-op Tout 档(仅 tout_configurable 的算子有此属性)
                    if k in tout_map and getattr(type(n), "tout_configurable", False):
                        try: n.set_property("tout", str(int(tout_map[k])))
                        except Exception as e: report_problem(T("算子 %s 的 Tout 没能设成 %s(画布上还是默认值)") % (k, tout_map[k]), e)
                    # 预置 per-op base_Tin(DSE 选的 Tin;仅 tin_configurable 的 conv/convint8 有)。
                    #   Tin 也要摆:留节点默认 16 的话 resnet20 会成 Tout=32 / Tin=16(违反 Tout ≤ Tin),vgg16 丢了 Tin=64。
                    if k in tin_map and getattr(type(n), "tin_configurable", False):
                        try: n.set_property("base_tin", str(int(tin_map[k])))
                        except Exception as e: report_problem(T("算子 %s 的 base_Tin 没能设成 %s(画布上还是默认值)") % (k, tin_map[k]), e)
                    try: n.refresh_config_summary()
                    except Exception: pass   # 摘要没刷新;只是显示
                    self._safe_link(ctrl, i, n, 0)   # 控制 crossbar 的第 i 个 S_AXI 口 → 算子 S_AXI(win i)
                    # 算子对外天然位宽(16×Tout)。每算子都接一个 per-op resizer(与生成器一致)。
                    try: op_dw = int(n.axi_data_width())
                    except Exception: op_dw = self.BUS_DW
                    max_op_dw = max(max_op_dw, op_dw)
                    rz = self.graph.create_node(self._node_cls_path(AxiResizerNode))
                    try:
                        rz.set_property("s_dw", str(op_dw))
                        # 标注三态:等宽直通 / 窄→宽上采(INT8 路) / 宽→窄下采(纯展示,导出由生成器按 op_dw 决定)
                        if op_dw == self.BUS_DW:
                            tag = T("直通(passthrough,零回归)")
                        elif op_dw < self.BUS_DW:
                            tag = T("上采 g_up %d→128(INT8 路省带宽)") % op_dw
                        else:
                            tag = T("下采 %d→128") % op_dw
                        rz.set_property("_info", T("每算子一个(仲裁前)。本算子 S_DW=%d → 128:%s。") % (op_dw, tag))
                        rz.refresh_port_labels()     # 把 resizer 输入口 [S_DWb] 标注更新为实际位宽
                    except Exception as e:
                        report_problem(T("示例里的位宽转换器没能设好输入位宽(画布上还是默认值)。"), e)
                    rsz_for[n] = rz
                    self._safe_link(n, 0, rz, 0)      # 算子 M_AXI → per-op resizer
                    self._safe_link(rz, 0, data, i)   # per-op resizer(128) → 数据 crossbar 的第 i 个 M_AXI 口
            # wrapper resizer 的 S_DW = ACC_DW = `AXI_DAT_WIDTH(=MAX_DAT_DW*全局Tout)。
            #   数据 crossbar 输出永远是总线宽 128(各 per-op resizer 已把每个算子收到 128),所以 wrapper
            #   resizer 输入也必须是 128(混合档=per-op 覆盖时全局档被压到 8 → ACC_DW=128,直通)。
            #   原误设 256 → 与 data crossbar 输出(128)不匹配 → 被位宽校验断开。固定 128。
            try:
                wrsz.set_property("s_dw", str(self.BUS_DW))   # =128
            except Exception as e:
                report_problem(T("示例里的位宽转换器没能设好输入位宽(画布上还是默认值)。"), e)
            # 把 crossbar 的实际"几进几出"写到节点上(N=算子数,与生成器 N_SLV/N_MST 一致)。
            N = max(1, len(op_nodes))
            try:
                ctrl.set_property("_io", T("1 进 %d 出 (1→%d)  ★扇出上限=%d=算子数") % (N, N, N))
                data.set_property("_io", T("%d 进 1 出 (%d→1)  ★扇入上限=%d=算子数") % (N, N, N))
                # 接口摘要带真实扇出/扇入 N(crossbar 端口是 multi,端口数算1,故在此用 N 覆盖)。
                ctrl.set_property("_io_summary", T("1 in · %d out · 控制 32b (1→%d)") % (N, N))
                data.set_property("_io_summary", T("%d in · 1 out · 数据 128b (%d→1)") % (N, N))
            except Exception:
                pass   # crossbar 上「几进几出」的说明没写上;只是节点上的说明文字
            self._layout(riscv, ctrl, data, dram, op_nodes, rsz_for, tail=tail, asram=asram)
            # 打开示例后自动碰撞消解:保证每块外扩区无别的块(不用手点整理布局)。
            try: self._resolve_overlaps(list(self.graph.all_nodes()))
            except Exception: pass   # 推不开就保持 _layout 排的位置(它本身已经留了间距)
        except Exception as e:
            self.statusBar().showMessage(T("加载示例出错: {e}").format(e=e))
        finally:
            self._validating = True   # 恢复:用户手动连线时校验生效
        # 所有节点建好后统一刷黑字(node_created 里的早设会被库默认白字覆盖,这里空闲时兜底)。
        QtCore.QTimer.singleShot(0, self._polish_after_load)
        self._refresh()
        self._after_canvas_load()
        self._mark_clean()          # 刚铺好的画布 = 干净;调用方觉得它算改动的,自己置 _touched

    def _leave_subview_state(self):
        """回到「当前是主画布」的状态(只改状态和按钮,不动画布内容)。"""
        self._subview_op = None
        self._saved_session = None
        for act, on in ((getattr(self, "_zout_act", None), False),
                        (getattr(self, "_xin_act", None), True)):
            if act is not None:
                act.setEnabled(on)

    def _open_example(self, op_keys, with_resizer=False, tout_map=None, dram_dw=None):
        """「打开示例」菜单项:先问未保存的修改,再铺示例。"""
        if not self._confirm_discard():
            return
        self._load_example(op_keys, with_resizer, tout_map, dram_dw)
        self._project_path = None
        self._update_title()

    def _new_blank(self):
        """从 0 自由搭建(Vivado Block Design 风格)。清空画布,只放两个工程固定底座
        (RISC-V SoC + 片外 DRAM,顶层永远单例),其余 IP(crossbar/resizer/算子)由你
        从「添加 IP」自己拖、自己手动连线。crossbar 默认 1 个口,双击它可手动加减口。"""
        if not self._confirm_discard():
            return
        self._leave_subview_state()
        self._example_args = None
        self._project_path = None
        self._dse_bind = None
        self._clear_canvas()
        self._validating = False
        try:
            riscv = self.graph.create_node(self._node_cls_path(RiscvSocNode))
            dram  = self.graph.create_node(self._node_cls_path(DramNode))
            riscv.set_pos(0, 0)
            dram.set_pos(1400, 0)
        except Exception as e:
            self.statusBar().showMessage(T("建空白画布出错: {e}").format(e=e))
        finally:
            self._validating = True
        self._refresh()
        self._after_canvas_load()
        self._mark_clean()
        self._update_title()
        self.statusBar().showMessage(
            T("空白画布:已放 RISC-V + DRAM 底座。从「添加 IP」拖 crossbar/resizer/算子,"
            "手动连线;双击 crossbar 可手动加减端口。"), 9000)

    def _complete_standard_base(self, ask=True):
        """「补齐标准底座」:保留画布上的算子和它们的全部参数,把其余部分(控制 / 数据 crossbar、每个算子的位宽转换器、
        仲裁器、片上 SRAM、DRAM 端口)按标准结构重建并连好线。给从空白画布手搭的人用:不然放两个算子之后
        还要手加约 10 个基础设施节点、连十几根线,「检查 AXI 参数」才不报错。返回是否做了。"""
        if self._subview_op is not None:
            self.statusBar().showMessage(T("现在在算子内部架构图里(只读);先按 Z 返回主体工程。"), 8000)
            return False
        ops = self._ops_in_seq()
        if not ops:
            QtWidgets.QMessageBox.information(self, T("补齐标准底座"), T("画布上还没有算子。先从「添加 IP」放至少一个算子,再补齐底座。"))
            return False
        keep, keys = {}, []
        for n in ops:
            k = n.op_key
            if k in keep:
                continue                                    # 顶层每种算子一个;重复的那个按第一个的参数
            keys.append(k)
            keep[k] = {p: v for p, v in (n.model.custom_properties or {}).items() if not p.startswith("_")}
        if ask and QtWidgets.QApplication.platformName() not in _HEADLESS_PLATFORMS:
            r = QtWidgets.QMessageBox.question(
                self, T("补齐标准底座"),
                T("将保留 %d 个算子(%s)和它们的全部参数,并按标准结构重建其余部分:\n控制 / 数据 crossbar、每个算子的位宽转换器、仲裁器、片上 SRAM、DRAM 端口,全部连好线。\n\n画布上手工放的基础设施节点和手工连的线会被标准的替换,这一步不能用 Ctrl+Z 撤销。继续?")
                % (len(keys), ", ".join(keys)))
            if r != QtWidgets.QMessageBox.Yes:
                return False
        dram_dw = None
        for n in self.graph.all_nodes():
            if getattr(type(n), "is_boundary_port", False) and _node_has_prop(n, "dram_dw"):
                dram_dw = n.get_property("dram_dw")
        proj = self._project_path
        self._load_example(keys,
                           tout_map={k: v["tout"] for k, v in keep.items() if "tout" in v} or None,
                           dram_dw=dram_dw,
                           tin_map={k: v["base_tin"] for k, v in keep.items() if "base_tin" in v} or None)
        for n in self._ops_in_seq():
            for p, v in keep.get(n.op_key, {}).items():
                try:
                    if n.get_property(p) != v:
                        n.set_property(p, v, push_undo=False)
                except Exception as e:
                    report_problem(T("补齐底座后,算子 %s 的参数「%s」没能恢复成原来的值。") % (n.op_key, p), e)
            if hasattr(n, "refresh_config_summary"):
                try:
                    n.refresh_config_summary()
                except Exception:
                    pass   # 摘要没刷新;只是显示
        self._project_path = proj                       # 还是原来那份工程(如果有),只是内容变了
        self._example_args = None                       # 不再是「没动过的内置示例」
        self._refresh()
        self._touched = True                            # 这是用户要的修改:要提示保存
        self._update_title()
        self.statusBar().showMessage(
            T("✅ 已补齐标准底座:%d 个算子保留原参数,其余节点和连线按标准结构建好。可以点「检查 AXI 参数」确认。") % len(keys), 12000)
        return True

    def _safe_link(self, src, oidx, dst, iidx):
        try:
            src.set_output(oidx, dst.input(iidx))
        except Exception as e:
            #   线没连上 = 画布和它该表示的 SoC 不一样了,要报出来。
            report_problem(T("有一根线没连上:%s 的第 %d 个输出 → %s 的第 %d 个输入")
                           % (self._node_label(src), oidx, self._node_label(dst), iidx), e)

    def _on_problem(self, what, detail):
        """acc_common.report_problem 的显示端:状态栏一行,下方报告区留一段(状态栏的字几秒就没了)。"""
        msg = "⚠ " + what + ((" —— " + detail) if detail else "")
        self.statusBar().showMessage(msg, 12000)
        if not getattr(self, "_problem_header_shown", False):
            self._problem_header_shown = True
            self.report.appendPlainText("\n" + T("=== 没有做成的事(画布 / 导出可能和预期不一样)==="))
        self.report.appendPlainText(msg)

    # ============ 连接约束校验(位宽匹配 + crossbar 扇入扇出上限)============
    @staticmethod
    def _port_dw(port):
        """取某端口的 AXI 数据位宽(bit)。节点未定义 port_dw 则返回 None(=不校验位宽)。"""
        try:
            node = port.node()
            if hasattr(node, "port_dw"):
                return int(node.port_dw(port))
        except Exception:
            pass   # 这个节点没有位宽的概念或还没建完:返回 None,连线时不做位宽校验
        return None

    def _xbar_cap(self):
        """crossbar 的 N(扇入/扇出上限)= 画布上算子节点数,与生成器 N=len(ops) 同源。
        Nto1 的 N_MST、1toN 的 N_SLV 都 = 算子数:3 算子→3to1(最多3),5 算子→5to1(最多5)。"""
        return max(1, len(self._selected_ops()))

    def _on_port_disconnected(self, in_port, out_port):
        """用户操作里断开的连线(含「一口一线」的口被新连线顶掉的)→ 状态栏说一声,可 Ctrl+Z 找回。"""
        if not getattr(self, "_validating", True) or _UNDO_RUNNING[0]:
            return
        try:
            self.statusBar().showMessage(
                T("已断开:%s → %s(一个口只接一根线;要找回按 Ctrl+Z)")
                % (self._node_label(out_port.node()), self._node_label(in_port.node())), 8000)
        except Exception:
            pass   # 状态栏提示没发出去:不影响画布

    def _on_port_connected(self, in_port, out_port):
        """连线后校验,违规则回退(disconnect)+ 状态栏提示。signal=(IN 口, OUT 口)。
        三条约束:
          1) 位宽匹配:连线两端 AXI 数据宽必须相等(256 算子不能直连 128 总线口,要经 resizer)。
          2) Nto1(数据 crossbar)扇入 ≤ N(=算子数,动态):3to1 最多 3、5to1 最多 5…
          3) 1toN(控制 crossbar)扇出 ≤ N(=算子数,动态)。
        ★N 跟画布算子数走(与生成器 N=len(ops) 同源),不写死。"""
        if not getattr(self, "_validating", True):
            return   # _load_example 程序化连线本就合法,跳过
        reason = None
        cap = self._xbar_cap()      # = 当前算子数(= 生成器的 N)
        # --- 1) 位宽不匹配:【不拒绝】(全手调哲学),只警告,由「检查 AXI 参数」兜底 ---
        dw_in, dw_out = self._port_dw(in_port), self._port_dw(out_port)
        if dw_in is not None and dw_out is not None and dw_in != dw_out:
            self.statusBar().showMessage(
                T("⚠ 连线两端位宽不等(%db ↔ %db):连线保留,记得「🔧 检查 AXI 参数」核对或插 resizer") %
                (dw_out, dw_in), 6000)
        # --- 2) Nto1 扇入上限 = N(算子数)= crossbar 物理上限,仍拒绝 ---
        #   crossbar 每个口对应一个窗口 / 一个 master,一个口只接一根线(只比「连线数 > 算子数」会放过一个口上接两个算子)。
        if reason is None:
            in_node = in_port.node()
            if getattr(type(in_node), "is_data_xbar", False):
                if len(in_port.connected_ports()) > 1:
                    reason = T("%s 的「%s」已经接了一个 master,每个口只接一个(要多接请双击 crossbar 加口)") \
                             % (T(in_node.NODE_NAME), T(in_port.name()))
                elif len(in_port.connected_ports()) > cap:
                    reason = T("%s 是 %dto1:最多接 %d 个 master(=算子数,已满)") % (T(in_node.NODE_NAME), cap, cap)
        # --- 3) 1toN 扇出上限 = N(算子数)---
        if reason is None:
            out_node = out_port.node()
            if getattr(type(out_node), "is_ctrl_xbar", False):
                if len(out_port.connected_ports()) > 1:
                    reason = T("%s 的「%s」已经接了一个 slave,每个口只接一个(要多接请双击 crossbar 加口)") \
                             % (T(out_node.NODE_NAME), T(out_port.name()))
                elif len(out_port.connected_ports()) > cap:
                    reason = T("%s 是 1to%d:最多扇出 %d 个 slave(=算子数,已满)") % (T(out_node.NODE_NAME), cap, cap)
        if reason is not None:
            try:
                in_port.disconnect_from(out_port, push_undo=False, emit_signal=False)
            except Exception:
                pass   # 断不开(线已经不在了):拒绝的提示照发
            self.statusBar().showMessage(T("✗ 连接被拒:") + reason
                                         + " " + T("(拖动时原来的连线若被顶掉,按 Ctrl+Z 找回)"), 8000)

    # ===== 可配但受约束:改位宽下拉后重校验 + 限定合法值 =====
    _LEGAL_DW = (64, 128, 256, 512)   # 生成器/IP 支持的 AXI 数据位宽(2 的幂,字节对齐)

    _LEGAL_DRAM_DW = (32, 64, 128, 256)   # DRAM_DW / 宽 arb / 升宽器输出的合法档(含 32)

    def _on_node_property_changed(self, node, name, value):
        """用户改了 resizer 的 s_dw/m_dw、宽路节点的 m_dw/dram_dw、或数据 crossbar 的 data_dw 下拉 →
        (1)限定合法值;(2)重校验该节点所有连线,位宽不再匹配的连线断开 + 提示。
        '可配但受约束':能改,改成与相邻不匹配的不让连。
        ★dram_dw/data_dw 合法集含 32;s_dw/m_dw(resizer)是 64/128/256/512。"""
        # 外设 Keep 复选框(SPI/GPIO)勾选 → 实时增删 RISC-V 节点上的对外引脚端口(勾=引,不勾=屏蔽)。
        if name in ("periph_spi", "periph_gpio"):
            try:
                if hasattr(node, "sync_periph_ports"):
                    node.sync_periph_ports()
            except Exception as e:
                report_problem(T("外设端口没能跟上勾选的变化。"), e)
            return
        # 算子改 Tout / base_Tin → 刷新该算子的端口位宽 badge + 配置摘要,并把它后面那个 per-op resizer 的
        #   S_DW 跟着改(导出按算子位宽自动插 resizer,画布要和导出的一致)。
        #   之后再手调 resizer 的 S_DW 仍然可以,不匹配由「检查 AXI 参数」报出。
        if name in ("tout", "base_tin"):
            try:
                if hasattr(node, "refresh_config_summary"):
                    node.refresh_config_summary()   # 刷新本算子端口 [位宽] + 配置摘要
            except Exception:
                pass   # 摘要和端口标注没刷新;只是显示,导出按属性值
            return
        if name not in ("s_dw", "m_dw", "dram_dw", "data_dw"):
            return
        # data crossbar 改 data_dw → 只刷新接口摘要/位宽文本(端口名不动,否则破坏连接键),
        #   再走下面统一的位宽重校验(与相邻 resizer/算子不匹配的连线断开 + 提示)。
        if name == "data_dw":
            try:
                if getattr(type(node), "is_data_xbar", False):
                    from acc_nodes import refresh_io_summary
                    dw = int(value)
                    node.set_property("_axi", T("地址 32b / 画布标注 DATA_WIDTH=%db(导出的 RTL 按 ACC_DW,随 Tout 档)") % dw)
                    refresh_io_summary(node)
            except Exception:
                pass   # 节点上的说明没刷新;只是显示
        #   「宽路件」(DmaWide/CpuUpsizer,M_DW_VISIBLE=True)的 m_dw **就是** DRAM_DW
        #     (见 _WidthResizerBase.m_dw 的注释),合法档必须用 _LEGAL_DRAM_DW(含 32)。
        #     按 _LEGAL_DW(64/128/256/512)判的话,DRAM_DW=32(= DEFAULT_DRAM_DW,GUI 启动时
        #     自己铺的演示画布)会被报「位宽 32 不支持」;反过来 512 不是合法 DRAM_DW。
        dram_side = name in ("dram_dw", "data_dw") or (
            name == "m_dw" and getattr(type(node), "M_DW_VISIBLE", False))
        legal = self._LEGAL_DRAM_DW if dram_side else self._LEGAL_DW
        # (1) 合法值约束:必须是支持的位宽
        try:
            v = int(value)
            if v not in legal:
                self.statusBar().showMessage(
                    T("⚠ 位宽 %s 不支持(只支持 %s);IP 按最近合法值处理") %
                    (value, "/".join(map(str, legal))), 6000)
        except Exception:
            return   # 位宽不是数字:这里无从比较;「检查 AXI 参数」会把它报成错误
        # (2) 改位宽后【不自动断连】(全手调哲学):两端不匹配只【警告】,连线保留,
        #     由「🔧 检查 AXI 参数」统一报错兜底。用户可自由手调各口位宽,最后跑检查确认全匹配。
        try:
            mism = 0
            for p in list(node.input_ports()) + list(node.output_ports()):
                my = self._port_dw(p)
                for op in list(p.connected_ports()):
                    other = self._port_dw(op)
                    if my is not None and other is not None and my != other:
                        mism += 1
            if mism:
                self.statusBar().showMessage(
                    T("⚠ 改位宽后有 %d 处两端不匹配(连线保留);点「🔧 检查 AXI 参数」查看全部") % mism, 6000)
        except Exception:
            pass   # 这只是改位宽后的即时提示;位宽不匹配最终由「检查 AXI 参数」报

    def _selected_ops(self):
        """画布上所有带 op_key 的算子节点的 key(按画布节点创建顺序,去重保序)。
        「创建顺序」是每个算子节点的序号(第一次见到时按当时的顺序发),不用 all_nodes() 的顺序:
          NodeGraphQt 撤销删除时把节点重新插到**最后**,按 all_nodes() 的顺序取的话,
          删一个算子再 Ctrl+Z,画布一模一样,算子顺序却变了 → CSR 窗口重分、DSE 画布被判「已偏离」。
          序号是节点对象上的 Python 属性 `_aiv_seq`(撤销删除时回来的是同一个对象);
          **不做成节点属性** —— 做成属性的话 .quan 里多一个键,NodeGraphQt 打开时报「No property _seq」,
          老版本 GUI 也打不开新存的文件。存盘 / 切语言 / 进出子图时按序号排好节点顺序(_ordered_session)。"""
        ops = [getattr(n, "op_key", "") for n in self._ops_in_seq()]
        # 去重保序
        seen, uniq = set(), []
        for k in ops:
            if k not in seen:
                seen.add(k); uniq.append(k)
        return uniq

    def _ops_in_seq(self):
        """画布上的算子节点,按 `_aiv_seq` 排(第一次见到的节点按当时顺序发号)。"""
        nodes = [n for n in self.graph.all_nodes() if getattr(n, "op_key", "")]
        nxt = max((getattr(n, "_aiv_seq", -1) for n in nodes), default=-1) + 1
        for n in nodes:
            if getattr(n, "_aiv_seq", None) is None:
                n._aiv_seq = nxt
                nxt += 1
        return sorted(nodes, key=lambda n: n._aiv_seq)

    def _ordered_session(self):
        """serialize_session(),但算子节点在 nodes 里的先后按 `_aiv_seq` 排(其它节点原位不动),
        这样重新打开 / 切语言 / 从子图回来后,算子顺序(= CSR 窗口分配)和存的时候一样。"""
        sess = self.graph.serialize_session()
        try:
            nodes = sess.get("nodes", {})
            want = [n.id for n in self._ops_in_seq()]
            if set(want) <= set(nodes):
                it = iter(want)
                out = {}
                for nid, d in nodes.items():
                    k = next(it) if nid in want else nid
                    out[k] = nodes[k]
                if len(out) == len(nodes):
                    sess["nodes"] = out
        except Exception as e:
            report_problem(T("画布数据没能按算子次序整理(按原始次序处理)。"), e)
        return sess

    def _bus_dw(self):
        """画布上数据 crossbar(DataXbarNode)的 data_dw = SoC 统一总线宽 BUS_DW。
        无该节点(理论不会)→ 退回 self.BUS_DW(128)。导出时传给 export(bus_dw=)。"""
        for n in self.graph.all_nodes():
            if getattr(type(n), "is_data_xbar", False):
                try:
                    return int(n.data_dw())
                except Exception:
                    break
        return self.BUS_DW

    def _dram_dw(self):
        """画布上 DRAM 节点(DramNode)的 dram_dw = 片外 DRAM 数据宽。
        无该节点 → 退回 DEFAULT_DRAM_DW(32)。导出时传给 export(dram_dw=),
        使 GUI 选的 64/128/256 真生效(RTL 已全参数化,>32 自动走方案②宽路)。"""
        for n in self.graph.all_nodes():
            if getattr(type(n), "is_dram", False):
                try:
                    return int(n.dram_dw())
                except Exception:
                    break
        return DEFAULT_DRAM_DW

    def _rd_bits(self):
        """画布上 DRAM 节点的 rd_bits = 平台读通路位宽:256(一个 HP 口,今天交付的)或 512(两个 HP 口)。
        导出时传给 export(rd_bits=),512 时写平台宏(models/platform_rd.json)。无该节点 / 读不出 → 256。"""
        for n in self.graph.all_nodes():
            if getattr(type(n), "is_dram", False):
                try:
                    return int(n.get_property("rd_bits"))
                except Exception:
                    break
        return 256

    def _set_dram_prop(self, name, v):
        """给 DRAM 节点写一个隐藏属性(重建画布之后补回去用);老画布没有这个属性就算了。"""
        for n in self.graph.all_nodes():
            if getattr(type(n), "is_dram", False):
                try:
                    n.set_property(name, str(v))
                except Exception:
                    pass   # 老画布没有这个属性:导出按缺省
                return

    def _set_rd_bits(self, v):
        """把平台读通路位宽写回 DRAM 节点(DRAM_DW 改了要重建画布时,重建完再写一次,不然回到 256)。"""
        for n in self.graph.all_nodes():
            if getattr(type(n), "is_dram", False):
                try:
                    n.set_property("rd_bits", str(int(v)))
                except Exception:
                    pass   # 老画布没有这个属性:导出按 256
                return

    def _periph_cut(self):
        """画布上 biRISC-V SoC 节点(RiscvSocNode)取消勾选的可选外设 → DISABLE 宏列表。
        SPI/GPIO 未勾 = 裁掉,导出时 export(periph_cut=) 发 +define+DISABLE_SPI/DISABLE_GPIO。
        UART/QSPI/JTAG 必选,不受影响。无 SocNode 或无该方法 → 空(全保留)。"""
        for n in self.graph.all_nodes():
            fn = getattr(n, "disabled_periph_macros", None)
            if callable(fn):
                try:
                    return fn()
                except Exception:
                    break
        return []

    def _op_win_explicit(self):
        """收集画布上各算子节点显式指定的 CSR 窗口 {op_key: int}(「自动」不收)。"""
        m = {}
        for n in self.graph.all_nodes():
            k = getattr(n, "op_key", "")
            fn = getattr(n, "csr_win_choice", None)
            if k and callable(fn):
                v = fn()
                if v is not None:
                    m[k] = v
        return m

    def _win_assignment(self, keys=None, warn=True):
        """当前画布的 CSR 窗口最终分配 {op_key: win}(显式优先,其余按顺序填最小空闲窗口;
        与生成器/导出用同一个 assign_ctrl_windows)。非法(重复/越界)→ 弹窗(warn)并返回 None。"""
        keys = keys if keys is not None else self._selected_ops()
        try:
            return assign_ctrl_windows(keys, self._op_win_explicit())
        except ValueError as e:
            if warn:
                QtWidgets.QMessageBox.warning(self, T("CSR 窗口配置非法"), str(e))
            return None

    def _op_options(self):
        """收集各算子节点上的可勾选属性,传给导出。返回 {op_key: {...}}:
          - convint8: {"res": bool}(ResAdd)
          - matrix/elem: {"disable": [DISABLE_宏...]}(取消勾选的子功能)"""
        opts = {}
        #   读不到的选项记在 self._op_opt_problems 里,_export_params 看到这里非空就不导出
        #   (当成没设的话,导出会不声不响地按默认值走)。
        self._op_opt_problems = bad = []
        for n in self.graph.all_nodes():
            k = getattr(n, "op_key", "")
            if not k:
                continue
            d = {}
            # 残差只属于真有 res_add 属性的算子(ConvInt8);别的算子不收(否则误带 res=False)。
            if _node_has_prop(n, "res_add"):
                try: d["res"] = bool(n.get_property("res_add"))
                except Exception as e: bad.append(T("算子 %s 的「%s」读不出来(%s)") % (k, "res_add", e))
            # 可裁子功能:取消勾选 → 收集其 DISABLE 宏
            for prop, label, macro, blk in getattr(type(n), "subfuncs", []):
                try:
                    if not bool(n.get_property(prop)):
                        d.setdefault("disable", []).append(macro)
                except Exception as e:
                    bad.append(T("算子 %s 的「%s」读不出来(%s)") % (k, prop, e))
            # 加法型子功能(enable_subfuncs):【勾选】才发宏,与上面的 DISABLE_* 相反。
            #   用于 ELEM_VLA 这种"默认不开、开了才多出 mode"的特性。
            #   不放进 subfuncs 是因为那套的语义写死了"取消勾选→发宏"。
            for prop, label, macro in getattr(type(n), "enable_subfuncs", []):
                try:
                    if bool(n.get_property(prop)):
                        d.setdefault("disable", []).append(macro)   # 该列表实为"附加宏"
                except Exception as e:
                    bad.append(T("算子 %s 的「%s」读不出来(%s)") % (k, prop, e))
            # 每算子独立 Tout(可配的算子才有):传给生成器例化各自 <OP>_TOUT
            if getattr(type(n), "tout_configurable", False):
                try:
                    d["tout"] = int(n.get_property("tout"))
                except Exception as e:
                    bad.append(T("算子 %s 的「%s」读不出来(%s)") % (k, "tout", e))
            # 每算子独立 base_Tin(仅 conv/convint8 有真旋钮):传给生成器例化各自 <OP>_TIN
            if getattr(type(n), "tin_configurable", False):
                try:
                    d["base_tin"] = int(n.get_property("base_tin"))
                except Exception as e:
                    bad.append(T("算子 %s 的「%s」读不出来(%s)") % (k, "base_tin", e))
            # 每算子独立片上缓存(按 cache_spec):只收"非默认"的项 → 传给生成器 --buf(默认=零回归)。
            if getattr(type(n), "cache_spec", None):
                try:
                    cur = n.cache_values(); dfl = n.cache_defaults()
                    for gk, v in cur.items():
                        if int(v) != int(dfl.get(gk, v)):
                            d[gk] = int(v)
                except Exception as e:
                    bad.append(T("算子 %s 的片上缓存档位读不出来(%s)") % (k, e))
            # 池化方式(POOL 节点 max/min/avg)→ driver 编译宏 -DPOOL_METHOD(0=min/1=max/2=avg)。
            #   只在非默认(非 max)时收。
            if _node_has_prop(n, "pool_method"):
                try:
                    pm = str(n.get_property("pool_method"))
                    if pm != "max":          # max=默认(1),不收=零回归;min/avg 才传
                        d["pool_method"] = pm
                except Exception as e:
                    bad.append(T("算子 %s 的「%s」读不出来(%s)") % (k, "pool_method", e))
            if d:
                opts[k] = d
        return opts

    def _preview_text(self):
        keys = self._selected_ops()
        if not keys:
            return T("画布上还没有算子节点。从「添加 IP」放节点。")
        lines = [T("当前配置:{n} 个算子").format(n=len(keys)) + "\n"]
        wins = self._win_assignment(keys, warn=False)
        if wins is None:
            lines.append(T("  ⚠ CSR 窗口配置非法(重复/越界)——双击算子改「CSR 窗口」,或点「检查 AXI 参数」看详情"))
            wins = {k: i for i, k in enumerate(keys)}
        explicit = self._op_win_explicit()
        #   一个窗口一行:算子组(matrix / elem)和融合壳(convdw)每个成员各占一个窗口
        rows = window_table(wins)
        for win, k, name in rows:
            base = 0x96000000 + win * 0x40000
            mark = T("(显式)") if k in explicit else ""
            label = k if name == k else "%s.%s" % (k, name)
            lines.append(T("  窗口 {win}: {k}  CSR 基址 0x{base:08x}{mark}").format(win=win, k=f"{label:14s}", base=base, mark=mark))
        for g in window_gaps(wins):
            lines.append(T("  窗口 {g}: (空)      生成器补 AXI-Lite stub(写丢弃 / 读 0)").format(g=g))
        lines.append("")
        lines.append(T("crossbar 参数:控制 N_SLV = {nw}(最大窗口号 + 1)· 数据 N_MST = {n}(自动撑开)").format(
            nw=max(w for w, _k, _n in rows) + 1, n=len(keys)))
        lines.append(T("将生成模块:aivado_acc_flat({n} 算子平铺顶层)").format(n=len(keys)))
        return "\n".join(lines)

    def _resync_xbar_ports(self, grow_only=False):
        """按画布上当前算子数 N,调控制/数据 crossbar 端口数(1toN 的 S_AXI[i]、Nto1 的 M_AXI[i])。
        手动加/删算子后调用。grow_only=True(自由搭建模式,加算子时):只把口数补到【至少】N,
        不收缩用户手动多设的口(尊重 Vivado 风格手动加减口);False:精确设为 N。"""
        N = max(1, len(self._selected_ops()))
        for nd in self.graph.all_nodes():
            try:
                if getattr(type(nd), "is_ctrl_xbar", False):
                    target = max(N, len(nd.output_ports())) if grow_only else N
                    nd.set_fanout(target)
                    nd.set_property("_io", T("1 进 %d 出 (1→%d)") % (target, target))
                elif getattr(type(nd), "is_data_xbar", False):
                    target = max(N, len(nd.input_ports())) if grow_only else N
                    nd.set_fanin(target)
                    nd.set_property("_io", T("%d 进 1 出 (%d→1)") % (target, target))
            except Exception as e:
                report_problem(T("%s 的端口数没能跟上算子数 %d") % (self._node_label(nd), N), e)

    def _refresh(self):
        self.report.setPlainText(self._preview_text())
        self._show_node_info()      # 删掉 / 换掉选中的节点后,信息栏别还停在它身上
        # 按最终分配联动刷新各算子节点上的「控制窗口/CSR 基址」只读展示
        keys = self._selected_ops()
        wins = self._win_assignment(keys, warn=False) if keys else None
        if wins:
            for n in self.graph.all_nodes():
                k = getattr(n, "op_key", "")
                if k in wins and hasattr(n, "set_win_display"):
                    n.set_win_display(wins[k])

    def _rebuild_add_menu(self):
        """重建「添加算子」下拉(注册新算子后调用,让新节点立即可拖)。"""
        self._add_menu.clear()
        #   分两段:算子在前,互联 / 底座在后
        ops = [c for c in self.all_node_classes if getattr(c, "op_key", "")]
        infra = [c for c in self.all_node_classes if not getattr(c, "op_key", "")]
        for title, group in ((T("算子"), ops), (T("互联与底座"), infra)):
            if not group:
                continue
            self._add_menu.addSection(title)
            for cls in group:
                act = self._add_menu.addAction(T(cls.NODE_NAME))   # 节点名过 T() 翻译
                act.triggered.connect(lambda _=False, c=cls: self._add_node(c))
        self._add_menu.addSeparator()
        self._add_menu.addAction(T("📂 从 JSON 导入算子…")).triggered.connect(
            lambda _=False: self._import_ops_json())
        #   从空白画布手搭的人:放好算子之后,一步把其余的底座节点和连线补齐
        fix = self._add_menu.addAction(T("🧩 补齐标准底座…"))
        fix.setToolTip(T("保留画布上的算子和它们的参数,把控制 / 数据 crossbar、各级位宽转换器、仲裁器、片上 SRAM、DRAM 端口按标准结构补齐并连好线"))
        fix.triggered.connect(lambda _=False: self._complete_standard_base())
        self._add_menu.setToolTipsVisible(True)

    # ----------------------------------------------------------- 算子内部架构子画布
    def _on_node_dclick(self, n):
        """双击:算子→配置对话框(Tout/子功能);AXI 接口节点(resizer/crossbar/arb)→
        AXI 配置对话框(调参数,受生成器约束);其它→属性面板。
        ★看算子内部子图改用快捷键:选中算子后 X 进、Z 退。"""
        op_key = getattr(n, "op_key", "")
        if op_key and self._subview_op is None:
            self._open_node_config(n)
        elif self._is_axi_iface(n):
            self._open_axi_config(n)
        else:
            self.props.show()
            self.props.add_node(n)

    def _show_node_info(self):
        """下栏左边:选中节点的信息(节点上那些只读说明行 + 连线数 + 怎么配置)。"""
        box = getattr(self, "_node_info", None)
        if box is None:
            return
        try:
            sel = self.graph.selected_nodes()
        except Exception:
            sel = []
        if len(sel) != 1:
            box.setHtml("" if not sel else T("选中了 %d 个节点") % len(sel))
            return
        n = sel[0]
        if getattr(n, "op_key", "") or self._is_axi_iface(n):
            self.props.hide()      # 这类节点在配置框里改,属性面板只会是空的
        import html as _h
        rows = []
        try:
            for name, wdg in n.view.widgets.items():
                if not name.startswith("_"):
                    continue
                try:
                    lab, val = wdg.get_label(), wdg.get_value()
                except Exception:
                    continue   # 这个控件取不到标签或值:信息栏里跳过它
                if val not in (None, ""):
                    rows.append("<tr><td style='color:#666;padding-right:8px'>%s</td><td>%s</td></tr>"
                                % (_h.escape(str(lab)), _h.escape(str(val))))
        except Exception:
            pass   # 信息栏里少这一段;只是显示
        try:
            nin = sum(1 for p in n.input_ports() if p.connected_ports())
            nout = sum(1 for p in n.output_ports() if p.connected_ports())
            rows.append("<tr><td style='color:#666;padding-right:8px'>%s</td><td>%s</td></tr>"
                        % (_h.escape(T("连线")), _h.escape(T("输入 %d / %d 已接,输出 %d / %d 已接")
                                                          % (nin, len(n.input_ports()), nout, len(n.output_ports())))))
        except Exception:
            pass   # 信息栏里少「连线」这一行;只是显示
        op_key = getattr(n, "op_key", "")
        if op_key and self._subview_op is None:
            hint = T("双击打开配置框(Tout / base_Tin / 缓存 / 子功能 / CSR 窗口);X 看内部架构。")
        elif self._is_axi_iface(n):
            hint = T("双击打开 AXI 接口配置框。")
        else:
            hint = T("可调项在下面的属性面板里。")
        box.setHtml("<b>%s</b>%s<table>%s</table><p style='color:#666'>%s</p>"
                    % (_h.escape(T(getattr(type(n), "NODE_NAME", n.name()))),
                       (" <span style='color:#666'>(%s)</span>" % _h.escape(op_key)) if op_key else "",
                       "".join(rows), _h.escape(hint)))

    @staticmethod
    def _is_axi_iface(n):
        """是否 AXI 通讯接口节点(双击可调参数)。含方案② 宽路节点(CPU 升宽器 / 宽 arb / 加速器宽末级)。"""
        t = type(n)
        return any(getattr(t, a, False) for a in
                   ("is_axi_resizer", "is_data_xbar", "is_ctrl_xbar", "is_soc_arb",
                    "is_cpu_upsizer", "is_wide_arb", "is_dma_wide", "is_dram"))

    @staticmethod
    def _node_label(n):
        """给用户看的节点名:画布上显示的那个(已翻译;同类多个时带序号,如 resizer 1/2/3)。"""
        try:
            return str(n.view.name)
        except Exception:
            return T(getattr(n, "NODE_NAME", type(n).__name__))

    def _enter_subview(self, op_key, src_node=None):
        """进入某算子的内部架构子画布:存主画布 → 清空 → 画内部子模块节点图。
        取消勾选的可裁子功能(src_node 的 subfuncs)→ 子图里不画对应块。"""
        spec = acc_nodes.OP_INTERNALS[op_key]
        # 算出要省略的内部块 id(对应被取消勾选的子功能)
        omit = set()
        if src_node is not None:
            for prop, label, macro, blk in getattr(type(src_node), "subfuncs", []):
                try:
                    if not bool(src_node.get_property(prop)):
                        omit.add(blk)
                except Exception:
                    pass   # 这个子功能的勾选读不出:当作勾着,内部架构图里照常画出这一块
        # 1) 存当前主画布,便于「返回」时还原
        try:
            _had_undo = self.graph.undo_stack().count() > 0      # 进子图会清撤销栈:之后说一声
        except Exception:
            _had_undo = False
        try:
            self._saved_session = self._ordered_session()
        except Exception:
            self._saved_session = None
        # 2) 动态生成 + 注册该算子的内部节点类(只注册一次)
        cls_map = acc_nodes.internal_node_classes_for(op_key)
        for blk_id, cls in cls_map.items():
            path = f"{cls.__identifier__}.{cls.__name__}"
            if path not in self._internal_registered:
                try:
                    self.graph.register_node(cls); self._internal_registered.add(path)
                except Exception as e:
                    report_problem(T("算子内部架构图的一种模块没能注册(图里会缺这一块)。"), e)
        # 3) 清画布,放内部节点 + 连线(竖向链式布局)
        self._clear_canvas()
        # 过滤掉被裁的子功能块(omit)+ 牵连它的边
        blocks = [b for b in spec["blocks"] if b[0] not in omit]
        edges  = [(a, c) for (a, c) in spec["edges"] if a not in omit and c not in omit]
        made = {}
        for b in blocks:
            cls = cls_map[b[0]]
            made[b[0]] = self.graph.create_node(f"{cls.__identifier__}.{cls.__name__}")
        # 连线
        for (a, c) in edges:
            try: made[a].set_output(0, made[c].input(0))
            except Exception as e: report_problem(T("算子内部架构图里有连线没画上(图不完整)。"), e)
        # 分层布局:按数据流深度(从源到该块的最长路径)分层;左→右,同层纵向居中。
        self._layout_internal({"blocks": blocks, "edges": edges}, made)
        # 4) 切到子画布状态:进子图 → Z(返回)可用、X(钻入)灰
        self._subview_op = op_key
        self._zout_act.setEnabled(True)
        self._xin_act.setEnabled(False)
        self.report.setPlainText(
            T("【内部架构】%s\n\n"
              "每个块 = 一个 RTL 子模块,左→右是数据通路。\n"
              "按 Z(或点工具栏「返回主体 (Z)」)回到算子组装画布。") % T(spec['title']))
        #   进出子图要整张换画布,撤销栈里的命令都指向旧节点、留着会崩,所以清掉 —— 在状态栏说清楚,免得回来按 Ctrl+Z 没反应
        self.statusBar().showMessage(T('内部架构:%s — 按 Z 返回主体工程') % op_key
                                     + ((" " + T("(进入内部视图后,之前的操作不能再撤销)")) if _had_undo else ""), 10000)
        # 居中适配视图(让整张图刚好显示)
        self._fit_all()        # 不走 select_all/clear_selection(会往撤销栈压引用子图节点的宏)

    def _exit_subview(self):
        """从内部架构子画布返回主体工程(还原之前存的主画布)。"""
        if self._subview_op is None:
            return
        self._subview_op = None
        # 回主画布 → X(钻入)可用、Z(返回)灰
        self._zout_act.setEnabled(False)
        self._xin_act.setEnabled(True)
        self._clear_canvas()
        saved, self._saved_session = self._saved_session, None
        if saved is not None:
            try:
                self._validating = False        # 还原的连线本就合法,不必逐条过校验
                self.graph.deserialize_session(saved)
            except Exception:
                self._load_example(list(DEFAULT_EXAMPLE_KEYS))
            finally:
                self._validating = True
        else:
            self._load_example(list(DEFAULT_EXAMPLE_KEYS))
        self._refresh()
        self._after_canvas_load()
        #   主画布是从进子图时存的那份还原的:端口名按中文键重建、说明文字是存的时候的语言 —— 和打开工程一样,铺回来之后换成当前语言。
        QtCore.QTimer.singleShot(0, self._retranslate_canvas)
        self.statusBar().showMessage(T("已返回主体工程。"))


def _center_on_screen(win):
    try:
        screen = QtWidgets.QApplication.primaryScreen()
        geo = screen.availableGeometry()
        fg = win.frameGeometry()
        fg.moveCenter(geo.center())
        win.move(fg.topLeft())
    except Exception:
        pass   # 窗口没能居中:留在系统给的位置,不影响使用


def create_app_and_window():
    """建 Qt 应用和主窗口并显示出来,返回 (app, win),不进事件循环。
    main() 用它;命令行交互模式(scripts/aivado_shell.py 的 start_gui)也用它 —— 那边自己跑事件循环,好让提示符和界面同时可用。"""
    if not os.path.exists(GEN):
        sys.exit(f"找不到 gen_acc_top.py: {GEN}")
    app = QtWidgets.QApplication.instance() or QtWidgets.QApplication(sys.argv[:1])
    app.setApplicationName("Aivado")
    app.setApplicationDisplayName("Aivado")
    app.setStyle("Fusion")                    # Fusion 基底最吃 QSS,深色一致
    app.setStyleSheet(_app_stylesheet())      # Vivado 深灰+青蓝全局主题
    #   记住上次选的界面语言。只在真启动 GUI 时读,自检脚本直接构造 MainWindow,不受本机设置影响。
    try:
        _lang = QtCore.QSettings("Aivado", "gui").value("lang", "")
        if _lang in ("en", "zh"):
            set_lang(_lang)
    except Exception:
        pass   # 读不到上次选的语言(设置不可用):用默认语言启动
    win = MainWindow()
    win.showMaximized()          # 画布要地方:默认最大化(双击标题栏 / 工具栏空白处可还原)
    win.raise_()
    win.activateWindow()
    return app, win


def main():
    #   写错的选项报出来(和别的子命令一样),Qt 自己的选项(-style、-platform …)照常放行。
    bad = [a for a in sys.argv[1:] if a.startswith("--") and a.split("=")[0] not in ("--lang",)]
    if bad:
        sys.stderr.write(T("gui 不认识这个选项:%s\n用法:python aivado.py gui      (没有别的选项;语言用 --lang en|zh 或界面右上角的下拉)") % " ".join(bad) + "\n")
        sys.exit(2)
    app, _win = create_app_and_window()
    sys.exit(app.exec())


if __name__ == "__main__":
    main()
