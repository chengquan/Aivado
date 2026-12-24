#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""DSE(设计空间探索)窗口 —— models/dse.py 的图形前端。
"""
from __future__ import annotations

import copy
import json
import os

from PySide6 import QtCore, QtGui, QtWidgets

from i18n import T
from acc_theme import Theme, _app_stylesheet



class DSEDialog(QtWidgets.QDialog):
    """设计空间探索(DSE)窗口 —— models/dse.py 的图形前端。

    扫 PE 阵列 Tout/Tin × buffer × DRAM_DW × 复用方案,逐层挑 latency 最优;
    结果 = 汇总卡片 + 逐层最优表 + 逐层 latency 条形图。样式沿用 Theme(与主界面一致)。
    cost model 是解析式(忠于 convint8,已对板级计数器校准),秒级扫完出 top-N。
    """

    def __init__(self, parent=None):
        super().__init__(parent)
        self.setWindowTitle(T("Aivado — 设计空间探索"))
        self.resize(1080, 740)
        self.setStyleSheet(_app_stylesheet())
        self._model = None
        self._model_name = "(none)"
        self._build_ui()
        self._load_example_model()

    # ---------------- UI 骨架 ----------------
    def _build_ui(self):
        root = QtWidgets.QVBoxLayout(self)
        root.setContentsMargins(0, 0, 0, 0); root.setSpacing(0)

        bar = QtWidgets.QWidget(); bar.setStyleSheet("background:%s;" % Theme.BAR)
        hb = QtWidgets.QHBoxLayout(bar); hb.setContentsMargins(10, 8, 10, 8); hb.setSpacing(8)
        btn_json = QtWidgets.QPushButton(T("📂 载入模型 JSON…")); btn_json.clicked.connect(self._load_json)
        btn_ex = QtWidgets.QPushButton(T("MNIST 示例")); btn_ex.clicked.connect(self._load_example_model)
        self.model_lbl = QtWidgets.QLabel("—")
        self.model_lbl.setStyleSheet("color:%s; font-weight:600;" % Theme.ACCENT_D)
        freq = QtWidgets.QLabel(T("解析成本模型 · SoC"))
        freq.setStyleSheet("color:%s; font-size:11px;" % Theme.TEXT_DIM)
        # SoC 频率【可调】(cyc→µs 换算用)。默认 100MHz = 真板时钟(所有 bit 都 100MHz);
        #   改它 = 换 cyc→µs 的显示刻度,立即重算(注:绝对 µs 是解析估算,主要用于相对比较)。
        self.freq_mhz = QtWidgets.QSpinBox(); self.freq_mhz.setRange(1, 1000)
        self.freq_mhz.setValue(100); self.freq_mhz.setSuffix(" MHz")
        self.freq_mhz.setToolTip(T("SoC 时钟频率(cyc→µs 换算);默认 100MHz=真板。改动即重算。"))
        self.freq_mhz.valueChanged.connect(lambda *_: self._model and self._run())
        run = QtWidgets.QPushButton(T("▶ 运行 DSE")); run.setObjectName("primary"); run.clicked.connect(self._run)
        gen = QtWidgets.QPushButton(T("⚙ 生成 → 画布")); gen.clicked.connect(self._gen_to_canvas)
        gen.setToolTip(T("按 ZCU102 预算选最优阵列 → 在主画布摆出对应 SoC(算子+resizer+crossbar+CPU),可直接导出工程"))
        hb.addWidget(btn_json); hb.addWidget(btn_ex); hb.addWidget(self.model_lbl)
        hb.addStretch(); hb.addWidget(freq); hb.addWidget(self.freq_mhz); hb.addWidget(run); hb.addWidget(gen)
        root.addWidget(bar)

        body = QtWidgets.QWidget(); bl = QtWidgets.QHBoxLayout(body)
        bl.setContentsMargins(0, 0, 0, 0); bl.setSpacing(0)
        bl.addWidget(self._build_side())
        self.results_host = QtWidgets.QWidget()
        self.results_layout = QtWidgets.QVBoxLayout(self.results_host)
        self.results_layout.setContentsMargins(12, 11, 12, 12); self.results_layout.setSpacing(10)
        scroll = QtWidgets.QScrollArea(); scroll.setWidgetResizable(True)
        scroll.setWidget(self.results_host)
        scroll.setStyleSheet("background:%s;" % Theme.PANEL2)
        bl.addWidget(scroll, 1)
        root.addWidget(body, 1)
        self._placeholder()

    def _build_side(self):
        side = QtWidgets.QFrame(); side.setFixedWidth(258)
        side.setStyleSheet("background:%s; border-right:1px solid %s;" % (Theme.PANEL, Theme.BORDER))
        v = QtWidgets.QVBoxLayout(side); v.setContentsMargins(11, 11, 11, 11); v.setSpacing(9)
        v.addWidget(self._grp(T("PE 阵列 — Tout")))
        row, self.tout_btns = self._chips([8, 16, 32]); v.addWidget(row)
        v.addWidget(self._grp("base_Tin"))
        #   64 = 64×32 矩形阵列(Tout=32 时 Tin 可到 2×Tout)。要有它,这个窗口才搜得到命令行给 VGG16 选的 Tin=64。
        row, self.tin_btns = self._chips([16, 32, 64]); v.addWidget(row)
        hint = QtWidgets.QLabel(T("约束:Tout ≤ Tin ≤ 2×Tout"))
        hint.setStyleSheet("color:%s; font-size:10px;" % Theme.TEXT_DIM); v.addWidget(hint)
        v.addWidget(self._grp(T("片上缓存 (KB)")))
        row, self.buf_btns = self._chips([64, 128, 256]); v.addWidget(row)
        v.addWidget(self._grp("DRAM_DW"))
        row, self.ddw_btns = self._chips([32, 64, 128, 256]); v.addWidget(row)
        from mem_path import MEM_PATH_DSE
        _mem = QtWidgets.QLabel(T(MEM_PATH_DSE)); _mem.setWordWrap(True)
        _mem.setFixedWidth(258 - 2 * 11 - 4)   # 侧栏定宽 258、左右边距 11:不定宽时折行按宽一点的宽度算,右边被切掉几个像素
        _mem.setStyleSheet("color:%s; font-size:10px;" % Theme.TEXT_DIM); v.addWidget(_mem)
        v.addWidget(self._grp(T("复用方案")))
        self.reuse_cbs = {}
        for name in ("no-reuse", "weight-stationary", "input-stationary", "both-stationary"):
            cb = QtWidgets.QCheckBox(name); cb.setChecked(True)
            self.reuse_cbs[name] = cb; v.addWidget(cb)
        v.addWidget(self._grp(T("报告")))
        tn = QtWidgets.QWidget(); tnh = QtWidgets.QHBoxLayout(tn); tnh.setContentsMargins(0, 0, 0, 0)
        tnh.addWidget(QtWidgets.QLabel(T("每层前 N 名:")))
        self.topn = QtWidgets.QSpinBox(); self.topn.setRange(1, 5); self.topn.setValue(3)
        tnh.addWidget(self.topn); tnh.addStretch(); v.addWidget(tn)
        v.addStretch()
        return side

    def _grp(self, text):
        lab = QtWidgets.QLabel(text)
        lab.setStyleSheet("color:%s; font-weight:700; font-size:10px; letter-spacing:.3px;" % Theme.ACCENT_D)
        return lab

    def _chips(self, values):
        w = QtWidgets.QWidget(); h = QtWidgets.QHBoxLayout(w)
        h.setContentsMargins(0, 0, 0, 0); h.setSpacing(5)
        qss = ("QToolButton{background:#ffffff;border:1px solid %s;border-radius:11px;"
               "padding:3px 12px;color:%s;}"
               "QToolButton:checked{background:#dcebfa;border-color:%s;color:%s;font-weight:600;}"
               ) % (Theme.LINE, Theme.TEXT_DIM, Theme.ACCENT, Theme.ACCENT_D)
        btns = {}
        for val in values:
            b = QtWidgets.QToolButton(); b.setText(str(val)); b.setCheckable(True); b.setChecked(True)
            b.setStyleSheet(qss); h.addWidget(b); btns[val] = b
        h.addStretch()
        return w, btns

    # ---------------- 模型加载 ----------------
    def _load_example_model(self):
        import copy, dse
        self._model = copy.deepcopy(dse.EXAMPLE)
        self._model_name = self._model.get("name", "example")
        self._set_model_label()
        self._invalidate_results()

    def _load_json(self):
        path, _ = QtWidgets.QFileDialog.getOpenFileName(
            self, T("载入模型 JSON"), "", "JSON (*.json);;All files (*)")
        if not path:
            return
        try:
            from acc_common import read_json_file
            m = read_json_file(path)                          # 带 BOM 的 UTF-8 也认;出错时是一句人话,不是异常原文
            if not isinstance(m, dict) or "layers" not in m:
                raise ValueError(T("模型 JSON 要有 layers 列表(见 dse.py --example)"))
            #   和命令行 `aivado dse` 同一套层表检查(结构不对、缺字段、尺寸为 0 或负数),
            #   同一份层表两边要么都拒绝、要么都算。检查的说明文字跟 GUI 当前的语言走。
            import dse  # noqa: F401  (把 models/ 放进 sys.path)
            import aivado_i18n
            import check_config
            import i18n as _gi
            _keep = aivado_i18n.LANG
            try:
                aivado_i18n.LANG = "en" if _gi.current_lang() == "en" else "zh"
                bad = check_config.check_net(m)
            finally:
                aivado_i18n.LANG = _keep
            if bad:
                raise ValueError("\n".join("[%s] %s" % f for f in bad[:12]))
            self._model = m
            self._model_name = m.get("name", os.path.basename(path))
            self._set_model_label()
            self._invalidate_results()
        except Exception as e:
            QtWidgets.QMessageBox.warning(self, T("载入失败"), str(e))

    def _set_model_label(self):
        n = len(self._model.get("layers", [])) if self._model else 0
        self.model_lbl.setText(T("%s · %d 层") % (self._model_name, n))

    # ---------------- 运行 DSE ----------------
    def _run(self):
        """Run 按钮。dse 里的说明文字(装不下的原因、精度候选的排除理由、MX 档的标注……)是 dse 算的时候
        就按 aivado_i18n.LANG 生成、存进结果里的,渲染时再切语言已经晚了 —— 所以整段计算 + 渲染都跟 GUI 当前的语言走
        (GUI 检查 g15 的 G2:英文界面的 DSE 窗口里不许有中文)。"""
        import dse  # noqa: F401  (把 scripts/ 放进 sys.path,aivado_i18n 在那里)
        import aivado_i18n
        import i18n as _gi
        _keep = aivado_i18n.LANG
        aivado_i18n.LANG = "en" if _gi.current_lang() == "en" else "zh"
        try:
            self._run_in_lang()
        finally:
            aivado_i18n.LANG = _keep

    def _run_in_lang(self):
        if not self._model:
            QtWidgets.QMessageBox.warning(self, "DSE", T("先载入一个模型。")); return
        touts = sorted(v for v, b in self.tout_btns.items() if b.isChecked())
        tins = sorted(v for v, b in self.tin_btns.items() if b.isChecked())
        bufs_kb = sorted(v for v, b in self.buf_btns.items() if b.isChecked())
        ddws = sorted(v for v, b in self.ddw_btns.items() if b.isChecked())
        reuse_sel = set(n for n, cb in self.reuse_cbs.items() if cb.isChecked())
        if not (touts and tins and bufs_kb and ddws and reuse_sel):
            QtWidgets.QMessageBox.warning(self, "DSE", T("每组至少选一个。")); return
        if not any(t <= ti <= 2 * t for t in touts for ti in tins):
            QtWidgets.QMessageBox.warning(self, "DSE", T("没有合法的 Tout/Tin 组合(要 Tout ≤ Tin ≤ 2×Tout)。")); return
        import dse
        dse.SOC_FREQ_HZ = self.freq_mhz.value() * 1_000_000   # 面板可调频率 → cyc→µs 换算(不再写死 25MHz)
        bufs = [kb * 1024 for kb in bufs_kb]
        save = (dse.TOUT_CHOICES, dse.TIN_CHOICES, dse.BUF_CHOICES,
                dse.DRAM_DW_CHOICES, dse.reuse_options)
        try:
            dse.TOUT_CHOICES = touts; dse.TIN_CHOICES = tins
            dse.BUF_CHOICES = bufs; dse.DRAM_DW_CHOICES = ddws
            _orig = save[4]
            dse.reuse_options = (lambda layer, prev, _o=_orig, _s=reuse_sel:
                                 [r for r in _o(layer, prev) if r[0] in _s])
            per_layer = dse.explore(self._model, topn=self.topn.value())
            if any(not pl["cands"] for pl in per_layer):
                raise ValueError(T("所选搜索空间里有的层一个合法配置都没有。"))
            unified = self._unified(per_layer, touts, tins, bufs, ddws)
        except Exception as e:
            self._invalidate_results()               # 没算成:不要让上一次(可能是另一个模型)的结果留在那儿
            QtWidgets.QMessageBox.warning(self, T("DSE 失败"), str(e)); return
        finally:
            (dse.TOUT_CHOICES, dse.TIN_CHOICES, dse.BUF_CHOICES,
             dse.DRAM_DW_CHOICES, dse.reuse_options) = save
        #   和命令行 `aivado dse` 同一个函数、同一套平台常量算出来的结论(不受左侧勾选的范围影响),渲染时放第一张卡。
        try:
            self._cli_ub = dse.unified_best(self._model, per_layer)
        except Exception:
            self._cli_ub = None
        try:
            self._render(per_layer, unified)
        except Exception as e:                      # 渲染出错也要让用户看到,不能点了 Run 没有任何反应
            self._invalidate_results()
            QtWidgets.QMessageBox.warning(self, T("DSE 失败"), "%s: %s" % (type(e).__name__, e))

    def _gen_to_canvas(self):
        """★DSE→工程 桥:按 ZCU102 预算选最优阵列 + 算子清单 → 在主画布摆出对应 SoC(可直接导出)。
        用 models/dse_to_build.canvas_config(与 6 个板验样例对齐:CNN 32×32/convint8+pool,
        transformer 16×16/matrix+elem),调主窗口 _load_example 建整套数据通路。"""
        if not self._model:
            QtWidgets.QMessageBox.warning(self, T("生成"), T("先载入一个模型。")); return
        try:
            import dse_to_build
            cfg = dse_to_build.canvas_config(self._model)
            #   导出参数与 `aivado generate` 用同一个函数取(Tin、tout_tier、整套构建宏),画布上摆的只是它的可视化;
            #     从画布反推会丢掉 Tin 和宏,GUI 导出的工程就和命令行的不一样。
            exp_kw = dse_to_build.export_kwargs(self._model)
        except Exception as e:
            QtWidgets.QMessageBox.warning(self, "Generate", T("DSE→config 桥失败: %s") % e); return
        parent = self.parent()
        if parent is None or not hasattr(parent, "_load_example"):
            QtWidgets.QMessageBox.warning(self, "Generate", T("找不到主画布(无 _load_example).")); return
        if hasattr(parent, "_confirm_discard") and not parent._confirm_discard():
            return                      # 主画布上有没保存的修改,用户选了取消
        try:
            tin_map = {k: int(cfg["tin"]) for k in cfg["keys"]} if cfg.get("tin") else None
            parent._load_example(cfg["keys"], tout_map=cfg["tout_map"], dram_dw=cfg["dram_dw"],
                                 tin_map=tin_map)
            #   DSE 生成的画布是一份【还没存过的新设计】:不沿用之前打开的工程路径
            #   (否则下面那个「保存」会悄悄覆盖掉原工程),并且算未保存。
            parent._project_path = None
            parent._touched = True
            parent._update_title()
            if hasattr(parent, "_set_dse_binding"):
                #   层表也交过去:导出时按它写选择证书 + 保证级别(和 aivado generate 同一个 write_model_record,改进清单第 67 条)
                parent._set_dse_binding(self._model_name, exp_kw, model=copy.deepcopy(self._model))
        except Exception as e:
            QtWidgets.QMessageBox.warning(self, "Generate", T("建画布失败: %s") % e); return
        #   阵列说明:Tin≠Tout(VGG16 的 64×32)时要把两维都说出来,别印成 32×32
        arr = ("%d×%d" % (cfg["tout"], cfg["tout"]) if int(cfg.get("tin") or cfg["tout"]) == int(cfg["tout"])
               else "base_Tin %d × Tout %d" % (int(cfg["tin"]), int(cfg["tout"])))
        try:
            parent.statusBar().showMessage(
                T("DSE→画布: %s %s, 算子 %s, DRAM_DW=%d — 可直接导出工程(与 aivado generate 同一套参数)")
                % (cfg["family"], arr, cfg["keys"], cfg["dram_dw"]), 10000)
            parent.raise_(); parent.activateWindow()
        except Exception:
            pass                                # 只是状态栏的一行字和把主窗口提到前面;画布已经生成,不值得为它报错
        self.close()   # 先关 DSE 窗 → 主画布露出来给用户检查
        # DSE 建完画布 → 顺手问是否存成 .quan 画布存档(不强制:想先检查画布就点「稍后」,之后随时「文件▾→保存」)。
        try:
            box = QtWidgets.QMessageBox(parent)
            box.setWindowTitle(T("保存画布存档"))
            box.setIcon(QtWidgets.QMessageBox.Question)
            box.setText(T("✅ 已按 DSE 结果生成画布:%s %s,算子 %s。")
                        % (cfg["family"], arr, cfg["keys"]))
            box.setInformativeText(T("检查无误后要保存为 .quan 画布存档吗?\n(想先检查画布就点「稍后」,之后随时「文件 ▾ → 保存」)"))
            save_btn = box.addButton(T("💾 保存为 .quan…"), QtWidgets.QMessageBox.AcceptRole)
            box.addButton(T("稍后(我先看看)"), QtWidgets.QMessageBox.RejectRole)
            box.setDefaultButton(save_btn)
            box.exec()
            if box.clickedButton() is save_btn and hasattr(parent, "_save_project"):
                parent._save_project()          # 打开 .quan 保存对话框(你选位置)
        except Exception as e:
            #   画布已经生成了,出错的只是「顺手存一份」这一步:说出来,让人知道画布还没存。
            from acc_common import report_problem
            report_problem(T("「保存画布存档」这一步出错,画布还没有保存"), e)

    def _min_dram_dw(self, tout):
        """这个 Tout 下 DRAM_DW 的下界。一笔突发是 `AXI_BURST_LEN`(128) 拍,
        窄侧拍数 = 一笔字节数/(DRAM_DW/8);**AXI 的 ARLEN/AWLEN 只有 8 位 = 最多 256 拍**,
        超了 `axi_width_resizer` 会**静默截断**,上下游长度对不上、算子饿死而一点错都不报
        (踩坑总账 §9.43)。包络:`DRAM_DW >= 4*Tout`(INT8)/ `>= 8*Tout`(FP16)。"""
        import dse
        return (8 if dse.model_precision(self._model) == "fp16" else 4) * tout

    def _buildable(self, tout, tin, dram_dw=None):
        """这档硬件**建得出来吗** → (True/False/None, 原因)。None = 判不了,就别下断言。

        前两道与 `dse_to_build.pick()` 用的**完全相同**,所以这张卡会和同一条工具栏上的
        「⚙ Generate → Canvas」对上:
          ① 该模型在这个 Tout 下允许这个 Tin —— `tin_tunable` 为假的模型(**所有 transformer**)
             根本没有 base_Tin 旋钮,只能 Tin=Tout。左侧面板的 base_Tin 芯片是**无条件**列出
             16/32 的,不看模型有没有这个旋钮;
          ② 过 ZCU102 资源预算(Tin 也要过 —— Tin=64 的阵列实测比 Tin=32 贵 21K LUT)。
        第三道是 DSE 后端**整个搜索空间里都没有**的那条:
          ③ `DRAM_DW` 的 ARLEN 下界(见 `_min_dram_dw`)。
             `scripts/check_axi_param_consistency.py` 已经在**入库的 build tcl** 上把着这条,
             但 `dse.DRAM_DW_CHOICES` 是无条件的 [32,64,128,256] ⇒ 这张卡原本能推荐一个
             **建出来就饿死**的组合(逐层表里至今还能看到 Tout32 配 DRAM_DW=32)。
        """
        import dse
        cache = self.__dict__.setdefault("_fit_cache", {})
        key = (tout, tin, dram_dw)
        if key in cache:
            return cache[key]
        try:
            if tin not in dse.tin_choices_for(self._model, tout):
                r = (False, T("该模型没有 base_Tin 旋钮(只能 Tin=Tout)"))
            elif not dse.fits_zcu102(self._model, tout, tin):
                r = (False, T("装不下 ZCU102"))
            elif dram_dw is not None and dram_dw < self._min_dram_dw(tout):
                r = (False, T("DRAM_DW 至少要 %d 位(AXI 256 拍突发上限)") % self._min_dram_dw(tout))
            else:
                r = (True, "")
        except Exception:
            r = (None, "")
        cache[key] = r
        return r

    def _unified(self, per_layer, touts, tins, bufs, ddws):
        """整网统一硬件(阵列固定)最优:各层再各挑最优复用方案。
        返回 (best, best_fit),各为 (cyc,Tout,Tin,bufKB,DRAM_DW) 或 None。

        ★best 只按延迟挑(= 用户在左侧圈的搜索空间里最快的那档);
          best_fit 再过一道 `_buildable`(= `pick()` 用的那两道)。这两个**会不一样**:
          Qwen2.5-0.5B 纯按延迟的最优是 Tout32·Tin32,而它 `fits_zcu102` 判 False;
          连 Tout16·Tin32 也建不出来(transformer 没有 base_Tin 旋钮)。
          同一条工具栏上的「⚙ Generate → Canvas」(走 canvas_config→pick)建的是 **Tout16·Tin16**。
          这张卡若只印纯延迟最优、一个字都不提建不建得出来 ⇒ 同一个窗口会给两个
          互相矛盾的答案,而用户没有任何线索能看出来。
        """
        import dse
        self._fit_cache = {}          # 换模型要重判(这个窗口可以 Load Model JSON 换着跑)
        best = best_fit = None
        for to in touts:
            for ti in tins:
                if not (to <= ti <= 2 * to):
                    continue
                for buf in bufs:
                    for dw in ddws:
                        tot = 0
                        for pl in per_layer:
                            tot += min(dse.layer_cost(pl["layer"], to, ti, buf, dw, r[1])["latency"]
                                       for r in dse.reuse_options(pl["layer"], None))
                        cand = (tot, to, ti, buf // 1024, dw)
                        if best is None or tot < best[0]:
                            best = cand
                        ok, _why = self._buildable(to, ti, dw)
                        if ok and (best_fit is None or tot < best_fit[0]):
                            best_fit = cand
        return best, best_fit

    # ---------------- 渲染结果 ----------------
    def _clear_results(self):
        while self.results_layout.count():
            it = self.results_layout.takeAt(0)
            w = it.widget()
            if w:
                w.deleteLater()

    def _invalidate_results(self):
        """结果区里的东西不再对得上现在载入的模型(换了模型,或这次运行失败):清掉,免得标题是 VGG-16、卡片还是 ResNet-20 的。"""
        had = getattr(self, "_has_results", False)
        self._cli_ub = None
        self._placeholder(T("模型换了(或上一次运行没有成功):上一次的结果已经清掉。点 ▶ 运行 DSE 重新算。") if had else None)

    def _placeholder(self, text=None):
        self._clear_results()
        self._has_results = False
        lab = QtWidgets.QLabel(text or T("在左边选好搜索空间,再点 ▶ 运行 DSE。"))
        lab.setStyleSheet("color:%s; padding:20px;" % Theme.TEXT_DIM)
        self.results_layout.addWidget(lab); self.results_layout.addStretch()

    def _render(self, per_layer, unified):
        import dse
        self._clear_results()
        self._has_results = True
        total = sum(pl["best"]["latency"] for pl in per_layer)
        whole_us = dse.cycles_to_us(total)
        bneck = max(per_layer, key=lambda pl: pl["best"]["latency"])
        bneck_us = dse.cycles_to_us(bneck["best"]["latency"])
        bneck_name = bneck["layer"].get("name", bneck["layer"]["type"])
        pct = (bneck["best"]["latency"] / total * 100) if total else 0
        best, best_fit = unified
        ut, uto, uti, ubk, udw = best

        tiles = QtWidgets.QWidget(); th = QtWidgets.QHBoxLayout(tiles)
        th.setContentsMargins(0, 0, 0, 0); th.setSpacing(9)
        # 板级实测真值(已知模型):权威,放最前;未知模型显示"—"。不动解析模型,不凑系数。
        import i18n as _gi
        meas = dse.measured_for(self._model)
        if meas:
            sub = "%s · %s" % (meas["config"], meas["note_en"] if _gi.current_lang() == "en" else meas["note"])
            #   和命令行同一句提醒:层表带 token(整段序列过一遍)而实测按 token 报时,两个数不是同一个量
            if "tok" in meas["unit"] and any(isinstance(L.get("token"), int) and L["token"] > 1 for L in self._model.get("layers", [])):
                sub += "\n" + T("⚠ 实测是解码每个 token 的时间,和旁边「整段序列过一遍」的估算不是同一个量,不能直接相除")
            th.addWidget(self._tile(T("实测 · 板级 golden"), dse.fmt_measured(meas), sub, hot=True))   # 和命令行同一个格式化
        else:
            th.addWidget(self._tile(T("实测 · 板级 golden"), T("— (未知模型)"),
                                    T("本模型无板级实测锚点,下列为解析估算")))
        cu = getattr(self, "_cli_ub", None)
        if cu:
            #   主结果 = 整网在【选定的那一套硬件】上的时间(和命令行的结论同一个函数)。
            th.addWidget(self._tile(
                T("整网 · 选定硬件(与命令行 aivado dse 相同)"), dse.fmt_time(cu["total"]),
                T("%s 拍 @ %d MHz · 阵列 Tin×Tout = %d×%d · %dKB · DW%d(右边「统一硬件最优」只在左侧勾选的范围内搜,所以可能不同)")
                % ("{:,}".format(cu["total"]), self.freq_mhz.value(), cu["tin"], cu["tout"], cu["buf_kb"], cu["dram_dw"]), hot=True))
        #   每层各用自己最优硬件的总和:整网只有一套硬件,这个数做不到(Qwen 上它是选定硬件的 1/2.8),
        #   和命令行一样写明「做不到,只是下界」,放在普通卡片里。
        th.addWidget(self._tile(T("下界参考 · 做不到"), dse.fmt_time(total),
                                T("%s 拍:每层各用自己最优的硬件时的总和。整网只能用一套硬件,达不到这个数") % "{:,}".format(total)))
        #   这张卡要能直接回答「那我该建哪个」,所以它必须和同一条工具栏上的
        #     「⚙ Generate → Canvas」对得上。纯按延迟的最优**可能根本建不出来**:
        #     Qwen 的 Tout32·Tin32 最快但装不下 ZCU102,Tout16·Tin32 则是 transformer
        #     压根没有 base_Tin 旋钮 —— 所以要说出来。
        verdict, why = self._buildable(uto, uti, udw)
        if verdict is False and best_fit is not None:
            ft, fto, fti, fbk, fdw = best_fit
            th.addWidget(self._tile(
                T("统一硬件最优 · 可建(ZCU102)"), dse.fmt_time(ft),
                T("Tout%d · Tin%d · %dKB · DW%d(估算)⚠ 纯按延迟的最优是 Tout%d·Tin%d·DW%d(%.1f µs),但%s")
                % (fto, fti, fbk, fdw, uto, uti, udw, dse.cycles_to_us(ut), why), hot=True))
        elif verdict is False:
            th.addWidget(self._tile(
                T("统一硬件最优 ⚠ 建不出来"), dse.fmt_time(ut),
                T("Tout%d · Tin%d · %dKB · DW%d(估算)· 左侧所选范围内没有能建出来的阵列档(%s)")
                % (uto, uti, ubk, udw, why), hot=True))
        else:
            th.addWidget(self._tile(
                T("统一硬件最优"), dse.fmt_time(ut),
                T("Tout%d · Tin%d · %dKB · DW%d(估算)%s")
                #   空格在 Python 侧拼:T() 末尾会 strip,映射里的前导空格留不住
                % (uto, uti, ubk, udw, " " + T("· 可建(ZCU102)") if verdict else "")))
        th.addWidget(self._tile(T("瓶颈"), "%s · %s" % (bneck_name, dse.fmt_time(bneck["best"]["latency"])),
                                T("占整网 %.0f%%") % pct, hot=True))
        self.results_layout.addWidget(tiles)
        #   数值精度 / MX 档 / 目标函数:和命令行 `aivado dse` 结论段、第四段同一组函数(dse.precision_lines /
        #     precision_section_lines),按界面语言出中文或英文。
        if cu:
            import aivado_i18n as _ai
            _old = _ai.LANG
            _ai.LANG = "en" if _gi.current_lang() == "en" else "zh"
            try:
                _plines = dse.precision_lines(self._model, cu) + [""] + dse.precision_section_lines(self._model, cu)
            finally:
                _ai.LANG = _old
            if any(x.strip() for x in _plines):
                self.results_layout.addWidget(self._sec(T("数值精度、MX 档位与目标函数(与命令行 aivado dse 相同)")))
                _pl = QtWidgets.QLabel(chr(10).join(_plines))
                _pl.setWordWrap(True)
                _pl.setTextInteractionFlags(QtCore.Qt.TextSelectableByMouse)
                _pl.setStyleSheet("color:%s; font-family:Consolas,monospace; font-size:11px;" % Theme.TEXT)
                self.results_layout.addWidget(_pl)
        # 诚实提示:解析绝对 µs 对不同模型 0.5×~3.7× 不等(方向还相反),主要用于相对比较/找瓶颈;
        #   绝对延迟以左侧 MEASURED 板级实测为准(已知模型)。
        #   没建模的层要像 CLI 那样【大声说】:它们掉进 conv 通用式兜底,数字不可信,
        #     而且整网总数把它们也加进去了。仓库里 10 个模型全是 100% 建模的,所以这条
        #     内部永远触发不到 —— 只有【自带模型】的用户会撞上,而那正是这条能力服务的人。
        unmod = [pl for pl in per_layer if not pl["best"].get("modeled", True)]
        if unmod:
            kinds = sorted({pl["layer"]["type"] for pl in unmod})
            warn = QtWidgets.QLabel(
                T("★★ 未建模层:{n} / {tot} 层({pct:.0f}%)—— 这些层的数字不可信。"
                  "类型:{kinds}。它们套的是 conv 通用式(算得出数,但没人为这个类型建过模);"
                  "上面的整网总数**把它们也加进去了**,所以整模型的数同样不可信。").format(
                      n=len(unmod), tot=len(per_layer),
                      pct=100.0 * len(unmod) / max(1, len(per_layer)), kinds="/".join(kinds)))
            warn.setWordWrap(True)
            warn.setStyleSheet("color:%s; background:#fdecea; border:1px solid #e3c48c;"
                               "border-radius:4px; padding:9px 11px; font-size:12px;" % Theme.WARN)
            self.results_layout.addWidget(warn)

        import i18n as _gi
        cav = QtWidgets.QLabel(T("ⓘ 这些数是按板上实测逐算子标定过的估算(交付档:CNN Tout32 / transformer Tout16,DRAM_DW=256)。")
                               + " " + dse.CALIB_ERR[1 if _gi.current_lang() == "en" else 0])
        cav.setWordWrap(True); cav.setStyleSheet("color:%s; font-size:11px;" % Theme.TEXT_DIM)
        self.results_layout.addWidget(cav)

        self.results_layout.addWidget(self._sec(T("逐层:每层各自的最优(下界;整网用一套硬件的结论见上面的卡片)")))
        self.results_layout.addWidget(self._table(per_layer, bneck))
        self.results_layout.addWidget(self._sec(T("逐层延迟")))
        self.results_layout.addWidget(self._chart(per_layer, bneck))
        self.results_layout.addStretch()

    def _sec(self, text):
        lab = QtWidgets.QLabel(text)
        lab.setStyleSheet("font-weight:700; color:%s; font-size:12px; margin-top:4px;" % Theme.TEXT)
        return lab

    def _tile(self, label, value, sub, hot=False):
        f = QtWidgets.QFrame()
        #   只给卡片本身画框:写成 `QFrame{…}` 会连卡片里的 QLabel(它也是 QFrame 子类)一起套上框,
        #   每行字都成了一个小方框
        f.setObjectName("dseTile")
        f.setStyleSheet("QFrame#dseTile{border:1px solid %s;border-radius:5px;background:%s;}"
                        % (("#e3c48c" if hot else Theme.BORDER), ("#fffaf0" if hot else "#ffffff")))
        v = QtWidgets.QVBoxLayout(f); v.setContentsMargins(11, 9, 11, 9); v.setSpacing(1)
        a = QtWidgets.QLabel(label); a.setStyleSheet("color:%s;font-size:10px;" % Theme.TEXT_DIM)
        b = QtWidgets.QLabel(value)
        b.setStyleSheet("color:%s;font-size:19px;font-weight:700;" % (Theme.WARN if hot else Theme.ACCENT_D))
        c = QtWidgets.QLabel(sub); c.setStyleSheet("color:%s;font-size:10px;" % Theme.TEXT_DIM)
        #   副标题会很长(「纯按延迟的最优是 … 但装不下 ZCU102」),不折行时整排卡片在默认窗口宽度下被撑出右边界。
        #   折行,卡片按可用宽度分。
        a.setWordWrap(True); c.setWordWrap(True)
        #   大号那一行(如「conv8 · 1244 µs」)也要折行,否则窗口拉窄到 900 px 时被截掉;
        #   全文放进悬停提示
        b.setWordWrap(True); b.setToolTip(value)
        f.setSizePolicy(QtWidgets.QSizePolicy.Ignored, QtWidgets.QSizePolicy.Preferred)
        v.addWidget(a); v.addWidget(b); v.addWidget(c)
        return f

    def _table(self, per_layer, bneck):
        import dse
        cols = [T("层"), T("类型"), T("形状"), T("这一层自己的最优 (Tout·Tin·buf·DW)"), T("复用"), T("延迟"), T("拍"), T("受限于")]
        t = QtWidgets.QTableWidget(len(per_layer), len(cols))
        t.setHorizontalHeaderLabels(cols)
        t.verticalHeader().setVisible(False)
        t.setEditTriggers(QtWidgets.QAbstractItemView.NoEditTriggers)
        t.setSelectionMode(QtWidgets.QAbstractItemView.NoSelection)
        t.horizontalHeader().setStretchLastSection(True)
        for i, pl in enumerate(per_layer):
            L = pl["layer"]; b = pl["best"]
            name = L.get("name", "%s%d" % (L["type"], i))
            cfg = "%d·%d·%d·%d" % (b["Tout"], b["Tin"], b["buf_kb"], b["DRAM_DW"])
            #   没建模的层要在【这一行上】说出来,别只在底下汇总 —— 否则一眼扫过去
            #     它和别的行长得一模一样(命令行的报告也是这么标的)。
            modeled = b.get("modeled", True)
            typ = L["type"] if modeled else T("%s ⚠未建模") % L["type"]
            vals = [name, typ, self._shape(L), cfg, b["reuse"],
                    dse.fmt_time(b["latency"]), "{:,}".format(b["latency"]),
                    T("搬运") if b["bound"] == "dma" else T("算力")]
            for j, val in enumerate(vals):
                it = QtWidgets.QTableWidgetItem(str(val))
                if not modeled:
                    it.setBackground(QtGui.QColor("#fdecea"))
                    it.setForeground(QtGui.QColor(Theme.WARN))
                    it.setToolTip(T("这个层的类型没有建过模,套的是 conv 通用式 —— 数字不可信,"
                                    "整模型的总数也把它算进去了"))
                elif pl is bneck:
                    it.setBackground(QtGui.QColor("#fbf5e9"))
                t.setItem(i, j, it)
        t.resizeColumnsToContents()
        t.setMinimumHeight(40 + 30 * len(per_layer))
        return t

    def _chart(self, per_layer, bneck):
        import dse
        host = QtWidgets.QFrame()
        host.setStyleSheet("QFrame{border:1px solid %s;border-radius:5px;background:#ffffff;}" % Theme.BORDER)
        v = QtWidgets.QVBoxLayout(host); v.setContentsMargins(13, 11, 13, 11); v.setSpacing(6)
        cyc = [pl["best"]["latency"] for pl in per_layer]
        vmax = max(cyc) if cyc else 1
        for pl, c in zip(per_layer, cyc):
            name = pl["layer"].get("name", pl["layer"]["type"])
            v.addWidget(self._bar(name, c, vmax, hot=(pl is bneck), text=dse.fmt_time(c)))
        return host

    def _bar(self, name, value, vmax, hot=False, text=None):
        w = QtWidgets.QWidget(); h = QtWidgets.QHBoxLayout(w)
        h.setContentsMargins(0, 0, 0, 0); h.setSpacing(9)
        nm = QtWidgets.QLabel(name); nm.setFixedWidth(74)
        nm.setAlignment(QtCore.Qt.AlignRight | QtCore.Qt.AlignVCenter)
        nm.setStyleSheet("font-family:monospace;font-size:11px;")
        track = QtWidgets.QFrame(); track.setFixedSize(360, 16)
        track.setStyleSheet("background:#eef0f3;border-radius:2px;")
        fill = QtWidgets.QFrame(track)
        ratio = (value / vmax) if vmax else 0
        fill.setGeometry(0, 0, max(2, int(ratio * 360)), 16)
        fill.setStyleSheet("background:%s;border-radius:2px;" % (Theme.WARN if hot else Theme.ACCENT))
        val = QtWidgets.QLabel(text if text is not None else "%.1f" % value); val.setFixedWidth(84)
        val.setStyleSheet("font-size:11px;color:%s;%s"
                          % ((Theme.ACCENT_D if hot else Theme.TEXT), "font-weight:700;" if hot else ""))
        h.addWidget(nm); h.addWidget(track); h.addWidget(val); h.addStretch()
        return w

    def _shape(self, L):
        t = L.get("type"); g = L.get
        if t in ("mvm", "mvmtrp", "mvm_trp", "mvmf2w", "mvm_f2w"):
            return "token=%s win=%s wout=%s" % (g("token"), g("width_in"), g("width_out"))
        if t == "proj":
            return "token=%s cin=%s cout=%s" % (g("token"), g("cin"), g("cout"))
        if t == "softmax":
            return "token=%s" % g("token")
        if t == "ln":
            return "token=%s chin=%s" % (g("token"), g("chin"))
        if t == "fc":
            return "%s→%s" % (g("cin"), g("cout"))
        if t == "chpool":
            return "win=%s chin=%s" % (g("win"), g("chin"))
        if t == "elementwise":
            return "cin=%s %sx%s" % (g("cin"), g("h", 1), g("w", 1))
        if t == "filter":
            return "N=%s kx=%s" % (g("dat_num", 10000), g("kx", 167))
        return "%s→%s, %sx%s, k%sx%s" % (g("cin"), g("cout"), g("h", 1), g("w", 1), g("ky", 1), g("kx", 1))
