#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""check_gui_smoke.py —— GUI(能力①:算子画布 → SoC)能起来、内置示例能加载。

    python scripts/check_gui_smoke.py           # 全部内置示例都建一遍
    python scripts/check_gui_smoke.py -v        # 连每条示例的节点/连线数一起打

退出码:0=通过,1=失败,**2=跳过**(没装 PySide6/NodeGraphQt)。
  跳过单独给一个码,是为了让 `scripts/check_all.py` 把它显示成 SKIP 而不是 PASS ——
  「没装依赖」和「跑过且对」必须能区分开,否则这一项在干净 clone 里就是个永绿灯
  (同 docs/踩坑总账-开发教训汇总.md §9.29 / §9.31 的判据)。

为什么要有这个:GUI 是三大能力之一,`gui/flatten/inline_soc.py`、`gui/export_project.py`
  这些被它依赖的模块常被改动,而改的人不一定会去开 GUI。这里用 `QT_QPA_PLATFORM=offscreen` 把它跑在无头环境里,不需要显示器。

负对照(判据同 §9.29):
  ① 判据不能只是「节点数>0 且连线数>0」:往某条示例里塞一个不存在的算子 key,那样**照样 PASS**
     —— 因为 `_load_example` 会把不认识的 key 静默丢掉。**"没报错"只是没在测。**
  ② 判据是「示例点名的每个已注册算子都得出现在画布上」:在 `_load_example` 的 valid_keys 里
     过滤掉 pool -> 6 条示例里 2 条 FAIL 并指名「缺 pool」,exit=1。

第二步:**自由原理图捕获**(画布拓扑 → 结构 RTL 网表,纯 Python 无 yosys)。
  那是 `gui/flatten/{node_rtl_bind,netlist_emit}.py`,平时只在有人手点 GUI 里那个按钮时才跑。判据 = 文档宣称的 **节点 ↔ 实例 1:1**:
  每个能绑到 RTL 模块的节点都要发射出一个实例、数目不多不少;绑不上的必须进 `skipped`
  如实列出(**不能静默丢掉**,理由同上面负对照 ①);
  发出的文本 `module`/`endmodule` 配平、每个实例的模块名都出现在文本里。

它看不见什么:
  - 只验「建得起来」:节点/连线数 > 0、无异常。**不验画面长得对不对**,也不点按钮;
  - 不跑「导出工程」(那条路 `scripts/check_flow_smoke.py` 与 `aivado generate` 已覆盖);
  - WSLg 下的显示问题它一概测不到(那条路已判死,见 REPRODUCE.md)。
