#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""MainWindow 的一部分 —— 对话框:算子配置、AXI 接口配置、地址映射、注册 / 导入算子。

以 mixin 的形式并入 acc_app.MainWindow:方法通过 self 访问主窗口的画布、状态栏和其它方法。
"""
from __future__ import annotations

import json
import os

from PySide6 import QtCore, QtGui, QtWidgets

import acc_nodes
import custom_ops
from i18n import T
from mem_path import MEM_PATH_DIALOG
from acc_common import (ROOT, MAX_CTRL_WIN, _CSR_WIN_AUTO, _node_has_prop, assign_ctrl_windows, fixed_ctrl_ports,
                        read_json_file, report_problem, window_gaps, window_table)


class DialogsMixin:
    """对话框(混入 acc_app.MainWindow,不单独实例化)"""

    def _show_addr_map(self):
        """弹出地址映射窗口:表格列出每个算子的控制窗口/CSR基址 + 片上SRAM(mem)地址段。"""
        keys = self._selected_ops()
        if not keys:
            QtWidgets.QMessageBox.information(self, T("地址映射"), T("画布上还没有算子节点。\n从「添加 IP」放节点。"))
            return
        CSR_BASE = 0x96000000     # PERIPH6 加速器 CSR 控制基址
        WIN_SPAN = 0x40000        # 每个控制窗口的跨度(addr[21:18] 选窗口,16 个)
        MEM_BASE = 0x97000000     # PERIPH7 片上 SRAM(sysmemctrl)MMIO 基址
        MODEL_SW = 0x400          # model_sw 寄存器在 CSR 窗口内的偏移(任一窗口的 0x400 都由外壳收)
        # key → 该算子节点类(取其 mems = 私有 SRAM 口列表)
        cls_of = {getattr(c, "op_key", ""): c for c in self.op_classes}
        # 窗口 = 最终分配结果(显式指定 + 自动填空闲;与生成器同一个分配器)
        wins = self._win_assignment(keys)
        if wins is None:
            return                       # 非法配置已弹窗,先改好再看地址映射
        # 每个窗口一行:算子组(matrix / elem)和融合壳(convdw)每个成员各占一个窗口;
        #   私有 SRAM 口列在该单元的第一行下面
        rows = []   # (算子, 控制窗口, CSR基址, model_sw地址, mem口, mem地址段)
        seen = set()
        for win, k, name in window_table(wins):
            base = CSR_BASE + win * WIN_SPAN
            label = k if name == k else "%s.%s" % (k, name)
            mems = [] if k in seen else (getattr(cls_of.get(k), "mems", []) or [])
            seen.add(k)
            if not mems:
                rows.append((label, T("窗口 {win}").format(win=win), f"0x{base:08x}", f"0x{base+MODEL_SW:08x}",
                             T("(无私有SRAM)"), "—"))
            else:
                for i, m in enumerate(mems):
                    size = (1 << m["aw"]) * (m["dw"] // 8)
                    moff = MEM_BASE + m["idx"] * 0x100000   # 每口 1MB 窗口(MMIO 分段,示意)
                    memdesc = f"mem{m['idx']} (aw={m['aw']},dw={m['dw']}, {size//1024}KB)"
                    rows.append((label if i == 0 else "", T("窗口 {win}").format(win=win) if i == 0 else "",
                                 f"0x{base:08x}" if i == 0 else "",
                                 f"0x{base+MODEL_SW:08x}" if i == 0 else "",
                                 memdesc, f"0x{moff:08x}+"))
        # 分配留下的空洞:生成器补 stub,地址表也列出来(误访不挂死但无功能)
        for g in window_gaps(wins):
            rows.append((T("(空)"), T("窗口 {g}").format(g=g), f"0x{CSR_BASE + g*WIN_SPAN:08x}", "—",
                         T("stub(写丢弃 OKAY / 读 0)"), "—"))
        dlg = QtWidgets.QDialog(self)
        dlg.setWindowTitle(T("🗺 加速器地址映射"))
        dlg.resize(760, 360)
        v = QtWidgets.QVBoxLayout(dlg)
        hdr = QtWidgets.QLabel(
            T('<b>%s 个算子 · 顶层 aivado_acc_flat</b>  (控制 CSR 基址 0x96000000 / PERIPH6,每算子窗口跨度 0x40000;片上 SRAM 0x97000000 / PERIPH7)') % len(keys))
        hdr.setWordWrap(True)
        v.addWidget(hdr)
        cols = [T("算子"), T("控制窗口"), T("CSR 基址"), T("model_sw 寄存器"), T("私有 SRAM 口"), T("SRAM 地址")]
        tbl = QtWidgets.QTableWidget(len(rows), len(cols))
        tbl.setHorizontalHeaderLabels(cols)
        tbl.verticalHeader().setVisible(False)
        tbl.setEditTriggers(QtWidgets.QAbstractItemView.NoEditTriggers)
        for r, row in enumerate(rows):
            for c, val in enumerate(row):
                it = QtWidgets.QTableWidgetItem(str(val))
                it.setFont(QtGui.QFont("monospace"))
                tbl.setItem(r, c, it)
        tbl.resizeColumnsToContents()
        tbl.horizontalHeader().setStretchLastSection(True)
        v.addWidget(tbl)
        note = QtWidgets.QLabel(
            T("说明:① 控制路 — 寄存器地址 = CSR 基址 0x96000000 + 窗口号 × 0x40000 + 寄存器偏移,窗口由 addr[21:18] 选(16 个);\n"
            "每个算子一张寄存器表(docs/csr/<算子>_csr.md,固件用 acc_csr.h 的 <算子>_WR / _START / _DONE);\n"
            "② model_sw=1 时该算子私有 SRAM 经 PERIPH7 给 CPU 直访,=0 时归算子数据通路;\n"
            "③ 数据路(DMA) — 算子读写 DRAM(0x80000000 段),基址由 driver 运行期配,不在此固定表。"))
        note.setStyleSheet("color:#8a8a8a; font-size:11px;")
        note.setWordWrap(True)
        v.addWidget(note)
        btn = QtWidgets.QPushButton(T("关闭")); btn.clicked.connect(dlg.accept)
        v.addWidget(btn, alignment=QtCore.Qt.AlignRight)
        dlg.exec()

    def _register_new_op(self):
        """弹「注册新算子」对话框:填元信息 → 写 gui/custom_ops.json → 动态注册节点。

        只做登记自动化:省掉手改 gen_acc_top.OP_LIBRARY / acc_nodes / export_project 这几处。
        前提是算子 RTL(算子核 + <Op>_acc AXI 壳)已写好且符合端口契约(端口名照 conv_shell)。
        """
        dlg = QtWidgets.QDialog(self)
        dlg.setWindowTitle(T("➕ 注册新算子(登记自动化)"))
        dlg.resize(620, 520)
        form = QtWidgets.QFormLayout(dlg)

        intro = QtWidgets.QLabel(
            T("把<b>已写好</b>的算子登记进 GUI(不生成 RTL)。算子 RTL 需:\n"
            "① 算子核放 src/operator/0X_<你的算子>/;\n"
            "② AXI 壳模块 <Op>_acc(端口名照 conv_shell:S_AXI/M_AXI/memN/clk…);\n"
            "③ 自包含 tb 放 tb/<tb名>/(tb当CSR主+backdoor DRAM 做 golden 比对)。\n"
            "填好下面字段 → 写进 gui/custom_ops.json,gen/节点/导出都会自动认。"))
        intro.setWordWrap(True)
        intro.setStyleSheet("color:#8a8a8a; font-size:11px;")
        form.addRow(intro)

        e_key   = QtWidgets.QLineEdit();  e_key.setPlaceholderText(T("op_key,如 myconv(合法标识符)"))
        e_mod   = QtWidgets.QLineEdit();  e_mod.setPlaceholderText(T("AXI 壳模块名,如 myconv_shell"))
        e_inst  = QtWidgets.QLineEdit();  e_inst.setPlaceholderText(T("例化实例名,如 u_myconv"))
        e_name  = QtWidgets.QLineEdit();  e_name.setPlaceholderText(T("(可选)节点显示名"))
        e_src   = QtWidgets.QLineEdit();  e_src.setPlaceholderText(T("算子核源目录(src/operator 下),如 ops/myconv"))
        e_shell = QtWidgets.QLineEdit();  e_shell.setPlaceholderText(T("AXI 壳文件(src/operator 下),如 ops/myconv/myconv_shell.v"))
        e_mcif  = QtWidgets.QLineEdit();  e_mcif.setPlaceholderText(T("(可选)专用 MCIF 文件名关键字,默认=op_key"))
        e_mems  = QtWidgets.QLineEdit();  e_mems.setPlaceholderText(T("私有 SRAM:idx:aw:dw,多个逗号隔,如 6:13:128。无则留空"))
        e_confl = QtWidgets.QLineEdit();  e_confl.setPlaceholderText(T("(可选)互斥算子 key,逗号隔(抢同片 mem 时填)"))
        c_verify = QtWidgets.QComboBox(); c_verify.addItems(["selfcontained", "soc"])
        e_tb    = QtWidgets.QLineEdit();  e_tb.setPlaceholderText(T("自包含 tb 目录名,默认 tb_<op_key>"))
        # —— GUI 可调旋钮(可选;填了 → 自定义算子双击也能弹配置框调,和内置算子同款)——
        e_tout  = QtWidgets.QLineEdit();  e_tout.setPlaceholderText(T("(可选)核 Tout 参数名,如 MYOP_TOUT → 出「阵列 Tout」下拉。留空=无旋钮"))
        ck_int8 = QtWidgets.QCheckBox(T("对外 M_AXI 紧密 INT8(8×Tout);不勾=FP16 路 16×Tout"))
        ck_res  = QtWidgets.QCheckBox(T("核有 ResAdd 残差旁路(出复选框)"))
        ck_done = QtWidgets.QCheckBox(T("核已引出 done_o(接 CSR done + 中断)"))
        #   定理前提登记表(models/premise_check.py):没有 Lean 模型的算子要显式声明「无形式化保证」才收,导出的 README 会标出来
        ck_nofm = QtWidgets.QCheckBox(T("无形式化保证(这个算子没有 Lean 模型;导出工程的 README 会标出来)"))
        ck_nofm.setToolTip(T("要有形式化保证:在 gui/custom_ops.json 里给这个算子加 formal 块(lean_module / theorems / vectors),见 docs/定理前提登记表.md"))

        form.addRow("op_key *", e_key)
        form.addRow(T("壳模块名 mod *"), e_mod)
        form.addRow(T("实例名 inst *"), e_inst)
        form.addRow(T("节点显示名"), e_name)
        form.addRow(T("算子核目录 src_dir"), e_src)
        form.addRow(T("AXI 壳文件 shell"), e_shell)
        form.addRow(T("MCIF 关键字"), e_mcif)
        form.addRow(T("私有 SRAM mems"), e_mems)
        form.addRow(T("互斥算子 conflict"), e_confl)
        form.addRow(T("验证流程 verify"), c_verify)
        form.addRow(T("自包含 tb 名"), e_tb)
        form.addRow(QtWidgets.QLabel(T("<b>可调旋钮(可选)</b> —— 缓存/子功能等复杂旋钮请手编 custom_ops.json(见头注释):")))
        form.addRow(T("Tout 参数名"), e_tout)
        form.addRow("", ck_int8)
        form.addRow("", ck_res)
        form.addRow("", ck_done)
        form.addRow("", ck_nofm)

        bb = QtWidgets.QDialogButtonBox(
            QtWidgets.QDialogButtonBox.Ok | QtWidgets.QDialogButtonBox.Cancel)
        form.addRow(bb)
        bb.rejected.connect(dlg.reject)

        def _parse_mems(s):
            out = []
            for part in [p.strip() for p in s.split(",") if p.strip()]:
                bits = part.split(":")
                if len(bits) != 3:
                    raise ValueError(f"mem 口「{part}」格式应为 idx:aw:dw")
                out.append({"idx": int(bits[0]), "aw": int(bits[1]), "dw": int(bits[2])})
            return out

        def on_ok():
            key = e_key.text().strip()
            try:
                mems = _parse_mems(e_mems.text())
            except Exception as ex:
                QtWidgets.QMessageBox.warning(dlg, T("格式错"), str(ex)); return
            spec = {
                "mod": e_mod.text().strip(),
                "inst": e_inst.text().strip(),
                "mems": mems,
                "conflict_keys": [c.strip() for c in e_confl.text().split(",") if c.strip()],
                "verify": c_verify.currentText(),
            }
            if e_name.text().strip():  spec["node_name"] = e_name.text().strip()
            if e_src.text().strip():   spec["src_dir"]  = e_src.text().strip()
            if e_shell.text().strip(): spec["shell"]    = e_shell.text().strip()
            if e_mcif.text().strip():  spec["mcif_hint"] = e_mcif.text().strip()
            if e_tb.text().strip():    spec["tb_name"]  = e_tb.text().strip()
            # 旋钮字段(只写非默认项;缓存/子功能等复杂旋钮走手编 JSON)
            if e_tout.text().strip():  spec["tout_param"] = e_tout.text().strip()
            if ck_int8.isChecked():    spec["int8"]    = True
            if ck_res.isChecked():     spec["res_add"] = True
            if ck_done.isChecked():    spec["has_done"] = True
            if ck_nofm.isChecked():    spec["no_formal_guarantee"] = True

            existing = custom_ops.load()
            errs = custom_ops.validate(key, spec, existing)
            if errs:
                QtWidgets.QMessageBox.warning(dlg, T("校验未通过"), "\n".join("• " + e for e in errs))
                return
            existing[key] = spec
            try:
                custom_ops.save(existing)
            except Exception as ex:
                QtWidgets.QMessageBox.critical(dlg, T("写入失败"), str(ex)); return
            # 动态注册新节点,菜单立即可用
            if not self._register_op_class(key):
                QtWidgets.QMessageBox.warning(
                    dlg, T("已写入但需重启"),
                    T("已写进 custom_ops.json,但动态注册节点失败,重启 GUI 即可看到。"))
            dlg.accept()
            self.statusBar().showMessage(T("✅ 已注册算子「{key}」→ 现在可在「添加 IP」里拖它").format(key=key))

        bb.accepted.connect(on_ok)
        dlg.exec()

    def _register_op_class(self, key):
        """按 custom_ops.json 里的 key 动态造节点类 + 注册进画布/菜单(已注册则跳过)。
        返回 True=成功。供「注册新算子」和「从 JSON 导入」共用。"""
        try:
            if any(getattr(c, "op_key", "") == key for c in self.all_node_classes):
                return True                       # 已注册(如同名覆盖),不重复建类
            new_cls = acc_nodes._make_custom_node(key, custom_ops.loaded_specs()[key])
            self.op_classes.append(new_cls)
            self.all_node_classes.append(new_cls)
            self.graph.register_node(new_cls)
            if hasattr(self, "_add_node_context_menu"):
                self._add_node_context_menu(new_cls)     # 新注册的算子也有右键菜单
            self._rebuild_add_menu()
            return True
        except Exception:
            return False   # 注册失败:返回 False,调用方(导入算子 JSON)会把这个算子报成没导入成功

    def _import_ops_json(self):
        """「📂 从 JSON 导入算子」:选一个写好的 custom_ops 格式 JSON,一次性把里面所有
        算子校验+合并进 gui/custom_ops.json 并注册成节点。批量加算子不用一个个填表单。"""
        path, _ = QtWidgets.QFileDialog.getOpenFileName(
            self, T("选择算子登记 JSON(custom_ops 格式)"), ROOT, "JSON (*.json)")
        if not path:
            return
        try:
            incoming = read_json_file(path)           # 出错时是一句人话,带 BOM 的也认
            if not isinstance(incoming, dict):
                raise ValueError(T("顶层必须是 {op_key: spec} 字典"))
        except Exception as ex:
            QtWidgets.QMessageBox.critical(self, T("读取失败"), f"{path}\n{ex}"); return

        existing = custom_ops.load()
        before = set(existing)
        added, again, errors = [], [], []
        builtin_skip = []
        #   文件得是「算子名 → 算子描述(对象)」这样的表;选错文件(比如一份模型层表)时说清楚,不要抛异常。
        if not isinstance(incoming, dict) or not any(
                isinstance(v, dict) for k, v in incoming.items() if not str(k).startswith("__")):
            QtWidgets.QMessageBox.warning(self, T("读取失败"), f"{path}\n{T('这个 JSON 不是算子描述文件。')}"); return
        for key, spec in incoming.items():
            if key.startswith("__"):              # __doc__ 等说明键,跳过
                continue
            if not isinstance(spec, dict):
                errors.append(f"「{key}」: " + T("这个 JSON 不是算子描述文件。")); continue
            if key in custom_ops.BUILTIN_KEYS:    # 内置算子镜像(如 example 里的四条):
                builtin_skip.append(key)          # 以内置为准,优雅跳过不算错误
                continue
            #   rtl_root 的相对路径按这份 JSON 所在目录解析(gui/examples/dummy_op.json → dummy_rtl/)
            spec = custom_ops.resolve_import_paths(spec, os.path.dirname(os.path.abspath(path)))
            errs = custom_ops.validate(key, custom_ops._expand_params(spec),
                                       {k: v for k, v in existing.items() if k != key})
            if errs:
                errors.append(f"「{key}」: " + "; ".join(errs)); continue
            existing[key] = spec
            #   按导入之前的 key 集合分 added / skipped(用刚改过的注册表分的话,重复导入同一份 JSON 也会报「已导入 1 个」)。
            (again if key in before else added).append(key)
        if errors and not added and not again and not builtin_skip:
            QtWidgets.QMessageBox.warning(self, T("全部未通过校验"), "\n".join("• " + e for e in errors))
            return
        try:
            custom_ops.save(existing)
        except Exception as ex:
            QtWidgets.QMessageBox.critical(self, T("写入失败"), str(ex)); return
        for key in added + again:
            self._register_op_class(key)
        msg = T("✅ 已导入 %d 个算子 → 「添加 IP」里可拖") % len(added)
        if again:
            msg += "\n" + T("ℹ %d 个之前已经登记过,这次按 JSON 更新:%s") % (len(again), ", ".join(again))
        if builtin_skip:
            msg += "\n" + T("ℹ 跳过 %d 个内置算子(%s):GUI 自带,以内置为准") % (len(builtin_skip), ", ".join(builtin_skip))
        if errors:
            msg += "\n" + T("⚠ %d 个没通过校验,没导入:") % len(errors) + "\n" + "\n".join("• " + e for e in errors)
        QtWidgets.QMessageBox.information(self, T("导入完成"), msg)
        self.statusBar().showMessage(T("📂 已从 JSON 导入算子"))

    def _open_axi_config(self, n):
        """AXI 接口节点配置对话框(像 Vivado 配 AXI IP):可配项给下拉(只列生成器支持的值),
        结构固定项(xbar 的 N=算子数、arb 4 inport、128→32)只读展示。改位宽后重校验连线。"""
        from PySide6 import QtWidgets as W
        t = type(n); title = self._node_label(n)
        dlg = W.QDialog(self); dlg.setWindowTitle(T('配置 AXI 接口:%s') % title); dlg.setMinimumWidth(460)
        form = W.QFormLayout(dlg)
        form.addRow(W.QLabel(f"<b>{title}</b>"))
        edits = []   # [(prop, combo)] OK 时写回

        # 方案② 宽路节点先于通用 resizer 处理(CpuUpsizer/DmaWide 也带 is_axi_resizer,但配 m_dw 不是 s_dw)。
        if getattr(t, "is_cpu_upsizer", False):
            # CPU 升宽器 u_cpu_upsizer:S_DW=32 固定,M_DW=DRAM_DW(32/64/128/256;统一宽路后含 32=32→32 直通)。
            mdw = W.QComboBox(); mdw.addItems(["32", "64", "128", "256"])
            cur = str(n.get_property("m_dw")); i = mdw.findText(cur)
            if i < 0: mdw.addItem(cur); i = mdw.findText(cur)
            mdw.setCurrentIndex(max(i, 0))
            form.addRow(T("输入位宽 S_DW (CPU 侧)"), W.QLabel(T("<b>32</b> (固定,CPU/boot 合并流)")))
            form.addRow(T("输出位宽 M_DW = DRAM_DW"), mdw); edits.append(("m_dw", mdw))
            form.addRow("", W.QLabel(T("<i>biriscv_soc g_dramwide:axi_width_resizer #(.S_DW(32),.M_DW(DRAM_DW)) "
                                     "u_cpu_upsizer。把 CPU 32b 合流升宽 → axi_arb_wide in0。仅 DRAM_DW>32。</i>")))
        elif getattr(t, "is_dma_wide", False):
            # 加速器宽路末级 u_dma_wide:S_DW=128 固定,M_DW=DRAM_DW(32/64/128/256;统一宽路后含 32→128→32 下采)。
            mdw = W.QComboBox(); mdw.addItems(["32", "64", "128", "256"])
            cur = str(n.get_property("m_dw")); i = mdw.findText(cur)
            if i < 0: mdw.addItem(cur); i = mdw.findText(cur)
            mdw.setCurrentIndex(max(i, 0))
            form.addRow(T("输入位宽 S_DW (SoC 总线)"), W.QLabel(T("<b>128</b> (固定)")))
            form.addRow(T("输出位宽 M_DW = DRAM_DW"), mdw); edits.append(("m_dw", mdw))
            info = W.QLabel()
            def _ud():
                v = int(mdw.currentText())
                info.setText(T("等宽直通(0开销)") if v == 128 else (T("下采 128→{v}").format(v=v) if v < 128 else T("上采 128→{v}").format(v=v)))
            mdw.currentIndexChanged.connect(lambda _=0: _ud()); _ud()
            form.addRow("", info)
            form.addRow("", W.QLabel(T("<i>aivado_acc_flat g_dmawide:axi_width_resizer #(.S_DW(128),.M_DW(DMA_DW)) "
                                     "u_dma_wide。加速器宽 DMA → axi_arb_wide in1。仅 DRAM_DW>32(取代 u_dma_downsizer)。<br>"
                                     "⚠ 导出真正的 DRAM 宽以 <b>DRAM 节点的 DRAM_DW</b> 为准(此 M_DW 仅展示,应与之一致)。</i>")))
        elif getattr(t, "is_wide_arb", False):
            # 宽仲裁器 axi_arb_wide:2→1,DATA_WIDTH=DRAM_DW(32/64/128/256;统一宽路后含 32)。
            ddw = W.QComboBox(); ddw.addItems(["32", "64", "128", "256"])
            cur = str(n.get_property("dram_dw")); i = ddw.findText(cur)
            if i < 0: ddw.addItem(cur); i = ddw.findText(cur)   # 当前值不在表里 → 补进去,绝不瞎落别的值
            ddw.setCurrentIndex(max(i, 0))
            form.addRow(T("仲裁器"), W.QLabel(T("<b>axi_arb_wide (2→1)</b> 固定 2 inport")))
            form.addRow(T("inport 映射"), W.QLabel(T("in0=CPU 升宽流(u_cpu_upsizer) · in1=加速器宽 DMA(u_dma_wide)")))
            form.addRow(T("数据位宽 DATA_WIDTH = DRAM_DW"), ddw); edits.append(("dram_dw", ddw))
            form.addRow("", W.QLabel(T("<i>biriscv_soc g_dramwide:axi_arb_wide #(.DATA_WIDTH(DRAM_DW)) u_dram_arb → "
                                     "宽 DRAM。仅 DRAM_DW>32 存在。<br>"
                                     "⚠ 导出真正的 DRAM 宽以 <b>DRAM 节点的 DRAM_DW</b> 为准(此值仅展示,应与之一致)。</i>")))
        elif getattr(t, "is_axi_resizer", False):
            # resizer:S_DW(算子侧,手调) + M_DW(总线侧=BUS_DW,手调)。两者由「检查 AXI 参数」核对匹配。
            sdw = W.QComboBox(); sdw.addItems(["64","128","256","512"])
            cur = str(n.get_property("s_dw")); i=sdw.findText(cur); sdw.setCurrentIndex(i if i>=0 else 1)
            form.addRow(T("输入位宽 S_DW (算子侧)"), sdw); edits.append(("s_dw", sdw))
            mdw = W.QComboBox(); mdw.addItems(["32","64","128","256","512"])
            curm = str(n.get_property("m_dw")); im=mdw.findText(curm); mdw.setCurrentIndex(im if im>=0 else 2)
            form.addRow(T("输出位宽 M_DW (=BUS_DW)"), mdw); edits.append(("m_dw", mdw))
            info = W.QLabel();
            def _u():
                s=int(sdw.currentText()); m=int(mdw.currentText())
                info.setText(T("等宽直通(0开销)") if s==m else (T('下采 %s→%s(每宽beat拆%s窄beat)') % (s, m, s // m) if s>m else T('上采 g_up %s→%s') % (s, m)))
            sdw.currentIndexChanged.connect(lambda _=0:_u()); mdw.currentIndexChanged.connect(lambda _=0:_u()); _u()
            form.addRow("", info)
            form.addRow("", W.QLabel((T("<i>⚠ 仅展示/标注用:导出时 resizer 的 S_DW/M_DW 由生成器【自动】从各算子 Tout + "
                                     "BUS_DW 推导(per-op 自动插 resizer),此处手调值<b>不写进导出</b>。用于可视化确认转换路径;"
                                     "若手调值与实际不符,「检查 AXI 参数」会提示。</i>"))))
        elif getattr(t, "is_data_xbar", False) or getattr(t, "is_ctrl_xbar", False):
            isN = getattr(t, "is_data_xbar", False)
            nop = self._xbar_cap()
            # 真实端口数(可手动撑开):数据 xbar 输入口、控制 xbar 输出口。
            nport = len(n.input_ports()) if isN else len(n.output_ports())
            nconn = sum(1 for p in (n.input_ports() if isN else n.output_ports()) if p.connected_ports())
            kind = "axi_xbar_Nto1 (N→1)" if isN else "common_axi_lite_xbar_1ton (1→N)"
            form.addRow(T("互联类型"), W.QLabel(f"<b>{kind}</b>"))
            # Vivado 风格:端口数 N 可手动加减(SpinBox)。导出仍以画布算子数为准,口数≠算子数会在检查里提示。
            side = T("输入(slave)口数 N") if isN else T("输出(master)口数 N")
            sp = W.QSpinBox(); sp.setRange(1, 16); sp.setValue(max(1, nport))
            form.addRow(side, sp); edits.append(("__xbar_ports__", sp))
            form.addRow("", W.QLabel(T("已连 {nconn} 根线 · 画布算子数 = {nop}").format(nconn=nconn, nop=nop)))
            if isN:
                # 数据 crossbar 的 DATA_WIDTH 下拉。⚠ 平铺顶层的生成器(gen_acc_top.gen)
                #   **不读** bus_dw —— 内部总线宽恒 = ACC_DW(由各算子 Tout 档决定),再经 u_rsz_out→128、
                #   u_dma_wide→DRAM_DW。所以这里只影响画布上的连线位宽标注,不改导出的 RTL;
                #   位宽不一致的连线会保留、在「检查 AXI 参数」里报出(acc_app._on_port_connected)。
                ddw = W.QComboBox(); ddw.addItems(list(getattr(t, "DATA_DW_CHOICES", ["32","64","128","256"])))
                cur = str(n.get_property("data_dw")); i = ddw.findText(cur); ddw.setCurrentIndex(i if i >= 0 else 2)
                form.addRow(T("数据位宽 DATA_WIDTH"), ddw); edits.append(("data_dw", ddw))
                bw = W.QLabel()
                def _ubw():
                    v = int(ddw.currentText())
                    bw.setText(T('<b>%sb</b>:只用于画布上的连线位宽标注 —— 导出的顶层里数据 crossbar 按 ACC_DW'
                                 '(由各算子 Tout 档决定)例化,这里改了不影响生成的 RTL。'
                                 '位宽不一致的连线会保留,在「检查 AXI 参数」里报出。') % v)
                ddw.currentIndexChanged.connect(lambda _=0: _ubw()); _ubw()
                form.addRow("", bw)
            else:
                form.addRow(T("数据位宽"), W.QLabel(T("<b>32</b> (AXI4-Lite,控制面固定)")))
            form.addRow("", W.QLabel((T("<i>★可手动加减口(像 Vivado 加 master/slave)。每个口接一个算子。"
                                     "<b>导出时以画布算子数为准</b> —— 口数 ≠ 算子数会在「检查 AXI 参数」里提示。</i>"))))
        elif getattr(t, "is_soc_arb", False):
            form.addRow(T("仲裁器"), W.QLabel(T("<b>axi4_arb (3→1, 32b)</b> 固定")))
            form.addRow(T("inport 映射"), W.QLabel(T("0=JTAG调试 · 1=cpu_d(访存) · 2=cpu_i(取指)(加速器旁路,不进 arb)")))
            form.addRow(T("数据位宽"), W.QLabel(T("<b>32</b> (全 32b)")))
            form.addRow("", W.QLabel(T("<i>SoC 固定 4 inport 仲裁器,结构不可配(只读)。</i>")))
        elif getattr(t, "is_dram", False):
            # 片外 DRAM:DRAM_DW 顶层参数(32/64/128/256)。改它 = 切换 32b 路 / 方案② 宽路。
            ddw = W.QComboBox(); ddw.addItems(list(getattr(t, "DRAM_DW_CHOICES", ["32", "64", "128", "256"])))
            cur = str(n.get_property("dram_dw")); i = ddw.findText(cur); ddw.setCurrentIndex(i if i >= 0 else 0)
            form.addRow(T("DRAM 数据位宽 DRAM_DW"), ddw); edits.append(("dram_dw", ddw))
            _mem = W.QLabel(T(MEM_PATH_DIALOG)); _mem.setWordWrap(True)
            form.addRow(T("内存"), _mem)
            info = W.QLabel()
            def _ur():
                v = int(ddw.currentText())
                if v == 32:
                    #   各档统一走宽路(画布 _load_example 画的也是宽路)。
                    info.setText(T("<b>32(零回归基线)</b>:同样走统一宽路 —— 加速器 u_dma_wide 128→32、CPU 升宽器直通,"
                                   "在 axi_arb_wide(2→1)合流 → 32b DRAM;与删掉的老 32b 路逐位等价。"))
                else:
                    info.setText(T('<b>%s(方案② 宽路)</b>:加速器宽 DMA(u_dma_wide 128→%s)+ CPU 升宽(u_cpu_upsizer 32→%s) 在 axi_arb_wide(2→1)合流 → %sb 宽 DRAM。') % (v, v, v, v))
            ddw.currentIndexChanged.connect(lambda _=0: _ur()); _ur()
            form.addRow("", info)
            #   平台读通路(256 位一个 HP 口 / 512 位两个 HP 口):和算子的「权重装载一拍几位」合起来决定有效带宽 = min(平台, 装载)
            rdb = W.QComboBox(); rdb.addItems(["64", "128", "256", "512"])
            try: _rc = str(n.get_property("rd_bits"))
            except Exception: _rc = "256"
            rdb.setCurrentIndex(max(0, rdb.findText(_rc)))
            form.addRow(T("平台读通路(位)"), rdb); edits.append(("rd_bits", rdb))
            _rdi = W.QLabel(T("<i>64 / 128 / 256 = 一个 HP 口,DRAM_DW 跟着取这个位宽(阵列小、算子一拍收的位数少时窄的就够,省面积);"
                              "512 = 两个 HP 口(HP2 / HP3 两条 256 位链)。读通路比算子一拍收的位数宽是白加,窄了就慢;"
                              "64 位时板级顶层先 64 → 128 升宽再进 HP0。DSE 的选择见报告「五、平台读通路」(models/platform_rd.json)。</i>"))
            _rdi.setWordWrap(True); form.addRow("", _rdi)
            #   读通路 ≤ 256 时它就是 DRAM_DW:两个下拉联动(512 = DRAM_DW 256 + 第二条链)
            def _urd(_=0):
                v = rdb.currentText()
                want = "256" if v == "512" else v
                if ddw.findText(want) >= 0 and ddw.currentText() != want:
                    ddw.setCurrentIndex(ddw.findText(want))
            def _uddw(_=0):
                v = ddw.currentText()
                if rdb.currentText() != "512" and rdb.findText(v) >= 0 and rdb.currentText() != v:
                    rdb.setCurrentIndex(rdb.findText(v))
            rdb.currentIndexChanged.connect(_urd); ddw.currentIndexChanged.connect(_uddw)
            form.addRow("", W.QLabel((T("<i>顶层 biriscv_soc #(.DRAM_DW)→soc→aivado_acc_flat #(.DMA_DW(DRAM_DW))。"
                                     "tb=axi4_ram_wide #(.DATA_WIDTH(DRAM_DW))。改后会按对应路重建画布。</i>"))))

        bb = W.QDialogButtonBox(W.QDialogButtonBox.Ok | W.QDialogButtonBox.Cancel)
        bb.accepted.connect(dlg.accept); bb.rejected.connect(dlg.reject); form.addRow(bb)
        self._wrap_form_text(dlg, form)
        if dlg.exec() == W.QDialog.Accepted:
            # DRAM_DW 改了 → 按新档重建整条数据通路(32b 路 vs 方案② 宽路结构不同,必须重建而非只改属性)。
            if getattr(t, "is_dram", False):
                new_ddw = None
                for prop, combo in edits:
                    if prop == "dram_dw":
                        try: new_ddw = int(combo.currentText())
                        except Exception: new_ddw = None
                old_ddw = None
                try: old_ddw = int(n.get_property("dram_dw"))
                except Exception: pass   # 读不出旧值:当作变了,下面照常重设
                new_rd = None
                for prop, combo in edits:
                    if prop == "rd_bits":
                        new_rd = combo.currentText()
                if new_ddw is not None and new_ddw != old_ddw:
                    keys = self._selected_ops()
                    #   重建时把各算子的 Tout / base_Tin 带过去,否则改一下 DRAM 宽度,画布上所有算子的阵列档就回到默认 8/16。
                    try: _oo = self._op_options()
                    except Exception: _oo = {}
                    _tm = {k: d["tout"] for k, d in _oo.items() if "tout" in d}
                    _im = {k: d["base_tin"] for k, d in _oo.items() if "base_tin" in d}
                    self._load_example(keys, dram_dw=new_ddw, tout_map=_tm or None,
                                       tin_map=_im or None)   # 重建为对应路(32b 或宽路)
                    if new_rd is not None:
                        self._set_rd_bits(new_rd)               # 重建出来的 DRAM 节点是新的,读通路位宽再写一次
                    self._touched = True                        # 这是用户改出来的,不是"刚打开"
                    self.statusBar().showMessage(
                        T('DRAM_DW=%s → 已按%s重建画布') % (new_ddw, T('方案② 宽路') if new_ddw > 32 else T('32b 路')), 6000)
                    return
            failed = []      # 点了「确定」却没写上去的设置:最后一起说
            _m = self._undo_macro_begin(T("配置「%s」") % title)
            # crossbar 手动端口数(SpinBox):调 set_fanout/set_fanin 撑/收口(Vivado 风格加减口)。
            for prop, widget in edits:
                if prop == "__xbar_ports__":
                    try:
                        nN = int(widget.value())
                        if getattr(t, "is_ctrl_xbar", False): n.set_fanout(nN)
                        elif getattr(t, "is_data_xbar", False): n.set_fanin(nN)
                        self.statusBar().showMessage(T('%s:端口数 → %s(手动)') % (title, nN), 5000)
                    except Exception as e:
                        failed.append("%s: %s" % (T("端口数"), e))
            # 其余下拉(位宽等):set_property 触发 property_changed → 重校验连线。
            for prop, widget in edits:
                if prop == "__xbar_ports__":
                    continue
                try: n.set_property(prop, widget.currentText())
                except Exception as e: failed.append("%s = %s: %s" % (prop, widget.currentText(), e))
            self._warn_not_applied(title, failed)
            # 改了 s_dw/m_dw 等 → 刷新该节点端口旁的位宽 badge(否则显示停在旧值)
            try:
                if hasattr(n, "refresh_port_labels"):
                    n.refresh_port_labels()
            except Exception: pass   # 位宽标注没刷新;只是显示
            self._undo_macro_end(_m)
            self._refresh()

    def _undo_macro_begin(self, name):
        """开一个撤销宏:到 _undo_macro_end 为止的属性改动在撤销栈里算一步。配置框点一次「确定」可能改好几项
        (Tout、base_Tin、缓存档位 …,加上跟着刷新的摘要文字),不包成一步的话,撤一步会停在半改的非法组合上。"""
        try:
            self.graph.begin_undo(name)
            return True
        except Exception:
            return False          # 库版本没有 begin_undo:照旧一项一步,不影响写回本身

    def _undo_macro_end(self, opened):
        if opened:
            try:
                self.graph.end_undo()
            except Exception:
                pass              # 和 begin 配对;关不上只影响撤销的粒度

    def _warn_not_applied(self, title, failed):
        """配置对话框点了「确定」,但有设置没写到节点上:弹框列出来(无显示器的平台只进状态栏和报告区)。"""
        if not failed:
            return
        from acc_common import _HEADLESS_PLATFORMS, report_problem
        report_problem(T("「%s」有 %d 项设置没有生效:%s") % (title, len(failed), ";".join(failed)))
        if QtWidgets.QApplication.platformName() in _HEADLESS_PLATFORMS:
            return
        box = QtWidgets.QMessageBox(self)
        box.setIcon(QtWidgets.QMessageBox.Warning)
        box.setWindowTitle(T("有设置没有生效"))
        box.setText(T("「%s」的下面这些设置没有写到节点上,节点上还是原来的值:") % title)
        box.setInformativeText("\n".join(failed))
        box.exec()

    @staticmethod
    def _wrap_form_text(dlg, form, width=560):
        """让表单里的说明文字自动换行,并把对话框宽度定在 width。

        QLabel 默认不换行:一段说明有多长,对话框就被撑多宽 —— 数据 crossbar 的配置框被撑到
        1280 px,说明的后半句直接出了屏幕。只动【右列 / 整行】的 QLabel,左列的字段名不换行。
        """
        for row in range(form.rowCount()):
            for role in (QtWidgets.QFormLayout.FieldRole, QtWidgets.QFormLayout.SpanningRole):
                item = form.itemAt(row, role)
                w = item.widget() if item is not None else None
                if isinstance(w, QtWidgets.QLabel):
                    w.setWordWrap(True)
        dlg.setMinimumWidth(width)
        dlg.resize(width, dlg.sizeHint().height())

    def _cfg_cache_rows(self, form, n):
        """算子配置框:片上缓存那几行。返回 [(属性名, 下拉框)],点确定时由 _cfg_apply 写回。"""
        #   cache_combos: [(prop, kind, choices, default, combo)] —— OK 时写回。
        cache_combos = []
        cspec = getattr(type(n), "cache_spec", [])
        if cspec:
            form.addRow(QtWidgets.QLabel(T("<b>片上缓存</b>(按硬件 SRAM 资源调,独立于 Tout):")))
        for prop, label, kind, choices, default in cspec:
            cb = QtWidgets.QComboBox()
            if kind == "buf_log2bits":
                cb.addItems([c[0] for c in (choices or type(n).BUF_CHOICES)])
            else:
                cb.addItems(choices or ["1", "2", "4"])
            try:
                i = cb.findText(str(n.get_property(prop)))
                if i >= 0: cb.setCurrentIndex(i)
            except Exception: pass   # 读不出当前值:下拉停在第一项
            form.addRow(T(label), cb)        # label 来自 ops_builtin.json / custom_ops.json
            cache_combos.append((prop, cb))
        return cache_combos

    def _cfg_option_rows(self, form, n):
        """算子配置框:池化方式、ResAdd、可裁的子功能。返回 (池化下拉或 None, ResAdd 勾选或 None, [(属性名, 勾选框)])。"""
        # —— 池化方式(仅 POOL:max/min/avg)——
        pool_combo = None
        if _node_has_prop(n, "pool_method"):
            pool_combo = QtWidgets.QComboBox()
            pool_combo.addItems(["max", "min", "avg"])
            try:
                i = pool_combo.findText(str(n.get_property("pool_method")))
                if i >= 0: pool_combo.setCurrentIndex(i)
            except Exception: pass   # 读不出当前值:下拉停在第一项
            form.addRow(T("池化方式"), pool_combo)
            form.addRow("", QtWidgets.QLabel(
                T("<i>导出/驱动按此设 pooling_method:max=1(LeNet 常用) · min=0 · avg=2。</i>")))

        # —— ResAdd(仅真有 res_add 属性的算子才显示,= ConvInt8)——
        #   注意:get_property 对【不存在】的属性返回 None 而不抛异常,不能靠 try 判断;
        #     必须查节点是否真注册了该 custom property(否则每个算子都会冒出残差选项)。
        res_chk = None
        if _node_has_prop(n, "res_add"):
            res_chk = QtWidgets.QCheckBox(T("启用 ResAdd 残差加 (conv + INT8 残差)"))
            res_chk.setChecked(bool(n.get_property("res_add")))
            form.addRow("ResAdd", res_chk)

        # —— 可裁子功能复选框（subfuncs）——
        sub_chks = []
        for prop, label, macro, blk in getattr(type(n), "subfuncs", []):
            chk = QtWidgets.QCheckBox(T('保留 %s') % label)
            try: chk.setChecked(bool(n.get_property(prop)))
            except Exception: chk.setChecked(True)
            chk.setToolTip(T('取消勾选 → 导出 +define+%s 不例化 + 子图不画') % macro)
            form.addRow(T("子功能"), chk)
            sub_chks.append((prop, chk))
        return pool_combo, res_chk, sub_chks

    def _cfg_apply(self, n, op_key, tout_combo, tin_combo, win_combo, pool_combo, cache_combos, res_chk, sub_chks):
        """算子配置框点了确定:把各项写回节点,刷新节点上的说明,没写上的一起报。"""
        failed = []      # 点了「确定」却没写上去的设置:最后一起说(这些都进导出参数,悄悄丢掉 = 导出的不是用户选的)

        def put(prop, value):
            try:
                n.set_property(prop, value)
            except Exception as e:
                failed.append("%s = %s: %s" % (prop, value, e))

        _m = self._undo_macro_begin(T("配置算子「%s」") % op_key)
        if tout_combo is not None:
            put("tout", tout_combo.currentText())
        if tin_combo is not None:
            put("base_tin", tin_combo.currentText())
        put("csr_win", str(win_combo.currentData()))
        if pool_combo is not None:
            put("pool_method", pool_combo.currentText())
        for prop, cb in cache_combos:
            put(prop, cb.currentText())
        if res_chk is not None:
            put("res_add", res_chk.isChecked())
        for prop, chk in sub_chks:
            put(prop, chk.isChecked())
        try: n.refresh_config_summary()   # 只刷新本算子端口位宽 + 配置摘要(resizer 手调,不自动跟)
        except Exception: pass            # 只是节点上那行摘要文字;值已经写进属性了
        self._undo_macro_end(_m)
        #   (「接口」那一行里的位宽由 refresh_config_summary 一起刷新,见 acc_nodes)
        self._win_assignment()            # CSR 窗口冲突/越界 → 立即弹窗提醒(导出时仍会强制拦截)
        self._refresh()
        if failed:
            self._warn_not_applied(op_key, failed)
        else:
            self.statusBar().showMessage(T('✅ 已配置算子「%s」') % op_key)

    def _open_node_config(self, n):
        """算子配置对话框(像 Vivado 配 IP):选阵列 Tout 尺寸 + 可裁子功能 + ResAdd。
        改的是节点属性(tout / 各 subfunc / res_add),导出时透传给生成器。"""
        op_key = getattr(n, "op_key", "")
        title = self._node_label(n) or op_key
        dlg = QtWidgets.QDialog(self)
        dlg.setWindowTitle(T('配置算子:%s') % title)
        dlg.setMinimumWidth(420)
        form = QtWidgets.QFormLayout(dlg)
        #   OK/Cancel 先建出来(最后才放进表单):下面的联动要能把 OK 置灰。
        bb = QtWidgets.QDialogButtonBox(
            QtWidgets.QDialogButtonBox.Ok | QtWidgets.QDialogButtonBox.Cancel)
        ok_btn = bb.button(QtWidgets.QDialogButtonBox.Ok)

        header = QtWidgets.QLabel(f"<b>{title}</b>　(op_key=<code>{op_key}</code>)")
        form.addRow(header)

        # —— 阵列 Tout 尺寸(仅已参数化核)——
        tout_combo = None
        width_lbl = None
        tin_combo = None
        if getattr(type(n), "tout_configurable", False):
            tout_combo = QtWidgets.QComboBox()
            tout_combo.addItems(["8", "16", "32"])     # RTL 支持 8/16/32(TOUT_T8/16/32)
            try:
                cur = str(n.get_property("tout"))
                i = tout_combo.findText(cur)
                if i >= 0: tout_combo.setCurrentIndex(i)
            except Exception:
                pass   # 读不出当前值:下拉停在第一项
            form.addRow(T("阵列 Tout(输出并行度)"), tout_combo)
            # —— 输入并行度 base_Tin(conv 系列二维阵列;约束 base_Tin ≤ 2×Tout)——
            if getattr(type(n), "tin_configurable", False):
                tin_combo = QtWidgets.QComboBox()
                tin_combo.addItems(["8", "16", "32", "64"])  # RTL TIN_T8/16/32/64;64 需 Tout≥32(约束 base_Tin≤2×Tout),64×32 阵列上限。I8_PSUM_DW 已参数驱动=16+clog2(TIN),仅传 --tin 即正确
                try:
                    curt = str(n.get_property("base_tin"))
                    j = tin_combo.findText(curt)
                    if j >= 0: tin_combo.setCurrentIndex(j)
                except Exception:
                    pass   # 读不出当前值:下拉停在第一项
                form.addRow(T("输入并行度 base_Tin"), tin_combo)
            else:
                # matrix/elem/pool:硬件上 base_Tin 锁死=各自 Tout(matrix s_Tin=Tout / pool PL_ 宏 /
                #   elem CONV1D_Tin),无独立旋钮。仍显示一行只读 Tin 框 = Tout(跟随),让每算子都有 Tin 入口。
                tin_follow_lbl = QtWidgets.QLabel()
                tin_follow_lbl.setStyleSheet("color:#888;")
                def _upd_tin_follow():
                    tv = tout_combo.currentText() if tout_combo is not None else "—"
                    tin_follow_lbl.setText(T('= Tout（%s）\u3000<i>该核 base_Tin 跟随 Tout，无独立旋钮</i>') % tv)
                if tout_combo is not None:
                    tout_combo.currentIndexChanged.connect(lambda _=0: _upd_tin_follow())
                _upd_tin_follow()
                form.addRow(T("输入并行度 base_Tin"), tin_follow_lbl)
            width_lbl = QtWidgets.QLabel()
            # 对外 M_AXI = PER_CH_BITS × Tout(从节点取:convint8/pool=8,FP16 路=16)。base_Tin 不影响对外宽(只影响片上 SRAM 行)。
            per_ch = getattr(type(n), "PER_CH_BITS", 16)
            #   画布上各算子现在的档(用来按 export_project.resolve_tiers 那一份规则提示混合档的约束,改进清单 33)。
            _oo_now = self._op_options()
            cur_tout = {k: int(d["tout"]) for k, d in _oo_now.items() if "tout" in d}
            cur_tin = {k: int(d["base_tin"]) for k, d in _oo_now.items() if "base_tin" in d and k != op_key}
            def _upd_width():
                t = int(tout_combo.currentText())
                w = per_ch * t
                #   公共总线 = 最宽算子(生成器的 ACC_DW),所以这里不写死 128:窄的升宽接入,最宽的直通。
                note = T('加速器公共总线取画布上最宽的算子,比它窄的经 axi_width_resizer 升宽接入')
                tin_note = ""
                legal = True
                if tin_combo is not None:
                    bt = int(tin_combo.currentText())
                    #   约束是两头的:Tout ≤ base_Tin ≤ 2×Tout(与 _export 里拦截用的是同一条),对话框里就拦住。
                    legal = t <= bt <= 2 * t
                    verdict = (T("合法") if legal else
                               T("<span style='color:#c33'>非法:需 Tout ≤ base_Tin ≤ 2×Tout,即 base_Tin ∈ [%d, %d]</span>") % (t, 2 * t))
                    tin_note = "<br>" + T("片上阵列 = base_Tin %d × Tout %d") % (bt, t) + "　" + verdict
                #   混合档的约束(和导出用同一份 resolve_tiers):这里只【提示】不拦,
                #   因为逐个改算子档位的过程中必然经过中间态;真拦在导出。
                try:
                    from export_project import resolve_tiers
                    from i18n import current_lang
                    _tt = dict(cur_tout, **{op_key: t})
                    _, _, _, _errs, _notes = resolve_tiers(list(_tt), _tt, cur_tin, lang=current_lang())
                except Exception:      # 规则读不出来不影响对话框本身
                    _errs, _notes = [], []
                for _ttl, _body in _errs:
                    tin_note += "<br><span style='color:#c33'>%s</span>" % _body
                for _n in _notes[:-1]:     # 最后一条恒是「混合档:公共总线…自测台」的总说明,对话框里不重复
                    tin_note += "<br><span style='color:#c80'>%s</span>" % _n
                width_lbl.setText(T('→ 对外 M_AXI 数据宽 = %s × %s = <b>%s bit</b>（%s）%s') % (per_ch, t, w, note, tin_note))
                #   非法的阵列组合当场就不让确定,不要等到点「导出」才报。
                ok_btn.setEnabled(legal)
                ok_btn.setToolTip("" if legal else T("base_Tin 不满足 Tout ≤ base_Tin ≤ 2×Tout,先改成合法组合"))
            tout_combo.currentIndexChanged.connect(lambda _=0: _upd_width())
            if tin_combo is not None:
                tin_combo.currentIndexChanged.connect(lambda _=0: _upd_width())
            _upd_width()
            form.addRow("", width_lbl)
            if getattr(type(n), "tout_experimental", False):
                exp = QtWidgets.QLabel(T("⚠️ <b>实验性</b>:该核高 Tout 档输出未验证。"))
                exp.setStyleSheet("color:#c80;")
                form.addRow("", exp)
            form.addRow(QtWidgets.QLabel(
                T("<i>权重 BRAM 个数随 Tout 公式联动自动缩放;缓存总容量可在下方单独设。</i>")))
        else:
            form.addRow(QtWidgets.QLabel(
                T("<i>该核暂未做独立 Tout 参数化（跟全局档），阵列尺寸不可单独配。</i>")))

        cache_combos = self._cfg_cache_rows(form, n)                         # 片上缓存容量

        # —— CSR 控制窗口(所有算子都有;像 Vivado 手动分基址)——
        #   「自动」= 按画布顺序填最小空闲窗口(默认);显式 0..MAX_CTRL_WIN = 固定基址,
        #   加/删算子不漂移。冲突(和别的算子 / 算子组占的窗口撞)在这里即时提示 + 导出时强制拦截。
        #   下拉【显示】的文字过 T(),【存进节点】的值不变:csr_win 属性里存的一直是
        #     "自动" 或 "0".."15"(已有的 .quan 工程里就是这么存的),所以用 itemData 带原值。
        #   算子组(matrix / elem)和融合壳(convdw)的窗口写死在 ops_builtin.json:下拉锁住,只显示。
        fixed = fixed_ctrl_ports(op_key)
        win_combo = QtWidgets.QComboBox()
        win_combo.addItem(T("自动"), _CSR_WIN_AUTO)
        for i in range(MAX_CTRL_WIN + 1):
            win_combo.addItem(str(i), str(i))
        try:
            curw = str(n.get_property("csr_win") or _CSR_WIN_AUTO)
            i = win_combo.findData(curw)
            if i >= 0: win_combo.setCurrentIndex(i)
        except Exception:
            pass   # 读不出当前值:下拉停在第一项
        if fixed:
            win_combo.setCurrentIndex(0)
            win_combo.setEnabled(False)
        form.addRow(T("CSR 窗口"), win_combo)
        win_lbl = QtWidgets.QLabel()
        def _upd_win():
            if fixed:
                win_lbl.setText(T("= 固定窗口(算子组每个成员一个):%s") % ", ".join(
                    "%s %d (0x%08x)" % (name, w, 0x96000000 + w * 0x40000) for name, _p, w in fixed))
                win_lbl.setStyleSheet("color:#888;")
                return
            sel = str(win_combo.currentData())
            others = {kk: v for kk, v in self._op_win_explicit().items() if kk != op_key}
            if sel.isdigit():
                w = int(sel)
                clash = [kk for kk, v in others.items() if v == w]
                try:
                    keys = [kk for kk in self._selected_ops() if kk != op_key]
                    clash += sorted({kk for ww, kk, _nm in window_table(assign_ctrl_windows(keys, others))
                                     if ww == w and fixed_ctrl_ports(kk)})
                except Exception:
                    pass   # 别的算子本身就配错了:那边导出时会拦,这里只查显式冲突
                if clash:
                    win_lbl.setText(T('✗ 窗口 %s 已被「%s」占用——导出会拦截') % (w, '/'.join(clash)))
                    win_lbl.setStyleSheet("color:#c33;")
                else:
                    win_lbl.setText(T('→ CSR 基址固定 = <b>0x%08x</b>(加/删算子不漂移)') % (0x96000000 + w * 0x40000))
                    win_lbl.setStyleSheet("color:#888;")
            else:
                try:
                    keys = self._selected_ops()
                    wm = dict(others)   # 本算子按「自动」参与分配
                    wins = assign_ctrl_windows(keys, wm)
                    w = wins.get(op_key)
                    win_lbl.setText(T('= 自动分配,当前 = 窗口 %s(基址 0x%08x;随画布顺序变)') % (w, 0x96000000 + w * 0x40000))
                except Exception:
                    win_lbl.setText(T("= 自动分配(按画布顺序填最小空闲窗口)"))
                win_lbl.setStyleSheet("color:#888;")
        win_combo.currentIndexChanged.connect(lambda _=0: _upd_win())
        _upd_win()
        form.addRow("", win_lbl)

        pool_combo, res_chk, sub_chks = self._cfg_option_rows(form, n)       # 池化方式 / ResAdd / 可裁子功能

        hint = QtWidgets.QLabel(T("提示：选中算子后按 <b>X</b> 看内部子图、按 <b>Z</b> 返回。"))
        hint.setStyleSheet("color:#888;")
        form.addRow(hint)

        form.addRow(bb)
        bb.accepted.connect(dlg.accept)
        bb.rejected.connect(dlg.reject)
        self._wrap_form_text(dlg, form)

        if dlg.exec():
            self._cfg_apply(n, op_key, tout_combo, tin_combo, win_combo, pool_combo, cache_combos, res_chk, sub_chks)
