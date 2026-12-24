#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""MainWindow 的一部分 —— 导出:自包含工程(export_project)与自由原理图网表(gui/flatten)。

以 mixin 的形式并入 acc_app.MainWindow:方法通过 self 访问主窗口的画布、状态栏和其它方法。
"""
from __future__ import annotations

import json
import os
import sys

from PySide6 import QtCore, QtWidgets

from i18n import T
from acc_common import HERE, ROOT, assign_ctrl_windows, default_out_dir, remember_out_dir



def _premise_errors_of(keys, kw):
    """导出参数违反定理前提时返回 [(标题, 说明)](和 export() 自己拦的是同一个检查:export_project._premise_gate →
    models/premise_check.py,前提由 Lean 生成;自定义算子没有形式化保证又没声明 no_formal_guarantee 的也在这里拦)。"""
    import export_project as _ep
    import aivado_i18n
    from i18n import current_lang
    _lang0 = aivado_i18n.LANG
    aivado_i18n.LANG = current_lang()        # 报错文字跟着 GUI 的语言(和导出时一样)
    try:
        _ep._premise_gate(keys, kw.get("tout_tier", 8), kw.get("op_tout"), kw.get("op_tin"), kw.get("op_buf"),
                          kw.get("dram_dw", 32), kw.get("defines"), kw.get("rd_bits", 256))
    except _ep._premise_check_module().PremiseError as e:
        return [(T("定理前提不满足"), str(e))]
    finally:
        aivado_i18n.LANG = _lang0
    return []


class ExportMixin:
    """导出(混入 acc_app.MainWindow,不单独实例化)"""

    def _export_freeform(self):
        """★自由原理图捕获:把画布【拓扑】(节点+连线)直接发射成结构 RTL 网表(GUI→RTL)+ DRC。
        连什么就生成什么(节点→实例、连线→AXI 信号束、向量 xbar→片、边界节点→顶层端口)。纯 Python,无 yosys。"""
        try:
            sys.path.insert(0, os.path.join(HERE, "flatten"))
            import node_rtl_bind as NB, netlist_emit as NE
        except Exception as e:
            QtWidgets.QMessageBox.warning(self, T("自由网表"), T("加载 netlister 失败: %s") % e); return
        nodes = self.graph.all_nodes()
        if not nodes:
            QtWidgets.QMessageBox.warning(self, T("空画布"), T("请先添加节点。")); return
        path, _ = QtWidgets.QFileDialog.getSaveFileName(
            self, T("保存自由网表 (.v)"), os.path.join(default_out_dir("netlist"), "freeform_soc.v"), "Verilog (*.v)")
        if not path:
            return
        remember_out_dir("netlist", path)
        try:
            ddw = self._dram_dw(); bdw = self._bus_dw()
            ipx = NE.IPIndex(ROOT, NB.CORE_MOD_FILES)
            name = "".join(c if c.isascii() and (c.isalnum() or c == "_") else "_"
                           for c in os.path.splitext(os.path.basename(path))[0]) or "freeform_soc"
            rtl, design, skipped, warns = NB.graph_to_rtl(
                nodes, NB.default_edges_fn, ipx, name=name, default_dw=ddw, bus_dw=bdw)
            open(path, "w", encoding="utf-8", newline="").write(rtl)
        except Exception as e:
            import traceback
            QtWidgets.QMessageBox.critical(self, T("自由网表出错"), "%s\n%s" % (e, traceback.format_exc())); return
        rep = [T("⚡ 自由原理图捕获 GUI→RTL(纯 Python,无 yosys)"), "",
               T("已发射结构网表 → %s") % path,
               "  " + T("实例 %d · 边 %d · 边界端口 %d · 行 %d") % (
                   len(design["instances"]), len(design["edges"]), len(design["boundary"]), rtl.count("\n")),
               "", T("实例(节点 ↔ 实例 1:1):")]
        for i in design["instances"]:
            rep.append("  %s : %s %s" % (i["inst"], i["module"], i.get("params", {}) or ""))
        rep.append(""); rep.append(T("DRC(%d 条,未连接口=接触 CPU 基座边界或需补线):") % len(warns))
        for lvl, msg in warns:
            rep.append("  [%s] %s" % (lvl, msg))
        if skipped:
            rep.append(""); rep.append(T("跳过(目标节点未绑定 RTL 模块):"))
            for a, b, why in skipped:
                rep.append("  %s→%s: %s" % (a, b, why))
        self.report.setPlainText("\n".join(rep))
        self.statusBar().showMessage(
            T("自由网表已导出:%s(实例 %d,DRC %d 条)") % (path, len(design["instances"]), len(warns)), 12000)

    # ------------------------------------------------------------------ 导出参数(唯一一份)
    #   「导出工程」和「检查 AXI 参数」的试导出都调 _export_params,档位规则只有这一份。
    #     DSE 生成的画布另有一条:见 _set_dse_binding。
    def _export_signature(self):
        """画布上【决定导出结果】的那部分(算子、各算子选项、总线 / DRAM 宽、外设裁剪、显式 CSR 窗口)。
        「DSE → 画布」时记一份;导出时再算一份,相同 = 画布还是 DSE 摆出来的那个设计。"""
        try:
            op_opts = self._op_options()
        except Exception:
            op_opts = {}
        return json.dumps({"keys": self._selected_ops(), "op_opts": op_opts,
                           "bus_dw": self._bus_dw(), "dram_dw": self._dram_dw(), "rd_bits": self._rd_bits(),
                           "periph_cut": sorted(self._periph_cut() or []),
                           "op_win": self._op_win_explicit()}, sort_keys=True, default=str)

    def _set_dse_binding(self, model_name, export_kw, model=None):
        """「DSE → 画布」之后调用:记下 DSE 的导出参数(= `aivado generate` 用的那套)、层表和此刻的画布签名。
        层表在的话,画布没改过时导出走 `aivado generate` 那一步 write_model_record:写 model/net.json、DSE.txt、
        选择证书(selection_certificate.json + model/selection_table.txt),保证合同按层表重写(带保证级别)。"""
        self._dse_bind = {"model": str(model_name), "export": dict(export_kw), "net": model,
                          "sig": self._export_signature()}

    def _export_params(self, keys=None):
        """算出 export_project.export() 的参数。返回 dict:
             keys   —— 传给 export 的算子列表
             kw     —— 其余关键字参数(不含 dest / gen_module)
             mode   —— "dse"(画布没动过,按 DSE 那套导出,与 CLI 逐项相同)
                       | "manual"(手工画布)| "manual-diverged"(DSE 画布被改过,按手工画布导出)
             errors —— 拦截导出的问题(非空就别导出)
             note   —— 给人看的一句说明"""
        keys = list(keys if keys is not None else self._selected_ops())
        bind = getattr(self, "_dse_bind", None)
        if bind and bind.get("sig") == self._export_signature():
            kw = dict(bind["export"])
            dkeys = list(kw.pop("keys", keys))
            return {"keys": dkeys, "kw": kw, "mode": "dse", "net": bind.get("net"), "model_name": bind.get("model"),
                    "errors": _premise_errors_of(dkeys, kw),
                    "note": T("按 DSE 结果导出(模型 %s,与 aivado generate 同一套参数,含 %d 个构建宏)")
                            % (bind.get("model", "?"), len(kw.get("defines") or []))}
        errors = []
        op_opts = self._op_options()
        for msg in getattr(self, "_op_opt_problems", None) or []:
            #   读不出来的选项要拦住:按「没设」处理的话,导出的工程会悄悄用默认值。
            errors.append((T("算子选项读不出来"), msg + "\n\n" + T("这一项读不出来,导出会按默认值走,和画布上显示的不一样。请重新打开这个算子的配置对话框设一遍。")))
        # 每算子独立 Tout:从 op_opts 抽出 {op_key: tout}。
        op_tout = {k: d["tout"] for k, d in op_opts.items() if "tout" in d}
        # 每算子独立 base_Tin:从 op_opts 抽出 {op_key: base_tin}(仅 conv/convint8 有)。
        op_tin = {k: d["base_tin"] for k, d in op_opts.items() if "base_tin" in d}
        # Tout 档位:规则只有一份(export_project.resolve_tiers,改进清单第 33 项):
        #   全都一样 → 纯全局档;不一样 → 全局档取 INT8 那一族(convint8 / pool / depthwise)的档,其余算子各自 per-op 覆盖,
        #   公共总线取最宽的那个(生成器)。以前「Tout=32 不能和 8 / 16 混用」那条拦截已经不需要:
        #   有 Tin 旋钮的算子在混合档时都显式传 Tin,不再吃全局 base_Tin。
        from export_project import resolve_tiers
        from i18n import current_lang
        tout_tier, op_tout, op_tin, _terr, _tnotes = resolve_tiers(keys, op_tout, op_tin, lang=current_lang())
        errors += _terr
        # 每算子独立片上缓存:抽出所有缓存键 → 生成器 --buf(键名与 OP_LIBRARY.cache_params 对齐)。
        #   键名从注册表读(内置算子 ops_builtin.json 的 gen.cache_params,例 MX 的 mx_rows / mx_kmax),不在这里写死一份:
        #   写死的时候新加的旋钮会被悄悄丢掉、导出按默认走。
        _CACHE_KEYS = {"dat_buf_log2bits", "dat_bram_num", "wt_buf_log2bits", "filter_wt_max_num"}
        try:
            with open(os.path.join(HERE, "ops_builtin.json"), encoding="utf-8") as _f:
                for _k, _e in json.load(_f).items():
                    if not _k.startswith("__"):
                        _CACHE_KEYS |= set(((_e.get("gen") or {}).get("cache_params") or {}).keys())
                        #   只走宏的旋钮(GEMM / 卷积的权重装载位宽:例化参数还没有,export 按 cache_macros 写成宏)
                        _CACHE_KEYS |= set(((_e.get("gen") or {}).get("cache_macros") or {}).keys())
        except (OSError, ValueError) as _e:
            errors.append((T("读不出算子注册表"), str(_e)))
        op_buf = {}
        for k, d in op_opts.items():
            b = {kk: d[kk] for kk in _CACHE_KEYS if kk in d}
            if b: op_buf[k] = b
        # per-op CSR 窗口:先按同一分配器校验(重复/越界 → 拦截),再把【显式项】传导出。
        #   全「自动」= 不传;export 内部同一分配器补齐自动项,写进本工程的 acc_addr_map.h(驱动源文件不改写,窗口号都从它取)。
        try:
            assign_ctrl_windows(keys, self._op_win_explicit())
        except ValueError as e:
            errors.append((T("CSR 窗口配置非法"), str(e)))
        kw = dict(op_opts=op_opts, tout_tier=tout_tier, op_tout=op_tout, op_tin=op_tin, op_buf=op_buf,
                  # SoC 统一总线宽 BUS_DW = 数据 crossbar 节点的 data_dw;DRAM_DW = DRAM 节点的 dram_dw。
                  bus_dw=self._bus_dw(), dram_dw=self._dram_dw(), rd_bits=self._rd_bits(),
                  periph_cut=self._periph_cut(), op_win=self._op_win_explicit())
        errors += _premise_errors_of(keys, kw)
        if bind:
            return {"keys": keys, "kw": kw, "mode": "manual-diverged", "errors": errors,
                    "note": T("画布在「DSE → 画布」之后改过(模型 %s),按手工画布导出:"
                              "DSE 选的构建宏不再写进工程") % bind.get("model", "?") + "".join("\n" + n for n in _tnotes)}
        return {"keys": keys, "kw": kw, "mode": "manual", "errors": errors,
                "note": T("按画布导出(手工设计)") + "".join("\n" + n for n in _tnotes)}

    @staticmethod
    def _premise_note(keys, ep):
        """导出成功的弹窗里:没有形式化保证的自定义算子要说出来(README 和报告区里也有)。"""
        try:
            import export_project as _ep
            res = _ep._premise_check_module().check_export(keys, **{k: v for k, v in ep["kw"].items()
                                                                    if k in ("tout_tier", "op_tout", "op_tin", "op_buf",
                                                                             "dram_dw", "defines", "rd_bits")})
        except Exception:
            return ""
        unv = res.unverified()
        if not unv:
            return ""
        return "\n\n" + T("⚠ 没有形式化保证的算子(登记里写了 no_formal_guarantee):") + " " + ", ".join(k for k, _ in unv)

    #   导出树里最深的文件相对导出目录有多长(量过:10 个模型都是 78 个字符,
    #   rtl/shared_fp/FP16FP16_mac_21ACC/input_processing/…),留点余量
    _EXPORT_DEPTH = 90
    _WIN_MAX_PATH = 259

    @staticmethod
    def _long_paths_enabled():
        if sys.platform != "win32":
            return True
        try:
            import winreg
            k = winreg.OpenKey(winreg.HKEY_LOCAL_MACHINE, r"SYSTEM\CurrentControlSet\Control\FileSystem")
            return bool(winreg.QueryValueEx(k, "LongPathsEnabled")[0])
        except OSError:
            return False

    def _fit_export_path(self, parent, dest, keys):
        """Windows 没开长路径时,路径超过 259 个字符,导出到一半就 WinError 3。
        导出目录名随算子数变长(7 个算子时 60 多个字符),父目录稍深就撞上。
        先算一下:放不下就提议换短名字 aivado_export_<N>ops;还放不下就说清楚、不导出。返回最终 dest 或 None。"""
        if self._long_paths_enabled() or len(dest) + 1 + self._EXPORT_DEPTH <= self._WIN_MAX_PATH:
            return dest
        short = os.path.join(parent, "aivado_export_%dops" % len(keys))
        if len(short) + 1 + self._EXPORT_DEPTH <= self._WIN_MAX_PATH:
            r = QtWidgets.QMessageBox.question(
                self, T("导出路径太长"),
                T("导出目录 %s\n里最深的文件会超过 Windows 的 259 字符路径上限(本机没开长路径),导出会中途失败。\n\n"
                  "改用短一点的文件夹名 %s 吗?") % (dest, os.path.basename(short)),
                QtWidgets.QMessageBox.Yes | QtWidgets.QMessageBox.Cancel, QtWidgets.QMessageBox.Yes)
            return short if r == QtWidgets.QMessageBox.Yes else None
        QtWidgets.QMessageBox.warning(
            self, T("导出路径太长"),
            T("所选位置 %s 太深:导出树里最深的文件会超过 Windows 的 259 字符路径上限(本机没开长路径)。\n\n"
              "请选一个浅一点的目录(比如 C:\\work),或者在 Windows 里打开长路径支持。") % parent)
        return None

    @staticmethod
    def _write_selection_record(dest, ep):
        """按 DSE 结果导出(画布没改过、层表在)时:和 `aivado generate` 同一个 dse_to_build.write_model_record —— 写层表、DSE 结论、
        选择证书,保证合同按层表重写,带 DSE 选择的保证级别(cost-checked / trusted-cost)。手工画布 / 改过的画布没有选择可证,
        合同里 selection_assurance 是 none,原因写明「GUI export … hardware-only」。返回给摘要的一行。"""
        if ep.get("mode") != "dse" or not ep.get("net"):
            return T("选择证书:无(手工画布 / 改过的画布不是 DSE 的选择;保证合同写明 no selection certificate (GUI export))")
        import contextlib
        import io
        import dse_to_build
        with contextlib.redirect_stdout(io.StringIO()):
            dse_to_build.write_model_record(ep["net"], "GUI: DSE -> canvas (%s)" % ep.get("model_name", "?"), dest)
        try:
            with open(os.path.join(dest, "assurance_contract.json"), encoding="utf-8") as f:
                lvl = json.load(f)["selection_assurance"]["level"]
        except (OSError, ValueError, KeyError):
            lvl = "?"
        return T("选择证书:selection_certificate.json + model/selection_table.txt;保证级别 %s(和 aivado generate 同一份)") % lvl

    def _export_summary(self, dest, keys, ep):
        """报告区最上面的摘要(当前语言):导到哪、什么算子、走的哪套参数、多少文件、接下来跑什么。
        详细日志(export_project 打的,几百行)附在摘要后面,语言跟 GUI 走(见 _export 里设 aivado_i18n.LANG 那几行)。"""
        n_files = sum(len(fs) for _, _, fs in os.walk(dest))
        runs = sorted(f for f in os.listdir(dest) if f.startswith("run_") and f.endswith(".sh"))
        kw = ep.get("kw") or {}
        lines = [T("=== 导出摘要 ==="),
                 T("目录:%s") % dest,
                 T("算子:%s") % ", ".join(keys),
                 ep["note"],
                 T("阵列档 tout_tier=%s · DRAM_DW=%s · %d 个文件") % (kw.get("tout_tier"), kw.get("dram_dw"), n_files),
                 T("接下来(在 WSL / Linux 里,进这个目录):"),
                 "  " + T("bash run_sim.sh all      # 仿真:每个算子跑一遍,对 golden"),
                 "  " + T("bash fpga/zcu102/scripts/run_stage2.sh   # ZCU102 出 bit(要 Vivado)")]
        others = [r for r in runs if r != "run_sim.sh"]
        if others:
            lines.append("  " + T("其它脚本:%s") % " ".join(others))
        return "\n".join(lines)

    def _export(self):
        """全量导出 + 按功能分类:生成一个自包含、可独立编译的工程文件夹。"""
        if self._subview_op is not None:
            self._exit_subview()        # 子图里导出:先回主体工程(导出的是 SoC 画布)
        keys = self._selected_ops()
        if not keys:
            QtWidgets.QMessageBox.warning(self, T("空画布"), T("请先添加 IP 节点。")); return
        try:
            ep = self._export_params(keys)
        except Exception as e:
            QtWidgets.QMessageBox.critical(self, T("导出失败"), T("收集导出参数失败:%s") % e); return
        if ep["errors"]:
            title, msg = ep["errors"][0]
            QtWidgets.QMessageBox.warning(self, title, msg)
            return
        if ep["mode"] == "manual-diverged":
            #   DSE 画布被改过:说清楚这次导出【不是】DSE 那套,让人决定(默认继续)。
            r = QtWidgets.QMessageBox.question(
                self, T("画布已偏离 DSE 结果"),
                ep["note"] + "\n\n" + T("继续按当前画布导出?(要 DSE 那套,重新点 DSE → 生成画布)"),
                QtWidgets.QMessageBox.Yes | QtWidgets.QMessageBox.Cancel, QtWidgets.QMessageBox.Yes)
            if r != QtWidgets.QMessageBox.Yes:
                return
        keys = ep["keys"]
        #   有「必须修」的错误就不导出(画布和导出物会对不上);警告不拦。
        try:
            _errs, _warns, _oks = self._axi_findings(probe_export=False)
        except Exception as e:
            QtWidgets.QMessageBox.critical(self, T("导出失败"), T("导出前的检查没能跑完:%s") % e); return
        if _errs:
            self._show_axi_report(_errs, _warns, _oks, blocked_export=True)
            return
        parent = QtWidgets.QFileDialog.getExistingDirectory(
            self, T("选择导出目录(空目录直接写进去;已有内容的目录会在其下新建一个子文件夹)"), default_out_dir("export"))
        if not parent:
            return
        remember_out_dir("export", parent)
        #   选的目录是空的:就导出到它里面(和 `aivado generate <目录>` 一样)。
        #   目录里已经有东西时另建子文件夹 qsoc_axi_export_<算子>/,免得和别的文件混在一起。
        try:
            empty = not os.listdir(parent)
        except OSError:
            empty = False                                   # 列不出来(权限):按非空处理,下面写不进去时会报
        dest = parent if empty else os.path.join(parent, "qsoc_axi_export_" + "_".join(keys))
        dest = self._fit_export_path(parent, dest, keys)
        if dest is None:
            return
        #   目标目录已存在时问一声:清空重导,或者取消(静默合并的话,上一次导出留下的文件会和新的混在一棵树里)。
        if os.path.isdir(dest) and os.listdir(dest):
            box = QtWidgets.QMessageBox(self)
            box.setIcon(QtWidgets.QMessageBox.Warning)
            box.setWindowTitle(T("导出目录已存在"))
            box.setText(T("目录已经有内容:\n%s") % dest)
            box.setInformativeText(T("直接导出会和上一次的文件混在一起。先清空这个目录再导出吗?"))
            wipe = box.addButton(T("清空后导出"), QtWidgets.QMessageBox.DestructiveRole)
            box.addButton(T("取消"), QtWidgets.QMessageBox.RejectRole)
            box.exec()
            if box.clickedButton() is not wipe:
                return
            try:
                from acc_common import _rmtree_force
                _rmtree_force(dest)
            except Exception as e:
                QtWidgets.QMessageBox.critical(self, T("导出失败"), T("清空目录失败:%s") % e)
                return
        self.report.setPlainText(
            T("导出工程到:\n%s\n\n全量拷贝 RTL + CPU/SoC + MCU 裸机 + 仿真环境,"
              "按功能分类摆放,请稍候…") % dest)
        QtWidgets.QApplication.processEvents()
        try:
            sys.path.insert(0, HERE)
            import export_project
            #   导出器的详细日志有中英两套(export_project 里两参数的 T),跟着 GUI 当前语言走;
            #     导完恢复原值,不影响同一进程里别的命令行输出。
            import aivado_i18n
            from i18n import current_lang
            _lang0 = aivado_i18n.LANG
            aivado_i18n.LANG = current_lang()
            QtWidgets.QApplication.setOverrideCursor(QtCore.Qt.WaitCursor)
            try:
                txt = export_project.export(keys, dest, gen_module="aivado_acc_flat", **ep["kw"])
            finally:
                aivado_i18n.LANG = _lang0
                QtWidgets.QApplication.restoreOverrideCursor()
            txt = (self._export_summary(dest, keys, ep) + "\n" + self._write_selection_record(dest, ep) + "\n\n"
                   + T("—— 导出器的详细日志 ——") + "\n" + txt)
            # 画布上的 AXI 位宽转换器 IP(axi_width_resizer)节点:汇总进报告。
            #   生成的 common_axi_interconnect 已对每路自动插 resizer;此处把用户拖放/配置的
            #   converter 列出,确认"哪条通路 S_DW→M_DW 转换"与意图一致(可视化 + 文档)。
            rsz = [nd for nd in self.graph.all_nodes() if getattr(type(nd), "is_axi_resizer", False)]
            if rsz:
                txt += "\n\n" + T("=== AXI 位宽转换器 IP(axi_width_resizer)===") + "\n"
                for nd in rsz:
                    tn = type(nd)
                    if getattr(tn, "is_cpu_upsizer", False):   # u_cpu_upsizer:32 → DRAM_DW(宽路)
                        s, m = 32, nd.m_dw()
                    elif getattr(tn, "is_dma_wide", False):    # u_dma_wide:128 → DRAM_DW(宽路)
                        s, m = self.BUS_DW, nd.m_dw()
                    else:                                      # per-op / wrapper resizer:S_DW → 128
                        try: s = int(nd.get_property("s_dw"))
                        except Exception: s = self.BUS_DW
                        m = self.BUS_DW   # =128
                    mode = (T("直通") if s == m else T("下采") if s > m else T("上采"))
                    txt += f"  · {self._node_label(nd)[:44]:44s} {s}b → {m}b  ({mode})\n"
                txt += "  " + T("注:互联(common_axi_interconnect)已对每路算子按位宽自动插 resizer;\n"
                         "      拖放此 IP 用于显式标注/确认转换路径,实际 RTL 由互联生成。\n"
                         "      宽路件(u_cpu_upsizer/u_dma_wide)= 方案② DRAM_DW>32,在 biriscv_soc/wrapper generate 内。\n")
            self.report.setPlainText(txt)
            self.statusBar().showMessage(T('📦 已导出: %s') % dest)
            QtWidgets.QMessageBox.information(
                self, T("导出成功"),
                T('已导出自包含工程到:\n'
                  '  %s\n'
                  '\n'
                  '目录分类:\n'
                  '  rtl/interconnect  顶层+双crossbar+wrapper\n'
                  '  rtl/op_<算子>     每算子一文件夹(含专用MCIF)\n'
                  '  rtl/shared_*      共享浮点/公共件\n'
                  '  rtl/cpu_soc       CPU+SoC\n'
                  '  mcu_sw/           MCU 裸机\n'
                  '  sim/              仿真环境\n'
                  '\n'
                  '进该目录跑:bash run_sim.sh') % dest + self._premise_note(keys, ep))
        except Exception as e:
            #   失败要看得见、查得动:弹窗(报告区在屏幕下沿,很容易没注意到),并附堆栈(消息常常只是个 KeyError 的键名)。
            import traceback
            tb_text = traceback.format_exc()
            self.report.appendPlainText("\n" + T("❌ 导出失败: %s") % e + "\n\n" + tb_text)
            self.statusBar().showMessage(T("❌ 导出失败"))
            box = QtWidgets.QMessageBox(self)
            box.setIcon(QtWidgets.QMessageBox.Critical)
            box.setWindowTitle(T("导出失败"))
            box.setText(T("导出工程失败:%s: %s") % (type(e).__name__, e))
            box.setInformativeText(T("目标目录:%s\n完整堆栈在「显示详情」里,也已写到下方的报告区。") % dest)
            box.setDetailedText(tb_text)
            box.exec()