"""
import argparse
import os
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


def check_freeform(win, repo_root, verbose):
    """第二步:把当前画布的拓扑发射成结构 RTL,核对「节点 ↔ 实例 1:1」。

    返回问题条数(0 = 通过)。加载不了 netlister 就如实说跳过、不算失败 ——
    它与 PySide6 一样是"依赖不在"而非"判据不成立"。
    """
    import os as _os
    import sys as _sys
    _sys.path.insert(0, _os.path.join(repo_root, "gui", "flatten"))
    try:
        import node_rtl_bind as NB
        import netlist_emit as NE
    except Exception as e:
        print("\n自由原理图捕获:跳过(加载 netlister 失败:%s: %s)" % (type(e).__name__, e))
        return 0
    #   用【含全部已注册算子】的画布跑,而不是沿用上一条示例的 4 个算子 ——
    #     否则"新算子漏登记进 OP_MODULE"这条风险就测不到(depthwise / convdw 漏登记
    #     就是靠把所有算子都摆上画布才暴露的)。
    try:
        import acc_nodes as _AN
        allk = sorted(getattr(_AN, "_BUILTIN_NODE_MAP", {}))
        if allk:
            win._load_example(allk)
    except Exception as e:
        print("\n自由原理图捕获:★摆全算子画布失败 %s: %s" % (type(e).__name__, e))
        return 1
    nodes = win.graph.all_nodes()
    try:
        ipx = NE.IPIndex(repo_root, NB.CORE_MOD_FILES)
        rtl, design, skipped, warns = NB.graph_to_rtl(
            nodes, NB.default_edges_fn, ipx, name="smoke_freeform")
    except Exception as e:
        import traceback
        print("\n自由原理图捕获:★发射失败 %s: %s" % (type(e).__name__, e))
        print(traceback.format_exc().strip().splitlines()[-1])
        return 1
    insts = design.get("instances", [])
    #   判据 = **画布上每个已注册算子都得发射出一个实例**,且模块名对得上。
    #     ⚠ 不用「可绑节点数 == 实例数」:两者差一个 **DramNode** —— 发射器**故意**把 DRAM
    #       当**边界端口**而不是内部实例(「DRAM 是边界端口非内部 IP」)。
    #     这条判据管的是真风险:新算子没登记进 node_rtl_bind.OP_MODULE 时会被**静默跳过**
    #       (例:depthwise / convdw)。
    n_bad = 0
    by_mod = {}
    for i in insts:
        by_mod.setdefault(i.get("module"), []).append(i.get("inst"))
    ops = [(getattr(n, "op_key", ""), NB.OP_MODULE.get(getattr(n, "op_key", "")))
           for n in nodes if getattr(n, "op_key", "")]
    miss = [(k, m) for k, m in ops if not m or m not in by_mod]
    if miss:
        n_bad += 1
        print("\n自由原理图捕获:★画布上有算子**没发射出实例**:")
        for k, m in miss:
            print("     算子 %-12s -> %s" % (
                k, "node_rtl_bind.OP_MODULE 里没登记它(会被静默跳过)" if not m
                   else "登记的是 %s,但实例里没有" % m))
        print("     -> 新增算子时要回头补 gui/flatten/node_rtl_bind.py 的 OP_MODULE 与 CORE_MOD_FILES。")
    #   起码的文本自洽:模块头尾在、每个实例的模块名都出现
    if "endmodule" not in rtl or "module smoke_freeform" not in rtl:
        n_bad += 1
        print("自由原理图捕获:★发出的文本里找不到 `module smoke_freeform` … `endmodule`")
    miss_mod = sorted({i["module"] for i in insts if i.get("module") and i["module"] not in rtl})
    if miss_mod:
        n_bad += 1
        print("自由原理图捕获:★有实例的模块名没出现在文本里:%s" % ",".join(miss_mod))
    if n_bad == 0:
        print("\n自由原理图捕获:OK  节点 %d → 实例 %d、边 %d、边界端口 %d、%d 行 RTL;"
              "画布上 %d 个算子全部发射(%s)"
              % (len(nodes), len(insts), len(design.get("edges", [])),
                 len(design.get("boundary", [])), rtl.count("\n"),
                 len(ops), ",".join(k for k, _ in ops)))
        if skipped:
            print("     跳过的连线 %d 条(目标节点未绑 RTL 模块,已如实列出)" % len(skipped))
        if verbose:
            for i in insts:
                print("       %-28s %s" % (i.get("inst"), i.get("module")))
    return n_bad


def check_dse(win, verbose):
    """判据④:DSE 窗口「UNIFIED-HW BEST」那张卡推荐的阵列档必须**建得出来**。

    判据取的是**卡片上真正印出来的那行字**(定位标题以 UNIFIED-HW BEST 开头的那块,
    读它第三行),再拿后端的 `dse.tin_choices_for` / `dse.fits_zcu102` 去核 ——
    不重算卡片自己的挑选逻辑(那等于拿被测物自己的逻辑当判据)。

    防的问题:卡片若只按延迟挑、不过预算,Qwen2.5-0.5B 会印出 **Tout32·Tin32**,
    而 `fits_zcu102` 判它 False;Tout16·Tin32 也建不出来 —— transformer 的 `tin_tunable` 为假,
    **没有 base_Tin 旋钮**。同一条工具栏上的「⚙ Generate → Canvas」(走 canvas_config→pick,
    两道都过)建的是 Tout16·Tin16 ⇒ 同一个窗口会给两个互相矛盾的答案。
    """
    import glob
    import json
    import re
    from PySide6 import QtWidgets
    import acc_app
    #   acc_app 在模块级把 models/ 加进 sys.path(给 DSEDialog 懒加载 dse 用);这里再保一道
    sys.path.insert(0, os.path.join(ROOT, "models"))
    import dse

    nets = sorted(glob.glob(os.path.join(ROOT, "models", "nets", "*.json")))
    if not nets:
        print("★models/nets/ 下一个模型 JSON 都没有 —— 这项检查会变成空转,先修这里。")
        return 1

    #   `_run()` 失败时弹的是**模态** QMessageBox:无头跑会直接挂住。截下来当返回值用。
    popups = []
    _orig_warn = QtWidgets.QMessageBox.warning
    QtWidgets.QMessageBox.warning = staticmethod(
        lambda *a, **k: popups.append(a[2] if len(a) > 2 else a))

    n_bad = 0
    try:
        for path in nets:
            name = os.path.basename(path)[:-5]
            try:
                spec = json.load(open(path, encoding="utf-8"))
            except Exception as e:
                print("  ★错 %-14s 读不了: %s" % (name, e)); n_bad += 1; continue
            popups.clear()
            dlg = acc_app.DSEDialog(win)
            dlg._model = spec
            dlg._model_name = spec.get("name", name)
            dlg._set_model_label()
            dlg._run()
            if popups:
                print("  ★错 %-14s DSE 弹窗报错: %s" % (name, popups[0])); n_bad += 1
                dlg.deleteLater(); continue

            #   找标题以 UNIFIED-HW BEST 开头的那块卡,读它的第三行(= 配置那行)
            sub = None
            for f in dlg.results_host.findChildren(QtWidgets.QFrame):
                labs = f.findChildren(QtWidgets.QLabel)
                if len(labs) >= 3 and labs[0].text().startswith("UNIFIED-HW BEST"):
                    sub = labs[2].text(); break
            if sub is None:
                print("  ★错 %-14s 结果里找不到 UNIFIED-HW BEST 卡 —— 判据会退化成空转" % name)
                n_bad += 1; dlg.deleteLater(); continue
            m = re.search(r"Tout(\d+)\s*·\s*Tin(\d+)\s*·\s*(\d+)KB\s*·\s*DW(\d+)", sub)
            if not m:
                print("  ★错 %-14s UNIFIED-HW BEST 卡上读不出 Tout/Tin/DW:%r" % (name, sub))
                n_bad += 1; dlg.deleteLater(); continue
            to, ti, dw = int(m.group(1)), int(m.group(2)), int(m.group(4))

            #   ③ 的下界与 scripts/check_axi_param_consistency.py 同源(踩坑总账 §9.43)
            need_dw = (8 if dse.model_precision(spec) == "fp16" else 4) * to
            why = ""
            if ti not in dse.tin_choices_for(spec, to):
                why = "该模型在 Tout%d 下只允许 Tin=%s(没有 base_Tin 旋钮或超范围)" % (
                    to, dse.tin_choices_for(spec, to))
            elif not dse.fits_zcu102(spec, to, ti):
                why = "fits_zcu102 判 False(装不下)"
            elif dw < need_dw:
                why = "DRAM_DW=%d < %d —— AXI 的 ARLEN 会被静默截断、算子饿死(§9.43)" % (dw, need_dw)
            if why:
                n_bad += 1
                print("  ★错 %-14s 卡片推荐 Tout%d·Tin%d·DW%d,但建不出来:%s"
                      % (name, to, ti, dw, why))
            elif verbose:
                print("  OK   %-14s 卡片推荐 Tout%-2d·Tin%-2d·DW%-3d 可建" % (name, to, ti, dw))
            dlg.deleteLater()
    finally:
        QtWidgets.QMessageBox.warning = _orig_warn

    print("DSE 推荐档位可建性:%d/%d 个模型通过" % (len(nets) - n_bad, len(nets)))
    return n_bad



def _selection_record_same(win, ep, spec, name):
    """判据⑥ f:GUI 按 DSE 结果导出写的选择证书 / 候选表 / 保证合同 == CLI 的 write_model_record 写的。"""
    import contextlib
    import io
    import shutil
    import tempfile
    import dse_to_build
    tmp = tempfile.mkdtemp(prefix="gui_selrec_")
    why = []
    try:
        g, c = os.path.join(tmp, "gui"), os.path.join(tmp, "cli")
        os.makedirs(g)
        os.makedirs(c)
        line = win._write_selection_record(g, ep)
        with contextlib.redirect_stdout(io.StringIO()):
            dse_to_build.write_model_record(spec, "models/nets/%s.json" % name, c)
        for rel in ("selection_certificate.json", os.path.join("model", "selection_table.txt"), "assurance_contract.json"):
            a, b = os.path.join(g, rel), os.path.join(c, rel)
            if not os.path.isfile(a):
                why.append("GUI 导出没写 %s" % rel)
            elif open(a, "rb").read() != open(b, "rb").read():
                why.append("GUI 导出的 %s ≠ aivado generate 的" % rel)
        if not why and "selection_certificate.json" not in line:
            why.append("摘要没提选择证书:%s" % line)
    finally:
        shutil.rmtree(tmp, ignore_errors=True)
    return why


def check_dse_export_parity(win, verbose):
    """判据⑥:「DSE → 生成画布 → 导出工程」与 `aivado generate` 必须是同一套导出参数。

    抓到过的真实问题:画布只摆 Tout,导出时再从画布反推 —— 丢了 DSE 选的
    Tin 和整套构建 defines。resnet20 导出成 Tout=32/Tin=16(违反 Tout ≤ Tin)、vgg16 Tin 16(CLI 64)、
    tinystories 的 run_sim 少 TOUT_T16/ELEM_GELU/ACC_MAXI_DW/MCIF_CREDIT_2X;而且 build_stage2.tcl
    还是模板的 POOL_T8,与同一棵树的 run_sim.sh 自相矛盾。
    判据(都不重算被测物的逻辑):
      a. 每个模型:GUI 的 _export_params() == dse_to_build.export_kwargs()(CLI 用的就是它),mode=dse;
      b. 画布上 tin_configurable 的算子,base_Tin 显示的就是 DSE 选的 Tin;
      c. 改一下画布(动一个 Tout)→ 不再冒充 DSE 结果(mode=manual-diverged);
      d. 手工画布 Tout=32 / Tin=16 → 导出被拦(errors 非空);
      e. 手工画布 Tout=32 / Tin=32:「检查 AXI 参数」的试导出报「仿真与综合档位一致」;
      f. resnet20 / gpt2_small:按 DSE 结果导出时写的选择证书、候选表、保证合同 == `aivado generate` 那一步
         dse_to_build.write_model_record 写的(逐字节;保证级别 cost-checked / trusted-cost);手工画布导出 →
         「no selection certificate (GUI export)」(改进清单第 67 条)。
    (整棵导出树逐文件相同的验证记录见 docs/archive/GUI检查与修复-2026-11-24.md:10/10 个模型 0 个文件不同。)"""
    import glob
    import json
    from PySide6 import QtWidgets
    import acc_app
    sys.path.insert(0, os.path.join(ROOT, "models"))
    import dse_to_build
    nets = sorted(glob.glob(os.path.join(ROOT, "models", "nets", "*.json")))
    #   ⚠ 还原时不能把「取到的 exec」写回 QMessageBox:它本来是从 QDialog 继承的,写回去就成了
    #     QMessageBox 自己的属性,后面 check_usability 打在 QDialog.exec 上的桩被它挡住 → 真弹模态框、挂死。
    _had_exec = "exec" in QtWidgets.QMessageBox.__dict__
    _orig_exec = QtWidgets.QMessageBox.__dict__.get("exec")
    QtWidgets.QMessageBox.exec = lambda self, *a, **k: 0          # DSE 之后「存成 .quan?」那个框
    n_bad = 0
    try:
        for path in nets:
            name = os.path.basename(path)[:-5]
            spec = json.load(open(path, encoding="utf-8"))
            dlg = acc_app.DSEDialog(win)
            dlg._model = spec; dlg._model_name = spec.get("name", name)
            dlg._gen_to_canvas()
            ep = win._export_params()
            cli = dse_to_build.export_kwargs(spec)
            why = []
            if name in ("resnet20", "gpt2_small"):
                why += _selection_record_same(win, ep, spec, name)
            if ep["mode"] != "dse":
                why.append("mode=%s(应为 dse)" % ep["mode"])
            if ep["keys"] != cli["keys"]:
                why.append("keys %s ≠ CLI %s" % (ep["keys"], cli["keys"]))
            for k, v in cli.items():
                if k != "keys" and ep["kw"].get(k) != v:
                    why.append("%s: GUI %r ≠ CLI %r" % (k, ep["kw"].get(k), v))
            want_tin = dse_to_build.canvas_config(spec)["tin"]
            for n in win.graph.all_nodes():
                if getattr(type(n), "tin_configurable", False) and int(n.get_property("base_tin")) != int(want_tin):
                    why.append("画布 %s base_Tin=%s ≠ DSE 的 %s" % (n.op_key, n.get_property("base_tin"), want_tin))
            for n in win.graph.all_nodes():
                if getattr(type(n), "tout_configurable", False):
                    n.set_property("tout", "8" if n.get_property("tout") != "8" else "16")
                    break
            if win._export_params()["mode"] != "manual-diverged":
                why.append("改了 Tout 之后仍按 DSE 导出(应为 manual-diverged)")
            if why:
                n_bad += 1
                print("  ★错 %-16s %s" % (name, ";".join(why)))
            elif verbose:
                print("  OK   %-16s GUI 导出参数 == aivado generate(%d 个构建宏)" % (name, len(cli["defines"])))
            dlg.deleteLater()
        win._load_example(["convint8", "pool"], tout_map={"convint8": 32, "pool": 32}, tin_map={"convint8": 16})
        if not win._export_params()["errors"]:
            n_bad += 1
            print("  ★错 手工画布 Tout=32/Tin=16 没被拦(违反 Tout ≤ base_Tin)")
        win._load_example(["convint8", "pool"], tout_map={"convint8": 32, "pool": 32}, tin_map={"convint8": 32})
        if "no selection certificate (GUI export)" not in win._write_selection_record(".", win._export_params()):
            n_bad += 1
            print("  ★错 手工画布导出:摘要里没写 no selection certificate (GUI export)")
        f = win._check_export_reachability()
        if not any(sev == "ok" and ("TOUT_T32" in msg and "build_stage2.tcl" in msg) for sev, msg in f):
            n_bad += 1
            print("  ★错 手工画布 Tout=32:「检查 AXI 参数」没报仿真与综合档位一致:%s" % f)
        #   逐算子档位(改进清单 33):INT8 一族 32、matrix 16、elem 8 能导出;全局档 = INT8 那一族的 32,
        #   只有偏离全局档的 matrix / elem 传 per-op Tout,生成的顶层里 elem 例化真是 8 档、公共总线取最宽。
        win._load_example(["conv", "convint8", "elem", "matrix", "pool"],
                          tout_map={"convint8": 32, "pool": 32, "conv": 32, "matrix": 16, "elem": 8},
                          tin_map={"convint8": 32, "conv": 32})
        ep = win._export_params()
        kw = ep["kw"]
        if ep["errors"] or kw["tout_tier"] != 32 or kw["op_tout"] != {"matrix": 16, "elem": 8}:
            n_bad += 1
            print("  ★错 手工画布混合档(INT8 32 / matrix 16 / elem 8):errors=%s 全局档=%s per-op=%s"
                  % (ep["errors"], kw["tout_tier"], kw["op_tout"]))
        else:
            import export_project
            g = export_project._GEN
            top = g.gen(g.ops_from_keys(ep["keys"], tout_map=kw["op_tout"], tin_map=kw["op_tin"]), "aivado_acc_flat")
            if ".ELEM_TOUT(8)" not in top or "ACC_DW = (ACC_DW_TIER > 256)" not in top:
                n_bad += 1
                print("  ★错 手工画布混合档:生成的顶层里没有 elem 8 档 / ACC_DW 没取最宽")
    finally:
        if _had_exec:
            QtWidgets.QMessageBox.exec = _orig_exec
        else:
            del QtWidgets.QMessageBox.exec
    print("DSE→画布→导出 与 aivado generate 一致:%d/%d 个模型 + 手工画布 3 项%s"
          % (len(nets) - min(n_bad, len(nets)), len(nets), "" if not n_bad else "(有错)"))
    return n_bad


def check_undo_and_reopen(win, verbose):
    """判据⑦:撤销栈与 .quan 存取。

    a. 「添加 IP」只进撤销栈 1 步(建节点 / 摆位置 / 清选中 / 选中不能各算一步),而且节点建好时的
       上色钩子在撤销 / 重做**执行当中**往栈里压命令 —— 「添加 IP → Ctrl+Z ×4 → Ctrl+Y → Ctrl+Z」
       这种操作序列在真 Windows 平台上会让进程崩溃(0xC0000005)。无头平台不一定崩,所以判据取的是根因:
       栈里多出来的命令。
    b. 撤销 / 重做之后栈的状态一致(index ≤ count;崩溃前的症状是 index 2 / count 1)。
    c. 删一个算子再撤销,算子顺序(= CSR 窗口分配)不变。
    d. 存成 .quan 再打开:能打开(多存一个节点属性会报「No property」),算子顺序不变。"""
    import tempfile
    from PySide6 import QtWidgets
    n_bad = 0
    #   本脚本不跑 Qt 事件循环,而 MainWindow 构造时挂了一个 300 ms 后铺默认示例的定时器(_initial_load)。
    #   下面 d 那一步要 processEvents 让打开后的重译跑完 —— 定时器会在那时才触发,把刚打开的画布换成默认示例
    #   (不清的话会误报「算子少了一个」)。先在这里把积压的事件清掉。
    import time
    time.sleep(0.35)
    for _ in range(5):
        QtWidgets.QApplication.processEvents()
    win._load_example(["conv", "convint8", "elem", "matrix"])
    st = win.graph.undo_stack()
    dw = next(c for c in win.op_classes if getattr(c, "op_key", "") == "depthwise")
    win._add_node(dw)
    if st.count() != 1:
        n_bad += 1
        print("  ★错 「添加 IP」进了撤销栈 %d 步(应 1 步):%s" % (st.count(), [st.text(i) for i in range(st.count())]))
    for _ in range(3):
        win._undo()
    win._redo(); win._undo(); win._redo()
    if st.index() > st.count():
        n_bad += 1
        print("  ★错 撤销 / 重做之后撤销栈不一致:index %d > count %d" % (st.index(), st.count()))
    w0 = win._win_assignment(warn=False)
    conv = next(n for n in win.graph.all_nodes() if getattr(n, "op_key", "") == "conv")
    win._select_only(conv); win._delete_selected(); win._undo()
    w1 = win._win_assignment(warn=False)
    if w0 != w1:
        n_bad += 1
        print("  ★错 删 conv 再撤销,CSR 窗口分配变了:%s → %s" % (w0, w1))
    p = os.path.join(tempfile.mkdtemp(prefix="quan_"), "t.quan")
    #   模拟旧版 GUI 存的文件:旧版改了算子 Tout,它后面的 per-op resizer 位宽不跟着变。
    #   把 conv 的 Tout 改成 16(resizer 跟到 256)再把 resizer 拨回旧值 128,然后存。
    conv = next(n for n in win.graph.all_nodes() if getattr(n, "op_key", "") == "conv")
    conv.set_property("tout", "16")
    for q in conv.output_ports()[0].connected_ports():
        if getattr(type(q.node()), "is_axi_resizer", False):
            q.node().set_property("s_dw", "128", push_undo=False)
    keys0 = win._selected_ops()
    win._write_project(p)
    warns = []
    _ow, _of = QtWidgets.QMessageBox.warning, QtWidgets.QFileDialog.getOpenFileName
    QtWidgets.QMessageBox.warning = staticmethod(lambda *a, **k: warns.append(a[1:3]))
    QtWidgets.QFileDialog.getOpenFileName = staticmethod(lambda *a, **k: (p, ""))
    try:
        win._open_project()
    finally:
        QtWidgets.QMessageBox.warning, QtWidgets.QFileDialog.getOpenFileName = _ow, _of
    for _ in range(5):                 # 打开后延后执行的那一步(_retranslate_canvas)跑完
        QtWidgets.QApplication.processEvents()
    if warns or win._selected_ops() != keys0:
        n_bad += 1
        print("  ★错 存 .quan 再打开:弹窗 %s;算子 %s → %s" % (warns, keys0, win._selected_ops()))
    #   e. 刚打开、什么都没改 → 不许判成「有未保存的修改」(旧版存的 .quan
    #      打开后,重译那一步改正了 resizer 位宽,一关窗口就问要不要保存)
    if win._is_dirty():
        n_bad += 1
        print("  ★错 刚打开的 .quan 被判成「有未保存的修改」—— 一关窗口就会问要不要保存")
    print("撤销栈 / .quan 存取:%s" % ("全部通过" if not n_bad else "有错"))
    win._load_example(list(__import__("acc_app").DEFAULT_EXAMPLE_KEYS))
    return n_bad


def check_dse_unmodeled(win, verbose):
    """判据⑤:DSE 窗口必须把【没建模的层】说出来 —— CLI 一直在说,GUI 也得说。

    `models/dse.py` 对不认识的层类型会落到 conv 通用式兜底,并在结果里带 `modeled=False`。
    CLI 的报告会大声标出来(逐层一行 + 末尾「这些层的数字不可信,整模型的数同样不可信」),
    `check_flow_smoke` 也直接判失败;GUI 的逐层表和汇总卡也要标出来。
    ⚠ 仓库里 10 个模型全是 100% 建模的,所以这条**内部永远触发不到** ——
      只有【自带模型】的用户会撞上,而那正是这条能力服务的人。

    判据取的是**用户真正看得见的东西**(渲染出来的控件文本),不去查 `modeled` 这个字段本身
    —— 查字段等于拿被测物自己的数据当判据。
    ⚠ 代价是:界面文案是双语的,所以标记词**中英都要列**,否则换个语言就变成漏判。
    """
    from PySide6 import QtWidgets
    import acc_app

    #   一个认识的层 + 一个不认识的。后者必须被标出来。
    spec = {"name": "guard_unmodeled", "layers": [
        {"name": "c0", "type": "conv", "cin": 3, "cout": 16, "h": 32, "w": 32, "ky": 3, "kx": 3},
        {"name": "x1", "type": "__no_such_op__", "cin": 16, "cout": 16, "token": 8}]}

    popups = []
    _orig_warn = QtWidgets.QMessageBox.warning
    QtWidgets.QMessageBox.warning = staticmethod(
        lambda *a, **k: popups.append(a[2] if len(a) > 2 else a))
    try:
        dlg = acc_app.DSEDialog(win)
        dlg._model = spec
        dlg._model_name = spec["name"]
        dlg._set_model_label()
        dlg._run()
        if popups:
            print("  ★错 DSE 弹窗报错: %s" % popups[0])
            dlg.deleteLater()
            return 1
        texts = [w.text() for w in dlg.results_host.findChildren(QtWidgets.QLabel)]
        tbl = dlg.results_host.findChild(QtWidgets.QTableWidget)
        if tbl is not None:
            for r in range(tbl.rowCount()):
                for c in range(tbl.columnCount()):
                    it = tbl.item(r, c)
                    if it is not None:
                        texts.append(it.text())
        blob = "\n".join(texts)
        dlg.deleteLater()
    finally:
        QtWidgets.QMessageBox.warning = _orig_warn

    MARKS = ("未建模", "not modelled", "not modeled", "unmodelled", "unmodeled")
    low = blob.lower()
    if not (any(m.lower() in low for m in MARKS) and "__no_such_op__" in blob):
        print("  ★错 DSE 窗口没有标出未建模的层 —— 自带模型的用户会看到一张干净的数字表,"
              "而 CLI 会警告")
        return 1
    if verbose:
        print("  OK   DSE 窗口标出了未建模层")
    print("DSE 未建模层提示:已标出")
    return 0


def check_usability(win, verbose):
    """判据⑥:几条【用户一打开就会撞上】的易用性问题,各立一条判据。

    判据取的都是用户看得见的结果,不是内部状态:
      a) 工具栏在默认窗口宽度下放得下(中英两种语言)。
         20 项摊一行时:默认宽 1280,英文要 1772 px、中文要 1500 px,放不下的被 Qt 折进
         最右的溢出箭头 —— 英文界面下 DSE 入口、适配视图、语言切换都在箭头里。
      b) 铺完画布后没有节点处于选中。`create_node` 默认把新节点设成选中,最后建的那个
         一直亮着;而「适配视图」的规则是"有选中就只适配选中",于是启动后第一次按 F
         是放大到一个 resizer,不是显示全图。
      c) 「未保存」的判断:刚铺好的画布不算改动(否则一关窗口就问要不要保存);
         改一个参数算改动;进出一次子图不算改动(子图是只读的)。
      d) 自带的默认画布过「检查 AXI 参数」不能有警告。按设计不连线的对外引脚不能报成"悬空口",
         否则同一个弹窗里会和随后那句「…无悬空…可导出」自相矛盾。
      e) EN 模式下,画布、对话框、报告区里不许出现中文。这条是**运行时**把 GUI 走一遍,
         补的正是 check_gui_i18n.py 看不见的那一类:文字以【变量】进 T()(节点名、端口名、
         属性值、ops_builtin.json 里的标签)。

    ★看不见什么:画面好不好看、布局挤不挤;以及只在真显示平台上才出现的问题
      (例:缩小后清画布的那个崩溃,offscreen 下复现不出来,见 acc_app.CardNodeItem)。
    """
    import re
    from PySide6 import QtWidgets
    import acc_app
    import acc_nodes
    import i18n

    n_bad = 0
    app = QtWidgets.QApplication.instance()
    cjk = re.compile(r"[一-鿿]")

    def settle():
        """把排在事件循环里的零延时任务跑完。节点标题/端口名的翻译、黑字、适配视图都是
        `QTimer.singleShot(0, …)` 推迟到空闲时做的;无头跑没有事件循环,不主动转几圈,
        读到的就是翻译之前的原文(不转几圈会报几十条假阳性)。"""
        for _ in range(8):
            app.processEvents()

    # ---- a) 工具栏放得下 ----
    #   无头平台上不能直接问 Qt 要宽度:offscreen 用的是一套回落字体,同一个工具栏在这里
    #     量出来 1962 px,而在真 Windows 上是 1127 px —— 直接比会永远判失败。
    #     所以无头时改用【按字数估】:每项 28 px 边距 + 拉丁字符 6.5 px + 汉字 12.5 px。
    #     这三个系数是拿真 Windows 上逐项量到的宽度校出来的(如 "Design Space Exploration"
    #     24 字 → 167 px、「检查 AXI 参数」→ 107 px),估值比实测略大,偏保守。
    #     有真显示平台时就用 Qt 自己量的。
    headless = app.platformName() in ("offscreen", "minimal")

    def toolbar_width(tb):
        if not headless:
            return tb.sizeHint().width(), "实测"
        total = 0.0
        for act in tb.actions():
            wd = tb.widgetForAction(act)
            if act.isSeparator():
                total += 6
            elif isinstance(wd, QtWidgets.QComboBox):
                total += 50
            else:
                text = act.text() or (wd.text() if isinstance(wd, QtWidgets.QAbstractButton) else "")
                if text:
                    n_cjk = len(cjk.findall(text))
                    total += 28 + 12.5 * n_cjk + 6.5 * (len(text) - n_cjk)
        return int(total), "按字数估"

    lang0 = i18n.current_lang()
    try:
        for lang in ("en", "zh"):
            i18n.set_lang(lang)
            w = acc_app.MainWindow()
            tb = w.findChildren(QtWidgets.QToolBar)[0]
            (need, how), have = toolbar_width(tb), w.width()
            if need > have:
                n_bad += 1
                print("  ★错 工具栏放不下(%s):需要 %d px(%s),默认窗口只有 %d px —— 多出来的会被折进溢出箭头"
                      % (lang, need, how, have))
            elif verbose:
                print("  OK   工具栏(%s)需要 %d px(%s)≤ 默认窗口 %d px" % (lang, need, how, have))
            w._skip_close_prompt = True
            w.deleteLater()
    finally:
        i18n.set_lang(lang0)

    # ---- b) 铺完画布后没有选中 ----
    win._load_example(list(acc_app.DEFAULT_EXAMPLE_KEYS))
    sel = [n.name() for n in win.graph.selected_nodes()]
    if sel:
        n_bad += 1
        print("  ★错 铺完默认画布后还有节点处于选中:%s —— 「适配视图」会只适配它" % ", ".join(sel))

    # ---- c) 未保存判断 ----
    if win._is_dirty():
        n_bad += 1
        print("  ★错 刚铺好的画布被判成「有未保存的修改」—— 一关窗口就会问要不要保存")
    src = next((n for n in win.graph.all_nodes() if getattr(n, "op_key", "") == "conv"), None)
    if src is None:
        n_bad += 1
        print("  ★错 默认画布上找不到 conv 节点 —— 下面几条判据会变成空转")
    else:
        win._enter_subview("conv", src)
        win._exit_subview()
        if win._is_dirty():
            n_bad += 1
            print("  ★错 进出一次子图后画布被判成「有未保存的修改」(子图是只读的)")
        node = next(n for n in win.graph.all_nodes() if getattr(n, "op_key", "") == "conv")
        node.set_property("tout", "16")
        if not win._is_dirty():
            n_bad += 1
            print("  ★错 改了算子的 Tout,画布却仍被判成「没有修改」—— 关窗口会直接丢掉")
        win._load_example(list(acc_app.DEFAULT_EXAMPLE_KEYS))

    # ---- d) / e) 都要开对话框:模态框无头跑会挂住,截下来只读内容 ----
    shown = []          # (来源, 文本)
    icons = []          # 每个弹出过的 QMessageBox 的图标
    box_text = []       # …和它的正文

    def _collect(widget, kind):
        for w in [widget] + widget.findChildren(QtWidgets.QWidget):
            for attr in ("text", "title", "windowTitle", "toolTip", "placeholderText", "toPlainText"):
                f = getattr(w, attr, None)
                if callable(f):
                    try:
                        shown.append(("%s/%s.%s" % (kind, type(w).__name__, attr), str(f())))
                    except Exception:
                        pass
            if isinstance(w, QtWidgets.QComboBox):
                shown.extend((kind + "/下拉项", w.itemText(i)) for i in range(w.count()))
            if isinstance(w, QtWidgets.QTableWidget):
                for c in range(w.columnCount()):
                    h = w.horizontalHeaderItem(c)
                    if h is not None:
                        shown.append((kind + "/表头", h.text()))
                for r in range(w.rowCount()):
                    for c in range(w.columnCount()):
                        it = w.item(r, c)
                        if it is not None:
                            shown.append((kind + "/表格", it.text()))
            if isinstance(w, (QtWidgets.QMenu, QtWidgets.QToolBar)):
                for act in w.actions():
                    #   撤销/重做是 NodeGraphQt 自己拼的("&Undo property <节点名>"),不归我们翻译
                    if not act.text().lstrip("&").startswith(("Undo", "Redo")):
                        shown.append((kind + "/菜单项", act.text()))

    def _collect_graph(kind):
        for n in win.graph.all_nodes():
            shown.append((kind + "/节点标题", str(n.view.name)))
            for p in list(n.input_ports()) + list(n.output_ports()):
                getter = "get_input_text_item" if p.type_() == "in" else "get_output_text_item"
                try:
                    shown.append((kind + "/端口", getattr(n.view, getter)(p.view).toPlainText()))
                except Exception:
                    pass
            for name, wdg in n.view.widgets.items():
                for getter in ("get_label", "get_value"):
                    try:
                        shown.append(("%s/节点属性[%s]" % (kind, name), str(getattr(wdg, getter)())))
                    except Exception:
                        pass
                try:
                    cw = wdg.get_custom_widget()
                    if isinstance(cw, QtWidgets.QCheckBox):
                        shown.append(("%s/节点复选框[%s]" % (kind, name), cw.text()))
                    if isinstance(cw, QtWidgets.QComboBox):
                        shown.extend(("%s/节点下拉[%s]" % (kind, name), cw.itemText(i))
                                     for i in range(cw.count()))
                except Exception:
                    pass

    where = {"k": "对话框"}
    _orig_exec = QtWidgets.QDialog.exec

    def _fake_exec(self, *a, **k):
        _collect(self, where["k"])
        if isinstance(self, QtWidgets.QMessageBox):
            icons.append(self.icon())
            box_text.append(self.text())
            for s in (self.text(), self.informativeText(), self.detailedText()):
                shown.append((where["k"] + "/弹窗", s))
        return 0

    _static = {}
    for kind in ("information", "warning", "critical", "question"):
        _static[kind] = getattr(QtWidgets.QMessageBox, kind)
        setattr(QtWidgets.QMessageBox, kind, staticmethod(
            lambda parent, title, text, *a, **k: (shown.append(("弹窗", str(title))),
                                                  shown.append(("弹窗", str(text))),
                                                  QtWidgets.QMessageBox.Ok)[-1]))
    QtWidgets.QDialog.exec = _fake_exec
    n_scanned = 0
    try:
        # ---- d) 默认画布过「检查 AXI 参数」 ----
        i18n.set_lang("zh")
        win._load_example(list(acc_app.DEFAULT_EXAMPLE_KEYS))
        icons.clear()
        where["k"] = "检查AXI"
        win._check_axi()
        if not icons:
            n_bad += 1
            print("  ★错 「检查 AXI 参数」没有弹出结果框 —— 这条判据会变成空转")
        elif icons[-1] != QtWidgets.QMessageBox.Information:
            n_bad += 1
            print("  ★错 自带的默认画布过「检查 AXI 参数」带警告/错误:%s"
                  % re.sub(r"<[^>]+>", " ", box_text[-1])[:200])

        # ---- e) EN 模式下不许有中文 ----
        i18n.set_lang("en")
        shown.clear()
        en_win = acc_app.MainWindow()          # 工具栏/菜单在构造时求值,得用 EN 重建一个窗口
        _collect(en_win, "主窗口")
        en_win._skip_close_prompt = True
        en_win.deleteLater()
        allk = sorted(getattr(acc_nodes, "_BUILTIN_NODE_MAP", {}))
        win._load_example(allk)
        settle()
        _collect_graph("画布")
        shown.append(("报告区", win.report.toPlainText()))
        for n in list(win.graph.all_nodes()):
            where["k"] = "配置框:" + type(n).__name__
            if getattr(n, "op_key", ""):
                win._open_node_config(n)
            elif win._is_axi_iface(n):
                win._open_axi_config(n)
        for fn in ("_show_addr_map", "_check_axi", "_refresh"):
            where["k"] = fn
            getattr(win, fn)()
            shown.append(("报告区", win.report.toPlainText()))
        for k in allk:
            if k in acc_nodes.OP_INTERNALS:
                src = next(n for n in win.graph.all_nodes() if getattr(n, "op_key", "") == k)
                win._enter_subview(k, src)
                settle()
                _collect_graph("子图")
                shown.append(("子图/报告区", win.report.toPlainText()))
                win._exit_subview()
        for ex in acc_app.EXAMPLES:
            win._load_example(*ex[1:])
            settle()
            _collect_graph("示例画布")
        #   故意保留中文的:语言选择器里每种语言用它自己的名字写
        allow = {"中文", "Language / 语言"}
        leaks = {}
        for kind, s in shown:
            if s and s not in allow and cjk.search(s):
                leaks.setdefault(s, kind)
        if leaks:
            n_bad += 1
            print("  ★错 EN 模式下仍有 %d 条文字带中文(T() 查不到会回落原文、而且不报错):" % len(leaks))
            for s, kind in sorted(leaks.items(), key=lambda kv: kv[1])[:25]:
                print("        [%s] %s" % (kind, s.replace("\n", "\\n")[:90]))
            if len(leaks) > 25:
                print("        …还有 %d 条" % (len(leaks) - 25))
        elif verbose:
            print("  OK   EN 模式:扫了 %d 条界面文字,没有中文" % len(shown))
        n_scanned = len(shown)
    finally:
        QtWidgets.QDialog.exec = _orig_exec
        for kind, fn in _static.items():
            setattr(QtWidgets.QMessageBox, kind, fn)
        i18n.set_lang(lang0)
        win._load_example(list(acc_app.DEFAULT_EXAMPLE_KEYS))

    if n_scanned < 300:
        n_bad += 1
        print("  ★错 EN 模式只扫到 %d 条界面文字 —— 太少,这条判据多半在空转,先查这里。" % n_scanned)
    print("易用性判据(工具栏/选中/未保存/默认画布检查/EN 无中文):%s"
          % ("全部通过" if n_bad == 0 else "%d 条不过" % n_bad))
    return n_bad


def main():
    try:                                               # 输出编码要先设:--help 在 parse_args 里就打印,晚了在 cp1252 的管道上会报 UnicodeEncodeError
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    except (AttributeError, ValueError):
        pass
    ap = argparse.ArgumentParser(description="GUI 无头冒烟:内置示例能加载")
    ap.add_argument("-v", "--verbose", action="store_true")
    a = ap.parse_args()
    try:
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    except (AttributeError, ValueError):
        pass

    #   必须在 import Qt 之前设:否则没有 X/显示的机器上 import 就崩
    os.environ.setdefault("QT_QPA_PLATFORM", "offscreen")
    sys.path.insert(0, os.path.join(ROOT, "gui"))

    try:
        import PySide6            # noqa: F401
        import NodeGraphQt        # noqa: F401
    except ImportError as e:
        print("SKIP —— 没装 GUI 依赖(%s)。装法见 REPRODUCE.md:" % e)
        print('  pip install PySide6-Essentials NodeGraphQt "setuptools<81"')
        print("  ★这不是通过,是跳过。check_all.py 会显示成 SKIP。")
        return 2

    from PySide6 import QtWidgets
    try:
        import acc_app
    except Exception as e:                     # 模块级语法/导入错误
        print("★import gui/acc_app.py 失败:%s: %s" % (type(e).__name__, e))
        return 1

    app = QtWidgets.QApplication.instance() or QtWidgets.QApplication([])
    print("Qt 平台 = %s   PySide6 %s   NodeGraphQt %s"
          % (os.environ["QT_QPA_PLATFORM"], PySide6.__version__,
             getattr(NodeGraphQt, "__version__", "?")))

    try:
        win = acc_app.MainWindow()
    except Exception as e:
        print("★MainWindow() 实例化失败:%s: %s" % (type(e).__name__, e))
        return 1
    print("MainWindow 实例化 OK")

    examples = getattr(acc_app, "EXAMPLES", [])
    if not examples:
        print("★acc_app.EXAMPLES 是空的 —— 内置示例没了?这项检查会变成空转,先修这里。")
        return 1

    #   判据要独立于"上一版建出几个节点"(那只证明没变,不证明对,见 独立判据 那条铁律)。
    #     用的判据 = **示例点名的每个算子都得真出现在画布上**。这正是真出过的坑:
    #     `_load_example` 里 `valid_keys = [k for k in op_keys if k in by_key]` 会把没注册的 key
    #     【静默丢掉】——画布上没有该算子、导出的工程也没有,却一句警告都不打
    #     (gui/acc_nodes.py 的注释记着 depthwise 就是这么漏的)。
    import acc_nodes
    known = set(getattr(acc_nodes, "_BUILTIN_NODE_MAP", {}))
    if not known:
        print("★拿不到 acc_nodes._BUILTIN_NODE_MAP —— 判据会退化成「节点数>0」,先修这里。")
        return 1

    #   判据③:加载内置示例时,状态栏不许弹「位宽不支持」。
    #     判据取的是**用户真正看见的那句话**(钩 QStatusBar.showMessage),不去重算
    #     合法档集合 —— 重算等于拿被测物自己的逻辑当判据。
    #     防的问题:「宽路件」DmaWide/CpuUpsizer 的 `m_dw` **就是** DRAM_DW,合法档是
    #     `_LEGAL_DRAM_DW`(含 32),不是 `_LEGAL_DW`(64/128/256/512)。用错集合时,
    #     DRAM_DW=32(= DEFAULT_DRAM_DW,GUI 启动时铺的演示画布)一开窗状态栏就报「位宽 32 不支持」——
    #     **GUI 对自己的默认画布报警**;EXAMPLES 里多数条目不写 dram_dw、都走这条默认路。
    status_msgs = []
    _orig_show = QtWidgets.QStatusBar.showMessage

    def _tap(self, text, timeout=0):
        status_msgs.append(text)
        return _orig_show(self, text, timeout)

    QtWidgets.QStatusBar.showMessage = _tap

    def _width_warns():
        return [m for m in status_msgs
                if ("位宽" in m and "不支持" in m) or ("Width" in m and "unsupported" in m)]

    bad = 0
    for ex in examples:
        title, keys = ex[0], ex[1]
        with_resizer = ex[2] if len(ex) > 2 else False
        tout_map = ex[3] if len(ex) > 3 else None
        dram_dw = ex[4] if len(ex) > 4 else None
        try:
            status_msgs.clear()
            win._load_example(keys, with_resizer=with_resizer,
                              tout_map=tout_map, dram_dw=dram_dw)
            warns = _width_warns()
            nodes = win.graph.all_nodes()
            n_edge = sum(len(p.connected_ports())
                         for n in nodes for p in n.output_ports())
            on_canvas = {getattr(type(n), "op_key", None) for n in nodes}
            #   只要求"已注册的算子"都在(示例里若写了个不存在的 key,那是 EXAMPLES 自己的错,
            #   由 acc_nodes 里那条 assert 与下面的 unknown 提示负责,不算加载失败)
            want = [k for k in keys if k in known]
            missing = [k for k in want if k not in on_canvas]
            unknown = [k for k in keys if k not in known]
            ok = len(nodes) > 0 and n_edge > 0 and not missing and not warns
            bad += 0 if ok else 1
            note = ""
            if missing:
                note += "  ★画布上缺算子: %s" % ",".join(missing)
            if warns:
                note += "  ★状态栏弹了位宽警告(DRAM_DW=%s): %s" % (
                    dram_dw if dram_dw else "默认", warns[0])
            if unknown:
                note += "  ⚠EXAMPLES 里有未注册的 key: %s" % ",".join(unknown)
            if a.verbose or not ok or unknown:
                print("  %-4s %-44s 节点 %3d 连线 %3d 算子 %s%s"
                      % ("OK" if ok else "★错", title[:44], len(nodes), n_edge,
                         ",".join(want), note))
            else:
                print("  OK   %-44s 节点 %3d 连线 %3d 算子齐 %d/%d"
                      % (title[:44], len(nodes), n_edge, len(want), len(want)))
        except Exception as e:
            bad += 1
            print("  ★错 %-44s %s: %s" % (title[:44], type(e).__name__, e))

    bad += check_freeform(win, ROOT, a.verbose)
    bad += check_dse(win, a.verbose)
    bad += check_dse_export_parity(win, a.verbose)
    bad += check_undo_and_reopen(win, a.verbose)
    bad += check_dse_unmodeled(win, a.verbose)
    n_before = bad
    bad += check_usability(win, a.verbose)

    print("\n%d/%d 条内置示例加载成功" % (len(examples) - min(n_before, len(examples)), len(examples)))
    if bad:
        print("FAIL")
        return 1
    print("PASS")
    return 0


if __name__ == "__main__":
    sys.exit(main())
