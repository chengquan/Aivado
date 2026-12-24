#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""MainWindow 的一部分 —— 「检查 AXI 参数」:画布自洽检查 + 导出可达性自检(真跑一次导出)。

以 mixin 的形式并入 acc_app.MainWindow:方法通过 self 访问主窗口的画布、状态栏和其它方法。
"""
from __future__ import annotations

import os
import re

from PySide6 import QtCore

from i18n import T
from acc_common import _node_has_prop, _rmtree_force, assign_ctrl_windows


#   阵列 / pool / transformer 内部档位这几族宏:仿真和综合必须一致(其余宏两边本来就各取所需)
#   MX_TOUT_T* 是 MATRIX_TOUT_T* 的旧名(旧导出树里还有),按同一族认
_TIER_RE = re.compile(r"^(TOUT_T|TIN_T|CI8_TIN_T|POOL_T|MATRIX_TOUT_T|MX_TOUT_T|EL_TOUT_T)\d+$")


def _tier_consistency(dest, run_sim_txt, keys=()):
    """导出树里 run_sim.sh 与 fpga/zcu102/scripts/build_stage2.tcl 的档位宏是否一致。返回 [(sev, msg)]。
    没导出 pool 时 POOL_T* 两边都不算(模板脚本自带的 POOL_T8 那时什么也不控制)。"""
    sim = set()
    for ln in run_sim_txt.splitlines():
        if ln.strip().startswith("#"):
            continue
        sim |= {m for m in re.findall(r"\+define\+([A-Za-z0-9_]+)", ln) if _TIER_RE.match(m)}
    p = os.path.join(dest, "fpga", "zcu102", "scripts", "build_stage2.tcl")
    try:
        s2 = open(p, encoding="utf-8").read()
    except OSError:
        return [("warn", T("没找到导出树里的 ZCU102 build_stage2.tcl,档位一致性没查"))]
    #   只认 synth_design 那一段里的宏(脚本注释里也写着 `-verilog_define XXX` 的示例,不能算)
    try:
        import export_project
        m_syn = export_project._RE_STAGE2_SYNTH.search(s2)
    except Exception:
        m_syn = None
    if m_syn is None:
        return [("warn", T("ZCU102 build_stage2.tcl 里没认出 synth_design 段,档位一致性没查"))]
    syn = {m for m in re.findall(r"-verilog_define[ \t]+([A-Za-z0-9_]+)", m_syn.group("defs"))
           if _TIER_RE.match(m)}
    if "pool" not in keys:
        sim = {m for m in sim if not m.startswith("POOL_T")}
        syn = {m for m in syn if not m.startswith("POOL_T")}
    if sim == syn:
        return [("ok", T("仿真与综合档位一致:run_sim.sh 与 build_stage2.tcl 都是 %s")
                 % (" ".join(sorted(sim)) or T("(默认档)")))]
    return [("err", T("仿真与综合档位不一致:run_sim.sh %s ≠ build_stage2.tcl %s —— 照这棵树建出的 bit 不是仿真验过的设计")
             % (" ".join(sorted(sim)) or "-", " ".join(sorted(syn)) or "-"))]


class ChecksMixin:
    """「检查 AXI 参数」(混入 acc_app.MainWindow,不单独实例化)"""

    def _check_axi(self):
        """『检查 AXI 参数』按钮:收集(_axi_findings,含试导出那一项)→ 弹报告。"""
        errs, warns, oks = self._axi_findings(probe_export=True)
        self._show_axi_report(errs, warns, oks)

    def _axi_findings(self, probe_export=True):
        """『检查 AXI 参数』的收集部分,返回 (errs, warns, oks) 三个文字列表。「导出工程」也调它(probe_export=False)来把关。
        (像编译检查):遍历画布所有 AXI 接口节点 + 连线,核对
          1) 每条连线两端位宽相等;2) crossbar 扇入/扇出 ≤ N(=算子数);3) 无悬空口;
          4) resizer 位宽是合法值(64/128/256/512)且 M_DW=128;5) arb 4 inport / 128→32 结构正确。
        在算子内部架构图(子图)里调用时先回主体工程:查的是 SoC 画布,不是子图。
        汇总成报告弹窗。全过=✅ 可导出。"""
        if self._subview_op is not None:
            self._exit_subview()
        from PySide6 import QtWidgets as W
        errs, warns, oks = [], [], []
        self._base_incomplete = False     # 这次检查有没有报「缺底座节点 / 算子的口没接」:决定报告里给不给「补齐标准底座」
        nodes = self.graph.all_nodes()
        cap = self._xbar_cap()
        # 0) CSR 窗口分配(显式指定可能重复/越界;与生成器/导出同一分配器 assign_ctrl_windows)
        _keys = self._selected_ops()
        if _keys:
            try:
                _wins = assign_ctrl_windows(_keys, self._op_win_explicit())
                _desc = "  ".join(f"{k}→win{_wins[k]}" for k in sorted(_keys, key=lambda x: _wins[x]))
                _gaps = sorted(set(range(max(_wins.values()) + 1)) - set(_wins.values()))
                oks.append(T("CSR 窗口分配合法:%s%s") % (
                    _desc, T("(空窗口 {_gaps} 由生成器 stub 应答)").format(_gaps=_gaps) if _gaps else ""))
            except ValueError as e:
                errs.append(T("CSR 窗口:%s(双击算子改「CSR 窗口」)") % e)
        # 1) 连线位宽匹配(每条边只查一次:从 out 口看)
        seen=set()
        for n in nodes:
            for op in n.output_ports():
                for ip in op.connected_ports():
                    key=(id(op),id(ip))
                    if key in seen: continue
                    seen.add(key)
                    a, b = self._port_dw(op), self._port_dw(ip)
                    if a is not None and b is not None and a!=b:
                        errs.append(T("位宽不匹配:%s(%db) → %s(%db)") % (self._node_label(op.node()), a, self._node_label(ip.node()), b))
        # 2) crossbar 扇入扇出 + 3) 悬空 + 4) resizer 合法值 + 5) 结构
        for n in nodes:
            t=type(n); nm=self._node_label(n)
            # 位宽是文字框:填的不是数字时,节点的 m_dw() / dram_dw() 会悄悄换成默认值(界面和导出都按默认值走)。
            #   下面几项检查拿到的就是那个默认值,看不出填错了 —— 所以先在这里直接看文字。
            for wprop in ("s_dw", "m_dw", "dram_dw"):
                if _node_has_prop(n, wprop):
                    raw = str(n.get_property(wprop)).strip()
                    if not raw.isdigit():
                        errs.append(T("%s 的 %s 填的是「%s」,不是数字(界面和导出都会按默认值处理)") % (nm, wprop, raw))
            # 悬空口:自由搭建中途常有(crossbar 手动多设的空口/还没连的 IP)→ 降为警告,不是错误。
            #   对外引脚(UART/SPI/GPIO、scratchpad 的 bank 口)按设计就不在画布内连线,不算悬空 ——
            #     否则自带的默认示例一打开就挂 4 条警告,真正的悬空口反而被淹掉。
            external = getattr(t, "EXTERNAL_PORTS", ())
            for p in n.input_ports()+n.output_ports():
                if p.connected_ports():
                    continue
                if p.name() in external:
                    oks.append(T("对外引脚(按设计不在画布内连线):%s 的「%s」") % (nm, T(p.name())))
                    continue
                if getattr(n, "op_key", ""):
                    continue            # 算子的口没接按错误报(见下),这里不再重复报警告
                warns.append(T("悬空口:%s 的「%s」未连接") % (nm, T(p.name())))
            if getattr(t,"is_data_xbar",False):
                # crossbar 端口可手动加减。扇入 = 有连线的输入口数;口数≠算子数 → 警告(导出以算子数为准)。
                f=sum(1 for p in n.input_ports() if p.connected_ports())
                np=len(n.input_ports())
                if np==cap and f==cap: oks.append(T("数据 crossbar %d口 全连 = N_MST=算子数=%d") % (np, cap))
                else: warns.append(T("数据 crossbar:%d 口/已连 %d/算子数 %d(导出按算子数 %d 生成 N_MST)") % (np, f, cap, cap))
            if getattr(t,"is_ctrl_xbar",False):
                f=sum(1 for p in n.output_ports() if p.connected_ports())
                np=len(n.output_ports())
                if np==cap and f==cap: oks.append(T("控制 crossbar %d口 全连 = N_SLV=算子数=%d") % (np, cap))
                else: warns.append(T("控制 crossbar:%d 口/已连 %d/算子数 %d(导出按算子数 %d 生成 N_SLV)") % (np, f, cap, cap))
            # per-op / wrapper resizer(配 s_dw):S_DW 合法值。宽路节点(cpu_upsizer/dma_wide)配 m_dw,另查。
            if getattr(t,"is_axi_resizer",False) and not getattr(t,"is_cpu_upsizer",False) and not getattr(t,"is_dma_wide",False):
                try:
                    s=int(n.get_property("s_dw"))
                    if s not in self._LEGAL_DW: warns.append(T("%s 的 S_DW=%d 非标准位宽") % (nm, s))
                    else: oks.append(T("%s S_DW=%d→128 合法") % (nm, s))
                except Exception as e:
                    #   位宽读不出来(多半是文字框里填的不是数字):这一项没检查成,不能当成通过
                    warns.append(T("%s 的 S_DW 读不出来,这一项没有检查(%s)") % (nm, e))
            if getattr(t,"is_soc_arb",False):
                # 4 个独立 inport:总扇入 = 各 inport 已连数之和。
                f=sum(len(p.connected_ports()) for p in n.input_ports())
                (oks if f<=3 else errs).append(T("axi4_arb 扇入 %d %s 3(只合 CPU 三路:JTAG/cpu_d/cpu_i;加速器旁路)") % (f, "≤" if f<=3 else ">"))
            if getattr(t,"is_wide_arb",False):
                f=sum(len(p.connected_ports()) for p in n.input_ports())
                (oks if f<=2 else errs).append(T("axi_arb_wide 扇入 %d %s 2(in0=CPU升宽·in1=加速器宽)") % (f, "≤" if f<=2 else ">"))
        # 架构统一:不管 DRAM_DW 多少都走宽路(DRAM_DW==32 也一样)。
        #   任何档都要求:u_cpu_upsizer + axi_arb_wide(2→1) + u_dma_wide 齐全,且三处宽 == DRAM_DW;
        #   axi4_arb 仍在(合 CPU 3 路 jtag/I$/D$)。
        dram_nodes  = [n for n in nodes if getattr(type(n),"is_dram",False)]
        has_arb     = any(getattr(type(n),"is_soc_arb",False) for n in nodes)
        upsz_nodes  = [n for n in nodes if getattr(type(n),"is_cpu_upsizer",False)]
        warb_nodes  = [n for n in nodes if getattr(type(n),"is_wide_arb",False)]
        dmaw_nodes  = [n for n in nodes if getattr(type(n),"is_dma_wide",False)]
        if dram_nodes:
            try: ddw = int(dram_nodes[0].dram_dw())
            except Exception as e:
                ddw = 32
                errs.append(T("DRAM 节点的 DRAM_DW 读不出来(%s);下面几项按 32 检查,结果不可信") % e)
            if not (has_arb and upsz_nodes and warb_nodes and dmaw_nodes): self._base_incomplete = True
            if not has_arb: errs.append(T("缺 axi4_arb:CPU 取指/访存/JTAG 三路无法合并"))
            if not upsz_nodes: errs.append(T("DRAM_DW=%d 缺 CPU 升宽器(u_cpu_upsizer):CPU 流无法升到 DRAM_DW(=32 时为直通)") % ddw)
            if not warb_nodes: errs.append(T("DRAM_DW=%d 缺宽仲裁器 axi_arb_wide(2→1,u_dram_arb):CPU 流与加速器宽流无法合并") % ddw)
            if not dmaw_nodes: errs.append(T("DRAM_DW=%d 缺加速器宽末级(u_dma_wide,128→DRAM_DW):加速器 DMA 未独立穿出") % ddw)
            # 位宽一致性:WideArb.dram_dw / CpuUpsizer.m_dw / DmaWide.m_dw 都应 == DRAM_DW
            for nd in warb_nodes:
                try:
                    if int(nd.dram_dw()) != ddw: errs.append("axi_arb_wide DATA_WIDTH=%d ≠ DRAM_DW=%d" % (int(nd.dram_dw()), ddw))
                except Exception as e: errs.append(T("%s 读不出来,没法和 DRAM_DW 比(%s)") % ("axi_arb_wide DATA_WIDTH", e))
            for nd in upsz_nodes:
                try:
                    if int(nd.m_dw()) != ddw: errs.append("u_cpu_upsizer M_DW=%d ≠ DRAM_DW=%d" % (int(nd.m_dw()), ddw))
                except Exception as e: errs.append(T("%s 读不出来,没法和 DRAM_DW 比(%s)") % ("u_cpu_upsizer M_DW", e))
            for nd in dmaw_nodes:
                try:
                    if int(nd.m_dw()) != ddw: errs.append("u_dma_wide M_DW=%d ≠ DRAM_DW=%d" % (int(nd.m_dw()), ddw))
                except Exception as e: errs.append(T("%s 读不出来,没法和 DRAM_DW 比(%s)") % ("u_dma_wide M_DW", e))
            if has_arb and upsz_nodes and warb_nodes and dmaw_nodes and \
               not [e for e in errs if "DRAM_DW=%d" % ddw in e or "DATA_WIDTH" in e or "M_DW" in e]:
                oks.append(T("DRAM_DW=%d 统一宽路件齐全且位宽一致(加速器独立 u_dma_wide + CPU u_cpu_upsizer + axi_arb_wide 2→1)") % ddw)
        # 顶层固定件(DRAM、两个 crossbar、两个仲裁器)缺了要报错:导出按算子清单生成完整的标准 SoC(这些件一个不少),
        #   画布缺它们 = 画的和导出的不是一回事。
        _present = {type(n).__name__ for n in nodes}
        for cls_name, label in (("RiscvSocNode", T("RISC-V SoC")), ("DramNode", T("片外 DRAM")),
                                ("CtrlXbarNode", T("控制 crossbar")), ("DataXbarNode", T("数据 crossbar"))):
            if cls_name not in _present:
                self._base_incomplete = True
                errs.append(T("画布缺「%s」:导出总会生成带它的标准 SoC,画布和导出的工程对不上(「打开示例」可以重铺)")
                            % label)
        # 算子的两个口没接 = 画布上这个算子不在任何通路里(导出照样把它接进标准互联)
        for n in nodes:
            if getattr(n, "op_key", ""):
                loose = [p.name() for p in n.input_ports() + n.output_ports() if not p.connected_ports()]
                if loose:
                    self._base_incomplete = True
                    errs.append(T("算子「%s」的 %s 没接:画布上它不在控制 / 数据通路里")
                                % (self._node_label(n), "、".join(T(x) for x in loose)))
        # 算子数 vs 是否有算子
        if not self._selected_ops():
            warns.append(T("画布上没有算子节点"))

        # 【导出可达性自检】= 真跑一次 export() 到临时目录,grep 生成的 run_sim.sh,
        #   确认 GUI 上设的【非默认】可配参数真的出现在导出产物里 —— 抓 GUI↔导出断链
        #   (画布自洽但导出丢参数的那类 bug,如历史上的 DRAM_DW / Pool method)。
        #   试导出要几秒,期间界面不动 —— 至少把光标换成忙
        if probe_export:
            from PySide6 import QtWidgets as _W
            _W.QApplication.setOverrideCursor(QtCore.Qt.WaitCursor)
            try:
                exp_findings = self._check_export_reachability()
            finally:
                _W.QApplication.restoreOverrideCursor()
            for sev, msg in exp_findings:
                (errs if sev == "err" else (warns if sev == "warn" else oks)).append(msg)
        return errs, warns, oks

    def _show_axi_report(self, errs, warns, oks, blocked_export=False):
        """把收集到的三类条目弹成报告。blocked_export=True 是「导出工程」被错误拦住时的说法。"""
        from PySide6 import QtWidgets as W
        # 报告
        n_op=len(self._selected_ops())
        head = (T("✅ AXI 参数检查通过") if not errs else T("❌ AXI 参数检查发现 %d 个错误") % len(errs))
        if blocked_export:
            head = T("❌ 没有导出:画布上有 %d 个必须先修的错误") % len(errs)
        lines=[T("<b>{head}</b>　(算子数 N={n_op})<br>").format(head=head, n_op=n_op)]
        #   条目是纯文本,这里按富文本拼:先转义,否则 `Tout<32 …` 里 `<` 之后的正文会被当成标签吞掉。
        import html as _html
        _esc = lambda s: _html.escape(str(s), quote=False).replace("\n", "<br>")
        if errs:  lines.append(T("<b style='color:#c33'>错误(必须修):</b><br>") + "<br>".join("　✗ "+_esc(e) for e in errs))
        if warns: lines.append(T("<b style='color:#c80'>警告:</b><br>") + "<br>".join("　⚠ "+_esc(w) for w in warns))
        #   结论只说真的成立的那几条(有「悬空口」警告时就不能说「无悬空」)。
        if not errs and not warns:
            lines.append(T("<span style='color:#3a3'>所有连线位宽匹配、crossbar 扇入扇出≤N、无悬空、resizer 位宽合法。可导出。</span>"))
        elif not errs:
            lines.append(T("<span style='color:#3a3'>没有错误,可以导出。上面 %d 条警告不拦导出,但请逐条看一眼。</span>") % len(warns))
        box=W.QMessageBox(self); box.setWindowTitle(T("AXI 参数检查（编译式）"))
        box.setTextFormat(QtCore.Qt.RichText); box.setText("<br>".join(lines))
        box.setIcon(W.QMessageBox.Critical if errs else (W.QMessageBox.Warning if warns else W.QMessageBox.Information))
        if oks:
            #   通过的项放进「显示详情」:平时不占地方,想核对时看得到。
            box.setDetailedText(T("已通过的检查项(%d):") % len(oks) + "\n" + "\n".join("  ✓ " + o for o in oks))
        #   有错误、画布上又有算子时,给一个一步到位的出口:从空白画布手搭的人,错误多半是「底座没搭全」
        fix = None
        #   只在这次检查真的报了缺底座节点 / 算子的口没接时才给;别的错误(档位不合法、位宽不匹配 …)补底座解决不了。
        if errs and n_op and getattr(self, "_base_incomplete", False) and hasattr(self, "_complete_standard_base"):
            fix = box.addButton(T("🧩 补齐标准底座…"), W.QMessageBox.ActionRole)
            fix.setToolTip(T("保留画布上的算子和它们的参数,把控制 / 数据 crossbar、各级位宽转换器、仲裁器、片上 SRAM、DRAM 端口按标准结构补齐并连好线"))
            box.addButton(W.QMessageBox.Ok)
        box.exec()
        self.statusBar().showMessage(head, 6000)
        if fix is not None and box.clickedButton() is fix:
            self._complete_standard_base()

    def _check_export_reachability(self):
        """【导出可达性自检】真跑一次 export() 到临时目录,核对 GUI 上设的【非默认】可配参数
        是否真出现在生成的 run_sim.sh 里 → 抓"画布自洽但导出丢参数"的 GUI↔导出断链。
        返回 [(severity, msg)] 列表,severity ∈ {'err','warn','ok'}。失败不影响其它检查。"""
        import os, tempfile, json
        out = []
        keys = self._selected_ops()
        if not keys:
            return out
        try:
            import export_project
        except Exception as e:
            return [("warn", T("导出可达性自检跳过(import export_project 失败:%s)") % str(e)[:40])]
        # 与「导出工程」用同一个函数收参数(_export_params),试导出才和真导出一致。DSE 生成的画布照样走 DSE 那套。
        try:
            ep = self._export_params(keys)
        except Exception as e:
            return [("warn", T("导出可达性自检跳过(收集导出参数失败:%s)") % str(e)[:60])]
        for title, msg in ep["errors"]:
            #   整条都给:多行的说明只取第一行会截在半句上,用户看不到「当前档位」和「怎么改」。
            out.append(("err", "%s:%s" % (title, " ".join(p.strip() for p in msg.split("\n") if p.strip()))))
        if ep["errors"]:
            return out
        out.append(("ok", ep["note"]))
        kw = ep["kw"]
        op_opts = kw.get("op_opts") or {}
        bus_dw = int(kw.get("bus_dw") or 128)
        dram_dw = int(kw.get("dram_dw") or 32)
        tout_tier = int(kw.get("tout_tier") or 8)
        try:
            d = tempfile.mkdtemp(prefix="axichk_")
            export_project.export(ep["keys"], d, gen_module="aivado_acc_flat", **kw)
            rs = os.path.join(d, "run_sim.sh")
            txt = open(rs, encoding="utf-8").read() if os.path.exists(rs) else ""
        except Exception as e:
            return out + [("warn", T("导出可达性自检:试导出失败(%s)") % str(e)[:50])]
        # 逐项核对:GUI 设了非默认值 → 导出产物必须有对应痕迹。
        #   只匹配【真实代码行】,不匹配注释/帮助文本(否则被 "DRAM_DW=64/128/256" 之类注释误判)。
        import re
        def _has_assign(name, val):   # 匹配 "DRAM_DW={val}" 作为真赋值(行内,非注释行)
            for ln in txt.splitlines():
                s = ln.strip()
                if s.startswith("#"):
                    continue
                if re.search(r"(^|[\s;&])%s=%d($|[\s;&\"])" % (re.escape(name), int(val)), s):
                    return True
            return False
        def _has_flag(flag):          # 匹配 "-DPOOL_METHOD=" / "+define+TOUT_T16" 等(非注释行)
            for ln in txt.splitlines():
                s = ln.strip()
                if s.startswith("#"):
                    continue
                if flag in s:
                    return True
            return False
        # 1) DRAM_DW(非 32)→ run_sim 默认赋值必须是该值
        if int(dram_dw) != 32:
            if _has_assign("DRAM_DW", dram_dw):
                out.append(("ok", T("导出可达:DRAM_DW=%d 已写进 run_sim.sh 默认") % int(dram_dw)))
            else:
                out.append(("err", T("GUI 选了 DRAM_DW=%d 但【导出未体现】(run_sim 默认非该值)→ GUI↔导出断链") % int(dram_dw)))
        # 2) Pool method(非 max)→ 必须有 -DPOOL_METHOD= 编译宏
        pm = op_opts.get("pool", {}).get("pool_method")
        if pm and pm != "max":
            if _has_flag("POOL_METHOD="):
                out.append(("ok", T("导出可达:Pool method=%s 已写进 run_sim.sh(POOL_METHOD)") % pm))
            else:
                out.append(("err", T("GUI 选了 Pool method=%s 但【导出未体现】→ GUI↔导出断链") % pm))
        # 3) BUS_DW(非 128):平铺顶层生成器不读它(内部总线 = ACC_DW,由 Tout 档定),照实提醒。
        #   DSE 生成的画布(命令行也一样)传的是 256,同样不生效,那种情况不必提醒。
        if int(bus_dw) != 128 and ep["mode"] != "dse":
            out.append(("warn", T("数据 crossbar 选了 DATA_WIDTH=%d:导出的 RTL 不受它影响(内部数据总线 = ACC_DW,"
                                  "由各算子 Tout 档决定),只是画布上的位宽标注") % int(bus_dw)))
        # 4) 全局 Tout 档(16/32)→ run_sim 必须有 +define+TOUT_T*
        if tout_tier in (16, 32):
            if _has_flag("TOUT_T%d" % tout_tier):
                out.append(("ok", T("导出可达:全局 Tout=%d 已写进 run_sim.sh(TOUT_T%d)") % (tout_tier, tout_tier)))
            else:
                out.append(("err", T("全局 Tout=%d 但【导出未体现】(run_sim 没有 TOUT_T%d)") % (tout_tier, tout_tier)))
        # 5) 仿的和烧的是同一套档位:run_sim.sh 的阵列 / pool 档宏 == ZCU102 build_stage2.tcl 的。
        #   (不一致时照 build_stage2.tcl 建出的 bit 不是仿真验过的那个设计。)
        out += _tier_consistency(d, txt, ep["keys"])
        _rmtree_force(d)
        if not out:
            out.append(("ok", T("导出可达性自检:当前参数均为默认档(零回归),无需特殊导出标志")))
        return out
