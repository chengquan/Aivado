#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""MainWindow 的一部分 —— 画布工程:未保存状态的判断与提示、.quan 的保存 / 另存 / 打开。

以 mixin 的形式并入 acc_app.MainWindow:方法通过 self 访问主窗口的画布、状态栏和其它方法。
"""
from __future__ import annotations

import json
import os

from PySide6 import QtCore, QtWidgets

from i18n import T
from acc_common import _HEADLESS_PLATFORMS, read_json_file, report_problem

#   已经删掉的节点属性:老工程文件里还有,原样铺回去 NodeGraphQt 会报「No property」、整个工程打不开 → 先丢掉。
#     mem_board(DRAM 节点的 ZCU102 板级内存 ps / pl):2026-12-09 随 PL DDR4 平台删了,板级内存只有纯 PS 一种。
RETIRED_NODE_PROPS = ("mem_board",)      # 已经删掉的属性


def drop_retired_props(session):
    """从序列化的画布里去掉 RETIRED_NODE_PROPS(就地改,返回去掉的个数)。"""
    n = 0
    for nd in ((session or {}).get("nodes") or {}).values():
        cu = nd.get("custom") if isinstance(nd, dict) else None
        for p in RETIRED_NODE_PROPS:
            if isinstance(cu, dict) and p in cu:
                del cu[p]
                n += 1
    return n


class ProjectMixin:
    """画布工程(混入 acc_app.MainWindow,不单独实例化)"""

    # ----------------------------------------------------------- 未保存状态
    #   判据是【画布指纹】,不是「有没有发生过编辑事件」:NodeGraphQt 的信号在程序化铺画布时
    #   也会发,靠信号记脏会让「刚打开、什么都没动」的画布一关就问要不要保存。
    def _canvas_fingerprint(self):
        """画布里【会被存进 .quan、且是用户决定的】那部分的指纹:节点类型 + 位置 + 参数 + 连线。

        故意不含:节点 id(每次反序列化都换新的,进出一次子图就全变)、选中态、颜色、显示名,
        以及下划线开头的属性(`_io` / `_info` / `_cfg` 这些是只读说明文字,跟着语言变)。
        """
        try:
            sess = (self._saved_session if self._subview_op is not None
                    else self.graph.serialize_session())
            if not sess:
                return json.dumps([[], []])            # 空画布(还没铺 / 子图里没有存下主画布):有它自己固定的指纹
            nodes = sess.get("nodes", {})

            def ident(nid):
                d = nodes.get(nid, {})
                x, y = (d.get("pos") or (0, 0))[:2]
                return (d.get("type_", ""), int(round(x)), int(round(y)))

            items = sorted(
                (ident(nid), json.dumps({k: v for k, v in (d.get("custom") or {}).items()
                                         if not k.startswith("_")}, sort_keys=True, default=str))
                for nid, d in nodes.items())
            conns = sorted((ident(c["out"][0]), c["out"][1], ident(c["in"][0]), c["in"][1])
                           for c in sess.get("connections", []))
            return json.dumps([items, conns], default=str)
        except Exception as e:
            return self._fingerprint_failed(e)

    def _fingerprint_failed(self, exc):
        """取不到画布指纹。不能返回 None:存的时候取不到、问的时候也取不到,None == None 就会被当成「没有修改」,
        关窗口 / 换示例时不问一声就把修改丢了。所以每次失败返回一个互不相等的值 —— 取不到期间一律算「有修改」
        (宁可多问一次要不要保存),并在状态栏和报告区说一次。"""
        self._fp_fail_seq = getattr(self, "_fp_fail_seq", 0) + 1
        if self._fp_fail_seq == 1:
            report_problem(T("判断画布有没有未保存的修改时出错;在它恢复之前一律按「有修改」处理。"), exc)
        return ("fingerprint-failed", self._fp_fail_seq)

    def _mark_clean(self):
        self._clean_fp = self._canvas_fingerprint()
        self._touched = False
        self._refresh_dirty_marker()

    def _is_dirty(self):
        return self._touched or self._canvas_fingerprint() != self._clean_fp

    def _confirm_discard(self):
        """要丢掉当前画布之前问一声。返回 True = 可以继续(没改动 / 已保存 / 用户选了不保存)。"""
        if not self._is_dirty():
            return True
        if QtWidgets.QApplication.platformName() in _HEADLESS_PLATFORMS:
            return True
        box = QtWidgets.QMessageBox(self)
        box.setIcon(QtWidgets.QMessageBox.Warning)
        box.setWindowTitle(T("未保存的修改"))
        box.setText(T("画布有未保存的修改,继续会丢掉它们。"))
        box.setInformativeText(T("要先保存工程吗?"))
        save_btn = box.addButton(T("保存"), QtWidgets.QMessageBox.AcceptRole)
        drop_btn = box.addButton(T("不保存"), QtWidgets.QMessageBox.DestructiveRole)
        box.addButton(T("取消"), QtWidgets.QMessageBox.RejectRole)
        box.setDefaultButton(save_btn)
        box.exec()
        if box.clickedButton() is save_btn:
            return self._save_project()
        return box.clickedButton() is drop_btn

    def _update_title(self):
        """标题栏:工程文件名(有的话)+ 未保存标记 + 程序名。有未保存的修改时文件名后面带 *;还没存成文件的画布显示「未保存的画布*」。"""
        title = T("Aivado — 拖块搭 AI SoC")
        try:
            dirty = bool(self._is_dirty())
        except Exception:
            dirty = True                               # 判断不了:按有修改显示(_is_dirty 自己不会抛,这里只是不让标题栏拖垮别的)
        self._title_dirty = dirty
        if self._project_path:
            title = "%s%s — %s" % (os.path.basename(self._project_path), "*" if dirty else "", title)
        elif dirty:
            title = "%s* — %s" % (T("未保存的画布"), title)
        if title == getattr(self, "_title_shown", None):
            return
        self._title_shown = title
        self.setWindowTitle(title)
        bar = self.menuWidget()
        if hasattr(bar, "set_title"):
            bar.set_title(title)

    def _refresh_dirty_marker(self):
        """未保存标记跟上画布现在的状态。「有没有修改」是比指纹得出来的,不是某个事件,所以由一个慢定时器来问(start_dirty_watch)。"""
        if not hasattr(self, "_clean_fp") or not hasattr(self, "_project_path"):
            return                                     # 窗口还在搭、第一张画布还没铺完
        try:
            if getattr(self, "_subview_op", None) is not None:
                return                                 # 在算子内部的只读子图里:主画布没法改,标记不动
            if bool(self._is_dirty()) != getattr(self, "_title_dirty", None):
                self._update_title()
        except Exception as e:
            report_problem(T("刷新标题栏的未保存标记时出错。"), e)

    def _start_dirty_watch(self):
        if getattr(self, "_dirty_timer", None) is None:
            self._dirty_timer = QtCore.QTimer(self)
            self._dirty_timer.timeout.connect(self._refresh_dirty_marker)
            self._dirty_timer.start(700)

    # ============ 工程保存 / 打开(.quan)============
    #   保存 = 把当前画布(所有节点/属性/连线,含 Tout档/缓存/子功能/DRAM档)序列化成 JSON 文件;
    #   打开 = 读回该文件、还原画布,下次继续编辑。与「导出工程」正交(那个是生成可综合 RTL)。
    #   .quan = Aivado 工程入口文件(类似 Vivado .xpr):单文件解析整个画布工程。
    PROJ_EXT = "quan"

    def _save_project(self):
        """保存:已经有工程路径就直接写回去(Ctrl+S),还没存过才问位置。返回是否真的存上了。"""
        if not self._project_path:
            return self._save_project_as()
        return self._write_project(self._project_path)

    def _save_project_as(self):
        """另存为:总是问位置。返回是否真的存上了(取消 = False)。"""
        from acc_common import default_out_dir, remember_out_dir
        start = self._project_path or default_out_dir("project")
        path, _ = QtWidgets.QFileDialog.getSaveFileName(
            self, T("保存工程"), start,
            T("Aivado 工程 (*.{ext});;所有文件 (*)").format(ext=self.PROJ_EXT))
        if not path:
            return False
        if not path.endswith("." + self.PROJ_EXT):
            path += "." + self.PROJ_EXT
        remember_out_dir("project", path)
        return self._write_project(path)

    def _write_project(self, path):
        # 若在算子内部子图,先回主体工程再存(存的是完整 SoC 画布)
        if self._subview_op is not None:
            self._exit_subview()
        try:
            session = self._ordered_session()   # NodeGraphQt 标准 dict(节点/属性/连线),算子按 _aiv_seq 排
            doc = {
                "format": "quan-project",   # .quan 工程标识(旧 aivado-project 打开时仍兼容)
                "version": 1,
                "session": session,   # 画布全量
            }
            #   「DSE → 画布」的绑定一起存:重新打开后照样按 DSE 那套参数导出(没有就不写这个键)
            if getattr(self, "_dse_bind", None):
                doc["dse"] = self._dse_bind
            with open(path, "w", encoding="utf-8") as f:
                json.dump(doc, f, ensure_ascii=False, indent=1)
        except Exception as e:
            QtWidgets.QMessageBox.warning(self, T("保存失败"), str(e))
            return False
        self._project_path = path
        self._mark_clean()
        self._update_title()
        self.statusBar().showMessage(T("已保存工程 → {p}").format(p=path), 8000)
        return True

    def _retranslate_canvas(self):
        """把画布上的节点标题 / 只读说明文字换成当前语言;能重算的(算子配置摘要、crossbar 几进几出)直接重算。"""
        import i18n_hook
        #   这里改的都是**派生出来的**东西(说明文字、跟着算子位宽走的 resizer S_DW、crossbar 口数下限)。
        #   打开一份旧版存的 .quan 时 resizer 位宽常常是旧的,改正它不算用户的修改,
        #   不能刚打开就判「有未保存的修改」。铺之前是干净的,铺完照样干净。
        was_clean = not self._is_dirty()
        for n in self.graph.all_nodes():
            i18n_hook.translate_node(n)
            #   能按当前属性重算的说明文字直接重算(算子配置摘要;resizer 的「S_DW → M_DW:直通 / 上采」)
            for fn in ("refresh_config_summary", "refresh_port_labels"):
                if hasattr(n, fn):
                    try:
                        getattr(n, fn)()
                    except Exception:
                        pass   # 这个节点的摘要 / 端口标注没重算;只是显示
        try:
            self._resync_xbar_ports(grow_only=True)
        except Exception as e:
            report_problem(T("打开的画布上 crossbar 的口数没能按算子个数补齐。"), e)
        #   节点里的说明文字折行显示;早期版本存的 .quan 是按不折行的矮节点摆的位置:
        #   铺回来之后要是真的压在一起了(不留间距地算),推开到不压为止;没压着就一个像素都不动。
        try:
            if self._nodes_overlap():
                self._resolve_overlaps(list(self.graph.all_nodes()), margin=60)
        except Exception as e:
            report_problem(T("打开的画布上有节点互相压着,没能自动推开(可以用「整理布局」)。"), e)
        self._refresh()
        if was_clean:
            self._mark_clean()

    def _restore_session(self, session):
        """把一份序列化的画布铺回来(打开工程 / 切语言带过来的画布 共用)。"""
        drop_retired_props(session)
        self._validating = False
        try:
            self.graph.clear_session()
            self.graph.deserialize_session(session)
        finally:
            self._validating = True
        self._leave_subview_state()
        self._refresh()
        self._after_canvas_load()
        #   画布是按存的时候的语言存的(节点标题、说明文字、crossbar「几进几出」、算子配置摘要);
        #   铺回来之后统一换成当前语言
        from PySide6 import QtCore
        QtCore.QTimer.singleShot(0, self._retranslate_canvas)

    def _open_project(self):
        """打开 .quan 工程文件(兼容旧 .aivproj),还原画布。"""
        if not self._confirm_discard():
            return
        path, _ = QtWidgets.QFileDialog.getOpenFileName(
            self, T("打开工程"), "",
            T("Aivado 工程 (*.{ext});;所有文件 (*)").format(ext=self.PROJ_EXT))
        if not path:
            return
        try:
            doc = read_json_file(path)                # 出错时是一句人话(acc_common.read_json_file),带 BOM 的也认
            # format 兼容:新 .quan 与旧 .aivproj 用同一内部标识,两种都接受(向后兼容)
            if not isinstance(doc, dict) or doc.get("format") not in ("aivado-project", "quan-project") or "session" not in doc:
                raise ValueError(T("这不是 Aivado 的工程文件(.quan)。工程文件由「文件 → 保存工程」存出来;模型层表请在「DSE 设计空间探索」里载入。"))
            self._restore_session(doc["session"])
        except Exception as e:
            QtWidgets.QMessageBox.warning(self, T("打开失败"), str(e))
            return
        self._project_path = path
        self._example_args = None
        self._dse_bind = doc.get("dse") if isinstance(doc.get("dse"), dict) else None
        self._mark_clean()
        self._update_title()
        self.statusBar().showMessage(T("已打开工程 ← {p}").format(p=path), 8000)
