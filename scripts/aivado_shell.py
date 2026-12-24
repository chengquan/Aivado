#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""aivado_shell.py —— Aivado 的交互式命令行(用法上照 dc_shell:进提示符敲命令,`start_gui` 把图形界面拉起来)。

    python aivado.py shell                     进提示符
    python aivado.py shell -f flow.aiv         先执行脚本里的命令,再进提示符(脚本里写了 exit 就直接结束)
    python aivado.py shell -x "read_model models/nets/resnet20.json; run_dse; report_hw"
    python aivado.py shell -gui                进提示符的同时打开图形界面
    echo "read_model …" | python aivado.py shell      标准输入不是终端时:读完就结束(加 -i 则照样按交互方式读)

一个会话里有一个「当前设计」(一张模型层表)和它的 DSE 结果;命令都作用在它上面:

    read_model models/nets/resnet20.json      读层表(read_hf 读 HuggingFace 的 config.json)
    set_board zcu102 / set_fixed_hw Tout=8 Tin=16
    check_design                               层表有没有硬件处理不了的填法
    run_dse                                    选硬件、估延迟(相当于 dc 的 compile)
    report_hw / report_latency / report_dse    看结果
    write_project out/r20                      导出完整的 SoC 工程
    run_sim                                    在导出的工程里跑 RTL 仿真
    start_gui                                  打开算子画布;当前设计跑过 DSE 的话,画布上就是它选的那套 SoC
    report_canvas                              把画布上的算子和检查结果印到命令行

图形界面和命令行是同一个进程、同一个会话:界面开着的时候提示符照样能敲命令,命令在界面线程里执行。
`help` 列全部命令,`help <命令>` 看一条的用法。`aivado.py` 原有的子命令(dse、generate、build、prepare、deploy、doctor、check …)
在提示符里也能直接敲,等于另开一个进程去跑。

实现上的两点:
  · 读键盘的是一个后台线程,主线程从队列里取命令。这样界面开着时主线程可以去跑 Qt 的事件循环,用一个定时器来取命令;
    界面关掉后主线程回到「阻塞着等下一条」。从头到尾只有那一个线程在读标准输入。
  · 命令函数里凡是会 sys.exit 的(dse 的读文件、校验都这么报错)都在分发处接住:报错只结束这一条命令,不结束会话。
"""
from __future__ import print_function
import contextlib
import io
import json
import os
import queue
import shlex
import subprocess
import sys
import threading
import time

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
for _p in (HERE, os.path.join(ROOT, "models")):
    if _p not in sys.path:
        sys.path.insert(0, _p)
import aivado_i18n  # noqa: E402


def T(zh, en):
    return en if aivado_i18n.LANG == "en" else zh


PASS_THROUGH = ("import-hf", "dse", "generate", "build", "new", "prepare", "deploy", "quickstart", "doctor", "check")


class ShellError(Exception):
    """命令用错了 / 前置条件不满足:只印一行说明。"""


class Session(object):
    def __init__(self):
        self.model = None          # 当前设计:层表(dict)
        self.model_path = None
        self.board = None          # set_board 给的名字(None = 默认 ZCU102)
        self.lut = None            # set_budget -lut
        self.fixed = None          # set_fixed_hw 的 dict
        self.per_layer = None      # run_dse 的逐层结果
        self.ub = None             # run_dse 选定的整网硬件
        self.project = None        # 最近一次 write_project 的目录
        self.app = None            # Qt 应用(start_gui 之后)
        self.win = None            # 主窗口
        self.history = []
        self.quit = False
        self.failed = 0            # 失败的命令数(非交互模式下决定退出码)
        self.exit_code = None      # exit N 给的 N
        self.batch = False         # -x / -f(没有终端)/ 管道:遇错即停(除非 -k),退出码反映成败
        self.keep_going = False    # -k / --keep-going

    # ---- 取用时的前置条件 ----
    def need_model(self):
        if self.model is None:
            raise ShellError(T("还没有当前设计。先 read_model <层表.json>(现成的:list_models)。",
                               "no current design yet. Run read_model <net.json> first (ready-made ones: list_models)."))
        return self.model

    def need_dse(self):
        self.need_model()
        if self.ub is None:
            raise ShellError(T("还没有 DSE 结果。先 run_dse。", "no DSE result yet. Run run_dse first."))
        return self.ub

    def invalidate(self):
        self.per_layer = self.ub = None


S = Session()
COMMANDS = {}      # 名字 -> (函数, 用法, 说明, 分组)
GROUPS = [("design", ("设计", "Design")), ("dse", ("DSE", "DSE")), ("report", ("报告", "Reports")),
          ("project", ("工程", "Project")), ("gui", ("GUI", "GUI")), ("shell", ("会话", "Session"))]


def command(name, usage, zh, en, group):
    def deco(fn):
        COMMANDS[name] = (fn, usage, (zh, en), group)
        return fn
    return deco


def _flag(args, name):
    """取走一个开关(-full 这种),返回它在不在。"""
    if name in args:
        args.remove(name)
        return True
    return False


def _done(args, usage):
    """选项都取走之后还剩东西:说出来,不悄悄忽略(多半是写错的选项)。"""
    if args:
        raise ShellError(T("不认识的参数 %s。用法:%s", "unexpected argument(s) %s. Usage: %s") % (" ".join(args), usage))


def _opt(args, name, conv=str):
    """取走一个带值的选项(-n 8 这种),没给返回 None。"""
    if name not in args:
        return None
    i = args.index(name)
    if i + 1 >= len(args):
        raise ShellError(T("%s 后面要跟一个值", "%s needs a value") % name)
    v = args[i + 1]
    del args[i:i + 2]
    try:
        return conv(v)
    except ValueError:
        raise ShellError(T("%s 的值 %r 不对", "bad value %r for %s") % ((name, v) if aivado_i18n.LANG != "en" else (v, name)))


def _dse():
    import dse
    return dse


# ============================ 设计 ============================
@command("read_model", "read_model <net.json>", "读一张模型层表,作为当前设计", "read a model layer table as the current design", "design")
def cmd_read_model(args):
    if len(args) != 1:
        raise ShellError("usage: read_model <net.json>")
    dse = _dse()
    import check_config
    path = dse.resolve_net_arg(args[0])                # 路径,或 models/nets/ 里的名字(带不带 .json 都行;现成的:list_models)
    m = dse._load_spec(path, T("层表", "layer table"), expect=None)
    if not check_config.report(check_config.check_net(m), T("层表 %s", "layer table %s") % path, stream=sys.stdout):
        raise ShellError(T("没有读入(先把上面几处改对)。", "not loaded (fix the items above first)."))
    check_config.report_warnings(check_config.check_net_warnings(m), T("层表 %s", "layer table %s") % path, stream=sys.stdout)
    S.model, S.model_path = m, os.path.abspath(path)
    S.invalidate()
    print(T("当前设计:%s(%d 层)。下一步:run_dse", "current design: %s (%d layers). Next: run_dse")
          % (m.get("name", os.path.basename(path)), len(m["layers"])))


@command("read_hf", "read_hf <HF dir|config.json> [-token N] [-o net.json]",
         "读 HuggingFace 的 config.json,转成层表并作为当前设计(-o 另存一份)",
         "read a HuggingFace config.json, convert it to a layer table and make it the current design (-o also saves it)", "design")
def cmd_read_hf(args):
    token = _opt(args, "-token", int)
    out = _opt(args, "-o")
    if len(args) != 1:
        raise ShellError("usage: read_hf <HF dir|config.json> [-token N] [-o net.json]")
    dse = _dse()
    import hf2net
    p = args[0]
    if os.path.isdir(p):
        p = os.path.join(p, "config.json")
    cfg = dse._load_spec(p, "HF config")
    if cfg.get("text_config"):
        cfg = cfg["text_config"]
    kw = {} if token is None else {"token": token}
    spec = hf2net.convert(cfg, **kw)
    if out:
        import aivado_io
        try:
            aivado_io.ensure_out_file(out, T("-o 的输出文件", "the -o output file"))
        except aivado_io.UserError as e:
            raise ShellError(e.message)
        io.open(out, "w", encoding="utf-8").write(json.dumps(spec, ensure_ascii=False, indent=1) + "\n")
        print(T("层表另存为 %s", "layer table saved to %s") % out)
    S.model, S.model_path = spec, (os.path.abspath(out) if out else None)
    S.invalidate()
    print(T("当前设计:%s(%d 层)。下一步:run_dse", "current design: %s (%d layers). Next: run_dse")
          % (spec.get("name", "?"), len(spec["layers"])))


@command("list_models", "list_models", "列出仓库里现成的层表和 HF config", "list the layer tables and HF configs shipped in the repo", "design")
def cmd_list_models(args):
    _done(args, "list_models")
    for sub, what in (("nets", T("层表(read_model)", "layer tables (read_model)")),
                      ("hf_configs", T("HuggingFace config(read_hf)", "HuggingFace configs (read_hf)"))):
        d = os.path.join(ROOT, "models", sub)
        if os.path.isdir(d):
            print("%s  models/%s/" % (what, sub))
            for f in sorted(os.listdir(d)):
                if f.endswith(".json"):
                    print("   " + f)


@command("current_design", "current_design", "当前设计是哪一个、设了哪些约束", "show the current design and its constraints", "design")
def cmd_current_design(args):
    _done(args, "current_design")
    dse = _dse()
    if S.model is None:
        print(T("(没有当前设计)", "(no current design)"))
    else:
        print(T("设计    %s(%d 层)%s", "design      %s (%d layers)%s")
              % (S.model.get("name", "?"), len(S.model["layers"]), ("  <- " + S.model_path) if S.model_path else ""))
    print(T("板子    %s(LUT 预算 %s)", "board       %s (LUT budget %s)") % (dse.BOARD, "{:,}".format(dse.ZCU102_LUT)))
    print(T("固定硬件 %s", "fixed hw    %s") % (", ".join("%s=%s" % kv for kv in S.fixed.items()) if S.fixed
                                                   else T("无(由 DSE 选)", "none (the DSE picks)")))
    print(T("DSE     %s", "DSE         %s") % (T("已跑", "done") if S.ub else T("没跑", "not run")))
    print(T("工程    %s", "project     %s") % (S.project or "-"))
    st = _canvas_state()
    what = {None: T("没开", "closed"),
            "same": T("开着,画布 = 这份 DSE 结果", "open, canvas = this DSE result"),
            "diverged": T("开着,★画布在摆上去之后被改过(write_project 要写明 -canvas 或 -dse)",
                          "open, ★canvas edited since it was placed (write_project needs -canvas or -dse)"),
            "other": T("开着,画布上是别的设计(不是命令行摆上去的)", "open, the canvas shows another design (not placed by the shell)")}[st]
    print("GUI     %s" % what)


@command("check_design", "check_design", "检查当前设计:层表的填法、算子库有没有这些层、权重放不放得下",
         "check the current design: layer-table settings, whether the operator library has these layers, whether the weights fit", "design")
def cmd_check_design(args):
    _done(args, "check_design")
    m = S.need_model()
    dse = _dse()
    import check_config
    ok = check_config.report(check_config.check_net(m), T("当前设计", "the current design"), stream=sys.stdout)
    check_config.report_warnings(check_config.check_net_warnings(m), T("当前设计", "the current design"), stream=sys.stdout)
    unmod = sorted({L.get("type", "?") for L in m["layers"] if dse._normalize_layer_type(L)[1] not in dse._MODELED_TYPES})
    if unmod:
        ok = False
        print(T("★算子库没有的层类型:%s", "★layer types missing from the operator library: %s") % ", ".join(unmod))
    wt, _ = dse.weight_bytes_lower(m)
    fit = dse.weights_fit_zcu102(m)
    print(T("权重下界 %.1f MiB / 窗口 %d MiB:%s", "weights: lower bound %.1f MiB / window %d MiB: %s")
          % (wt / 1048576.0, dse.WT_WINDOW_BYTES // 1048576, T("放得下", "fit") if fit else T("★放不下", "★do NOT fit")))
    print(T("check_design:%s", "check_design: %s") % (T("通过", "passed") if ok and fit else T("有问题,见上", "problems found, see above")))
    if not (ok and fit):
        raise ShellError("")                       # 非交互模式下算失败(退出码非 0);话上面已经说了


# ============================ DSE ============================
@command("set_board", "set_board <%s>", "按哪块板子的资源预算选硬件", "which board's resource budget to pick hardware for", "dse")
def cmd_set_board(args):
    dse = _dse()
    if len(args) != 1:
        raise ShellError("usage: set_board <%s>" % "|".join(sorted(dse.BOARDS)))
    name, cal = dse.set_board(args[0], None)
    S.board, S.lut = args[0], None
    S.invalidate()
    print(T("预算按 %s 算。", "budget set for %s.") % name
          + ("" if cal else T(" 成本模型只在 ZCU102 上标定过,结论当相对比较看。",
                               " The cost model is calibrated on ZCU102 only; read the results as relative comparisons.")))


@command("set_budget", "set_budget -lut <N>", "直接给 LUT 总量(别的板子,或者只用一部分逻辑)",
         "give the total LUT count directly (another board, or only part of the fabric)", "dse")
def cmd_set_budget(args):
    lut = _opt(args, "-lut", int)
    if lut is None or lut <= 0 or args:
        raise ShellError("usage: set_budget -lut <N>   (N > 0)")
    name, _cal = _dse().set_board(None, lut)
    S.lut = lut
    S.invalidate()
    print(T("预算按 %s 算。", "budget set for %s.") % name)


@command("set_fixed_hw", "set_fixed_hw Tout=<8|16|32|64> [Tin=<n>] [DRAM_DW=<n>] [buf=<bytes>]",
         "把硬件的一部分钉死(用户自己定硬件的流程),其余仍由 DSE 搜",
         "fix part of the hardware (the user-driven flow); the DSE still searches the rest", "dse")
def cmd_set_fixed_hw(args):
    dse = _dse()
    if not args:
        ok_vals = dse.fixed_hw_values()
        raise ShellError("usage: set_fixed_hw Tout=<8|16|32|64> [Tin=<n>] [DRAM_DW=<n>] [buf=<bytes>]\n"
                         + "\n".join("  %-8s %s" % (k, " / ".join(str(x) for x in v)) for k, v in ok_vals.items()))
    try:
        fx = dse.parse_fixed_hw(",".join(args))     # 和 dse --fixed-hw、generate --fixed-hw 同一个解析
    except ValueError as e:
        raise ShellError("set_fixed_hw " + str(e))
    S.fixed = fx
    S.invalidate()
    print(T("固定硬件:%s(remove_fixed_hw 取消)。run_dse 按它估,write_project 导出的也是它。",
            "fixed hardware: %s (remove_fixed_hw clears it). run_dse estimates with it and write_project exports it.")
          % ", ".join("%s=%s" % kv for kv in fx.items()))


@command("remove_fixed_hw", "remove_fixed_hw", "取消 set_fixed_hw,硬件重新由 DSE 选", "clear set_fixed_hw; the DSE picks the hardware again", "dse")
def cmd_remove_fixed_hw(args):
    _done(args, "remove_fixed_hw")
    S.fixed = None
    S.invalidate()
    print(T("已取消固定硬件。", "fixed hardware cleared."))


@command("run_dse", "run_dse [-top N]", "对当前设计跑 DSE:选硬件、估每层延迟(相当于 dc 的 compile)",
         "run the DSE on the current design: pick the hardware and estimate each layer (like compile in dc)", "dse")
def cmd_run_dse(args):
    top = _opt(args, "-top", int) or 3
    _done(args, "run_dse [-top N]")
    m = S.need_model()
    dse = _dse()
    t0 = time.time()
    S.per_layer = dse.explore(m, fixed_hw=S.fixed, topn=max(1, top))
    S.ub = dse.unified_best(m, S.per_layer, S.fixed)
    dse._report_conclusion(m, S.ub)
    print(T("run_dse 用时 %.2f 秒。接着看:report_latency、report_hw、report_dse -full;导出:write_project <目录>;图形界面:start_gui",
            "run_dse took %.2f s. Next: report_latency, report_hw, report_dse -full; export: write_project <dir>; GUI: start_gui")
          % (time.time() - t0))
    if S.win is not None and S.ub is not None:
        _push_design_to_gui()


# ============================ 画布和命令行的设计是不是同一个 ============================
def _canvas_state():
    """图形界面开着时,画布上的设计和命令行这边的 DSE 结果是什么关系:
         None       界面没开
         "same"     画布就是命令行摆上去的那份(用户没改过决定导出结果的东西)
         "diverged" 命令行摆上去之后,用户在画布上改过(加 / 删算子、改参数、改位宽)
         "other"    画布上是别的设计(没从命令行摆过:默认示例、打开的工程、界面里自己跑的 DSE)
    比的是导出签名(算子、各算子的选项、位宽、外设裁剪、CSR 窗口),不含节点位置。"""
    if S.win is None:
        return None
    try:
        sig = S.win._export_signature()
    except Exception:
        return "other"                             # 画布读不出来(界面正在关):当成不是命令行的那份
    pushed = getattr(S, "pushed_sig", None)
    if pushed is None:
        return "other"
    return "same" if sig == pushed else "diverged"


def _note_canvas_differs():
    """report_* 的末尾:画布上已经不是这份 DSE 结果时说一声,免得把上面的数当成画布上那套硬件的。"""
    st = _canvas_state()
    if st == "diverged":
        print(T("★注意:画布在命令行摆上去之后被改过。上面是 DSE 结果,不是画布上现在的设计。"
                "看画布:report_canvas;导出画布:write_project <目录> -canvas;让画布回到 DSE 结果:run_dse。",
                "★note: the canvas was edited after the shell placed the design on it. The numbers above are the DSE result, "
                "not what is on the canvas now. See the canvas: report_canvas; export it: write_project <dir> -canvas; "
                "put the DSE result back on the canvas: run_dse."))
    elif st == "other" and S.ub is not None:
        print(T("(画布上现在是另一个设计,不是这份 DSE 结果;run_dse 会把它摆上去。)",
                "(the canvas currently shows a different design, not this DSE result; run_dse places it there.)"))


# ============================ 报告 ============================
@command("report_design", "report_design", "当前设计的概况:层数、各类层的个数、精度、权重大小",
         "summary of the current design: layer count, layers per type, precision, weight size", "report")
def cmd_report_design(args):
    m = S.need_model()
    dse = _dse()
    by = {}
    for L in m["layers"]:
        t = dse._normalize_layer_type(L)[1]
        by[t] = by.get(t, 0) + 1
    wt, _ = dse.weight_bytes_lower(m)
    print(T("设计  %s", "design     %s") % m.get("name", "?"))
    print(T("层数  %d(%s)", "layers     %d (%s)") % (len(m["layers"]), ", ".join("%s %d" % kv for kv in sorted(by.items(), key=lambda kv: -kv[1]))))
    print(T("精度  %s", "precision  %s") % dse.model_precision(m))
    print(T("权重  下界 %.1f MiB", "weights    lower bound %.1f MiB") % (wt / 1048576.0))


@command("report_hw", "report_hw", "选定的硬件、各档阵列的 LUT / DSP 估计和装不装得下", "the chosen hardware and the LUT / DSP estimate of every array tier", "report")
def cmd_report_hw(args):
    _done(args, "report_hw")
    S.need_dse()
    _dse()._report_unified_hw(S.model, S.per_layer, S.ub)
    _note_canvas_differs()


def _print_shell_wording(fn):
    """dse.py 的报告末尾有几句提示是按命令行写的(--brief / --full)。在这个命令行里对应的是 report_dse [-all|-full]、
    report_latency -all,所以把那几句换成这里的写法再印(报告的数字一个字不动)。"""
    import contextlib
    import io as _io
    buf = _io.StringIO()
    with contextlib.redirect_stdout(buf):
        fn()
    out = []
    for ln in buf.getvalue().splitlines():
        if "--brief" in ln or "--full" in ln:
            body = ln.lstrip()
            if body.startswith(("(三档", "(Three", "(three")):
                continue                      # 三档的说明在这里由各命令自己的提示代替
            if body.startswith("(--brief"):
                #   「(--brief:只列最慢的 N 层;其余 M 层合计 X%。去掉 --brief 每层一行全列)」→ 只留中间那句,怎么看全部由命令自己的提示说
                pad = ln[:len(ln) - len(body)]
                body = "(" + body[len("(--brief"):].lstrip(":: ")
                for tail in ("。去掉 --brief", ". Drop --brief", ". Without --brief", ". Omit --brief"):
                    if tail in body:
                        body = body[:body.index(tail)] + ")"
                ln = pad + body
            ln = ln.replace("--brief", "report_dse").replace("--full", "report_dse -full")
        out.append(ln)
    print("\n".join(out))


@command("report_latency", "report_latency [-all]", "选定硬件下每层多少拍、占多少、受限于什么(默认只列最慢的 8 层)",
         "cycles, share and bottleneck of each layer on the chosen hardware (default: the 8 slowest layers)", "report")
def cmd_report_latency(args):
    full = _flag(args, "-all")
    _done(args, "report_latency [-all]")
    S.need_dse()
    _print_shell_wording(lambda: _dse()._report_under_unified(S.ub, brief=not full))
    if not full:
        print(T("(看全部的层:report_latency -all)", "(all layers: report_latency -all)"))
    _note_canvas_differs()


@command("report_dse", "report_dse [-all|-full]", "DSE 的结论和最慢的几层;-all 每层一行;-full 再加附录(每层各自的最优配置,transformer 有两千多行)",
         "the DSE conclusions and the slowest layers; -all lists every layer; -full adds the appendix (per-layer best configurations; 2000+ lines for transformers)", "report")
def cmd_report_dse(args):
    full = _flag(args, "-full")
    every = _flag(args, "-all")
    _done(args, "report_dse [-all|-full]")
    S.need_dse()
    _print_shell_wording(lambda: _dse().report(S.model, S.per_layer, 3, brief=not (full or every), fixed_hw=S.fixed, full=full))
    if not (full or every):
        print(T("(每层一行:report_dse -all;再加每层各自最优配置的附录:report_dse -full)",
                "(one line per layer: report_dse -all; plus the appendix of per-layer best configurations: report_dse -full)"))
    _note_canvas_differs()


@command("report_weights", "report_weights", "权重占多少、放不放得进 SoC 的权重窗口", "weight footprint and whether it fits the SoC's weight window", "report")
def cmd_report_weights(args):
    S.need_model()
    _dse()._report_weight_budget(S.model)


# ============================ 工程 ============================
def _write_canvas_project(dest):
    """把画布上现在的设计导出成工程:和界面里「导出工程」同一套参数、同一条检查,只是不弹框。"""
    win = S.win
    keys = win._selected_ops()
    if not keys:
        raise ShellError(T("画布是空的,没有可导出的算子。", "the canvas is empty; nothing to export."))
    ep = win._export_params(keys)
    if ep["errors"]:
        title, msg = ep["errors"][0]
        raise ShellError("%s\n%s" % (title, msg))
    errs, _warns, _oks = win._axi_findings(probe_export=False)
    if errs:
        for it in errs:
            print("  [%s] %s" % (T("错误", "error"), it))
        raise ShellError(T("画布的检查有 %d 个错误,没有导出(report_canvas 看全部)。",
                           "the canvas check reports %d error(s); nothing exported (report_canvas shows all).") % len(errs))
    gui_dir = os.path.join(ROOT, "gui")
    if gui_dir not in sys.path:
        sys.path.insert(0, gui_dir)
    import export_project
    #   说明用命令行这边的语言自己写(ep["note"] 跟的是界面的语言,两边可能不一样)
    print({"dse": T("画布没有改过:按 DSE 结果导出(与 write_project 不加 -canvas、与 aivado generate 相同)。",
                    "the canvas is unchanged: exporting the DSE result (same as write_project without -canvas and as aivado generate)."),
           "manual-diverged": T("画布在「DSE → 画布」之后改过:按画布导出,DSE 选的构建宏不写进工程。",
                                "the canvas was edited after DSE -> canvas: exporting the canvas; the build macros the DSE chose are not written."),
           "manual": T("按画布导出(手工设计)。", "exporting the canvas (hand-made design).")}.get(ep.get("mode"), ep["note"]))
    sys.stdout.flush()
    export_project.export(ep["keys"], dest, gen_module="aivado_acc_flat", **ep["kw"])
    kw = ep["kw"]
    print(T("画布:算子 %s,阵列档 tout_tier=%s,DRAM_DW=%s。", "canvas: operators %s, tout_tier=%s, DRAM_DW=%s.")
          % (ep["keys"], kw.get("tout_tier"), kw.get("dram_dw")))


@command("write_project", "write_project <dir> [-force] [-canvas | -dse]",
         "导出完整工程(RTL / 仿真 / 驱动 / 脚本)。默认导出 DSE 选的 SoC;-canvas 导出画布上现在的设计;"
         "画布被改过时必须写明 -canvas 或 -dse。目录非空时要 -force",
         "export a complete project (RTL / simulation / drivers / scripts). Default: the SoC the DSE chose; -canvas exports "
         "what is on the canvas now; once the canvas was edited you must say -canvas or -dse. -force for a non-empty directory", "project")
def cmd_write_project(args):
    force = _flag(args, "-force")
    from_canvas, from_dse = _flag(args, "-canvas"), _flag(args, "-dse")
    if len(args) != 1 or (from_canvas and from_dse):
        raise ShellError("usage: write_project <dir> [-force] [-canvas | -dse]")
    if from_canvas and S.win is None:
        raise ShellError(T("-canvas 要图形界面开着。先 start_gui。", "-canvas needs the GUI open. Run start_gui first."))
    if not from_canvas and not from_dse and _canvas_state() == "diverged":
        #   不替用户猜:这时候「当前设计」有两个版本,悄悄导出哪一个都可能不是他以为的那个。
        raise ShellError(T("画布在命令行摆上去之后被改过,现在有两个设计。写明要导出哪一个:\n"
                           "  write_project <目录> -canvas    画布上现在的设计(与界面里「导出工程」相同)\n"
                           "  write_project <目录> -dse       DSE 选的那套(画布上的改动不算)",
                           "the canvas was edited after the shell placed the design on it, so there are two designs now. Say which one:\n"
                           "  write_project <dir> -canvas    what is on the canvas now (same as Export in the GUI)\n"
                           "  write_project <dir> -dse       the SoC the DSE chose (canvas edits ignored)"))
    if not from_canvas:
        S.need_model()
    import aivado_io
    try:
        dest = aivado_io.ensure_out_dir(args[0], T("目标目录", "destination"), create=False)
    except aivado_io.UserError as e:
        raise ShellError(e.message)
    if os.path.isdir(dest) and os.listdir(dest) and not force:
        raise ShellError(T("%s 里已经有东西。换个目录,或者加 -force(同名文件会被覆盖)。",
                           "%s is not empty. Use another directory, or add -force (files of the same name are overwritten).") % dest)
    if from_canvas:
        _write_canvas_project(dest)
        S.project = dest
        print(T("工程在 %s。接着:run_sim(RTL 仿真对 golden)", "project written to %s. Next: run_sim (RTL simulation vs. golden)") % dest)
        return
    m = S.model
    import dse_to_build
    if not dse_to_build.check_model_for_generate(m, T("当前设计", "the current design")):
        raise ShellError(T("没有导出。", "nothing exported."))
    #   set_fixed_hw 之后导出的就是钉的那套硬件。
    try:
        cmd, cfg = dse_to_build.generate_project(m, dest, S.fixed)
    except dse_to_build.FixedHwError as e:
        raise ShellError(("set_fixed_hw: " if S.fixed else "") + str(e))
    for ln in dse_to_build.fixed_hw_notes(m, S.fixed, cfg):
        print(ln)
    print((T("硬件(set_fixed_hw 钉的):%s  阵列 Tin×Tout = %s×%s  算子 %s", "hardware (pinned by set_fixed_hw): %s  array Tin×Tout = %s×%s  operators %s")
           if S.fixed else T("DSE 选:%s  阵列 Tin×Tout = %s×%s  算子 %s", "DSE picked: %s  array Tin×Tout = %s×%s  operators %s"))
          % (cfg["family"], cfg["tin"], cfg["tout"], cfg["keys"]))
    sys.stdout.flush()
    rc = subprocess.run(cmd).returncode
    if rc != 0:
        raise ShellError(T("导出脚本失败(退出码 %d)。", "the export script failed (exit code %d).") % rc)
    dse_to_build.write_model_record(m, S.model_path or T("(命令行会话)", "(shell session)"), dest, S.fixed)
    S.project = dest
    print(T("工程在 %s。接着:run_sim(RTL 仿真对 golden)", "project written to %s. Next: run_sim (RTL simulation vs. golden)") % dest)


def _wsl_path(p):
    p = os.path.abspath(p).replace("\\", "/")
    return "/mnt/%s%s" % (p[0].lower(), p[2:]) if len(p) > 1 and p[1] == ":" else p


@command("run_sim", "run_sim [目标 | all]", "在最近导出的工程里跑 RTL 仿真(Windows 上经 WSL;要 Verilator 5)",
         "run the RTL simulation in the most recently written project (through WSL on Windows; needs Verilator 5)", "project")
def cmd_run_sim(args):
    if not S.project or not os.path.exists(os.path.join(S.project, "run_sim.sh")):
        raise ShellError(T("还没有导出过工程。先 write_project <目录>。", "no project written yet. Run write_project <dir> first."))
    tgt = " ".join(args)
    sys.stdout.flush()
    if os.name == "nt":
        rc = subprocess.run(["wsl", "--", "bash", "-lc", "cd '%s' && bash run_sim.sh %s" % (_wsl_path(S.project), tgt)]).returncode
    else:
        rc = subprocess.run(["bash", "run_sim.sh"] + args, cwd=S.project).returncode
    print(T("run_sim 结束,退出码 %d。", "run_sim finished, exit code %d.") % rc)
    if rc != 0:
        raise ShellError("")


# ============================ GUI ============================
def _push_design_to_gui(ask=True):
    """把当前设计的 DSE 结果摆到画布上(与 GUI 里「DSE → 生成画布」同一条路)。
    ask=True:画布上有没保存的修改时界面先弹框问;刚打开的窗口(start_gui)不问 —— 那上面只有默认示例。"""
    import dse_to_build
    win = S.win
    #   画布还是上一次由命令行摆上去的那份(用户在界面里没改过设计)时不问:那不是用户的修改。
    #   用导出签名(算子、各算子的选项、位宽)来比,不用整张画布的指纹 —— 后者含节点位置,装载后自动排版一下就变了。
    mine = getattr(S, "pushed_sig", None) is not None and win._export_signature() == S.pushed_sig
    if ask and not mine and hasattr(win, "_confirm_discard") and not win._confirm_discard():
        print(T("画布上有没保存的修改,没有替换。", "the canvas has unsaved changes; not replaced."))
        return
    cfg = dse_to_build.canvas_config(S.model)
    tin_map = {k: int(cfg["tin"]) for k in cfg["keys"]} if cfg.get("tin") else None
    win._load_example(cfg["keys"], tout_map=cfg["tout_map"], dram_dw=cfg["dram_dw"], tin_map=tin_map)
    win._project_path = None
    win._touched = True
    win._update_title()
    if hasattr(win, "_set_dse_binding"):
        win._set_dse_binding(S.model.get("name", "design"), dse_to_build.export_kwargs(S.model))
    if S.app is not None:
        S.app.processEvents()                  # 让装载后的收尾(排版、翻译)跑完,再记指纹
    S.pushed_sig = win._export_signature()
    print(T("画布:%s,阵列 Tin×Tout = %s×%s,算子 %s。", "canvas: %s, array Tin×Tout = %s×%s, operators %s.")
          % (cfg["family"], cfg["tin"], cfg["tout"], cfg["keys"]))


def _forget_if_mine(w):
    """画布还是命令行摆上去的那份(用户没动过)时,关窗不必问「要不要保存」:标成干净的。"""
    try:
        if getattr(S, "pushed_sig", None) is not None and w._export_signature() == S.pushed_sig:
            w._mark_clean()
    except Exception:
        pass


@command("start_gui", "start_gui", "打开算子画布。当前设计跑过 DSE 的话,画布上摆的就是它选的那套 SoC;界面开着时提示符照样可用",
         "open the operator canvas. If the current design has a DSE result the canvas shows the SoC it chose; the prompt stays usable", "gui")
def cmd_start_gui(args):
    if S.win is not None:
        S.win.raise_()
        S.win.activateWindow()
        print(T("图形界面已经开着。", "the GUI is already open."))
        return
    import importlib.util
    miss = [m for m in ("PySide6", "NodeGraphQt") if importlib.util.find_spec(m) is None]
    if miss:
        raise ShellError(T("缺依赖 %s。装法:py -3.12 -m pip install PySide6-Essentials NodeGraphQt \"setuptools<81\"(要原生 Windows 的 Python)",
                           "missing dependencies %s. Install: py -3.12 -m pip install PySide6-Essentials NodeGraphQt \"setuptools<81\" "
                           "(needs a native Windows Python)") % ", ".join(miss))
    gui_dir = os.path.join(ROOT, "gui")
    if gui_dir not in sys.path:
        sys.path.insert(0, gui_dir)
    import acc_app
    S.app, S.win = acc_app.create_app_and_window()
    #   主窗口构造后 300 ms 才装默认示例(MainWindow 里的 singleShot);先把事件泵过那一下,
    #   否则下面摆上去的设计会被随后到来的默认示例盖掉。
    t_end = time.time() + 0.8
    while time.time() < t_end:
        S.app.processEvents()
        time.sleep(0.01)
    print(T("图形界面已打开。stop_gui 关掉它;report_canvas 把画布上的检查结果印到这里。",
            "GUI opened. stop_gui closes it; report_canvas prints the canvas check results here."))
    if S.model is not None and S.ub is not None:
        _push_design_to_gui(ask=False)
    elif S.model is not None:
        print(T("(当前设计还没跑 DSE:run_dse 之后画布会换成它选的那套 SoC)", "(the current design has no DSE result yet: after run_dse the canvas switches to the SoC it picks)"))


@command("stop_gui", "stop_gui", "关掉图形界面(会话和当前设计都还在)", "close the GUI (the session and the current design stay)", "gui")
def cmd_stop_gui(args):
    if S.win is None:
        print(T("图形界面没开。", "the GUI is not open."))
        return
    w, S.win = S.win, None
    _forget_if_mine(w)
    w.close()                          # 用户在界面里改过而没保存时,界面自己会弹框问
    if S.app is not None:
        S.app.processEvents()
    if w.isVisible():                  # 关窗时用户选了「取消」(有没保存的修改)
        S.win = w
        print(T("没有关:画布上有没保存的修改。", "not closed: the canvas has unsaved changes."))
    else:
        print(T("图形界面已关。", "GUI closed."))


@command("report_canvas", "report_canvas", "画布上有哪些算子,以及「检查 AXI 参数」的错误和警告",
         "the operators on the canvas and the errors / warnings of \"Check AXI Params\"", "gui")
def cmd_report_canvas(args):
    if S.win is None:
        raise ShellError(T("图形界面没开。先 start_gui。", "the GUI is not open. Run start_gui first."))
    keys = S.win._selected_ops()
    print(T("画布上的算子:%s", "operators on the canvas: %s") % (", ".join(keys) or "-"))
    errs, warns, oks = S.win._axi_findings(probe_export=False)
    for tag, items in ((T("错误", "error"), errs), (T("警告", "warning"), warns)):
        for it in items:
            print("  [%s] %s" % (tag, it))
    print(T("检查:%d 个错误、%d 个警告、%d 项通过%s", "check: %d error(s), %d warning(s), %d passed%s")
          % (len(errs), len(warns), len(oks), T(";有错误时导出会被拦住", "; export is blocked while there are errors") if errs else ""))


# ============================ 会话 ============================
@command("help", "help [命令]", "列出全部命令,或看一条命令的用法", "list all commands, or show the usage of one", "shell")
def cmd_help(args):
    if args:
        c = COMMANDS.get(args[0])
        if c is None:
            raise ShellError(T("没有 %r 这个命令。", "there is no command %r.") % args[0])
        print("  " + c[1])
        print("  " + T(*c[2]))
        return
    w = max(len(n) for n, v in COMMANDS.items() if v[3] != "_alias")
    for g, title in GROUPS:
        print(T(*title))
        for name, (fn, usage, desc, grp) in COMMANDS.items():
            if grp == g:
                print("  %-*s  %s" % (w, name, T(*desc)))
    print(T("某条命令的参数:help <命令>", "arguments of a command: help <command>"))
    print(T("aivado.py 的子命令也能直接敲(另开进程):%s", "aivado.py subcommands also work here (in a separate process): %s") % " ".join(PASS_THROUGH))
    print(T("一行多条命令用 ; 隔开;# 之后是注释;命令末尾加 > 文件 或 >> 文件 把输出存下来。",
            "separate several commands on a line with ; -- text after # is a comment -- end a command with > file or >> file to save its output."))
    if LINE_EDIT is None:
        pass                                                 # -x / 脚本 / 管道:没有提示符,不提行编辑
    elif LINE_EDIT == "plain":
        print(T("这个终端没有行编辑:Tab 补全和跨会话的历史要在真的控制台里(Windows 的终端 / PowerShell / cmd,或装了 readline 的 Python)才有。",
                "no line editing in this terminal: Tab completion and the saved history need a real console "
                "(Windows Terminal / PowerShell / cmd, or a Python with readline)."))
    else:
        print(T("Tab 补全命令名、选项、文件名和现成的模型名;上下键翻历史(跨会话存在 %s,history -all 列出来)。",
                "Tab completes command names, options, file names and the shipped model names; up / down recall the history "
                "(kept across sessions in %s; history -all lists it).") % (_history_path() or T("(不保存)", "(not saved)")))


@command("source", "source <脚本>", "执行一个脚本文件里的命令(一行一条)", "run the commands in a script file (one per line)", "shell")
def cmd_source(args):
    if len(args) != 1:
        raise ShellError("usage: source <file>")
    if not os.path.isfile(args[0]):
        raise ShellError(T("找不到脚本 %r", "script not found: %r") % args[0])
    try:
        lines = io.open(args[0], encoding="utf-8-sig").read().splitlines()
    except (OSError, UnicodeDecodeError) as e:
        raise ShellError(T("读不了脚本 %r:%s", "cannot read script %r: %s") % (args[0], getattr(e, "strerror", None) or e))
    for i, ln in enumerate(lines, 1):
        if S.quit:
            break
        if ln.strip() and not ln.strip().startswith("#"):
            print("aivado> " + ln)
        f0 = S.failed
        execute_line(ln)
        if S.failed > f0 and not S.keep_going:
            #   脚本里有一条失败:后面的多半建立在它上面(read_model 没读进来,run_dse 就没有意义),不再往下跑
            raise ShellError(T("脚本 %s 停在第 %d 行(上一条命令失败;要接着跑后面的,启动时加 -k)",
                               "script %s stopped at line %d (the command failed; start with -k to keep going)") % (args[0], i))


@command("history", "history [-all]", "这次会话敲过的命令;-all 连以前各次会话存下来的一起列",
         "the commands entered in this session; -all also lists those saved from earlier sessions", "shell")
def cmd_history(args):
    lines = (list(_SAVED) if _flag(args, "-all") else []) + list(S.history)
    for i, h in enumerate(lines, 1):
        print("%4d  %s" % (i, h))


@command("set_language", "set_language <zh|en>", "切换输出语言", "switch the output language", "shell")
def cmd_set_language(args):
    if len(args) != 1 or args[0] not in ("zh", "en"):
        raise ShellError("usage: set_language <zh|en>")
    aivado_i18n.LANG = args[0]
    os.environ["AIVADO_LANG"] = args[0]            # 子进程(dse、generate …)跟着走
    print(T("输出语言:中文", "output language: English"))


@command("echo", "echo <文字>", "原样印出来", "print the text", "shell")
def cmd_echo(args):
    print(" ".join(args))


@command("pwd", "pwd", "当前目录", "the current directory", "shell")
def cmd_pwd(args):
    print(os.getcwd())


@command("cd", "cd <目录>", "换当前目录", "change the current directory", "shell")
def cmd_cd(args):
    if len(args) != 1:
        raise ShellError("usage: cd <dir>")
    if not os.path.isdir(args[0]):
        raise ShellError((T("%r 是个文件,不是目录。", "%r is a file, not a directory.") if os.path.exists(args[0])
                          else T("没有 %r 这个目录(当前在 %s)。", "there is no directory %r (currently in %s).")) % ((args[0],) if os.path.exists(args[0]) else (args[0], os.getcwd())))
    try:
        os.chdir(args[0])
    except OSError as e:
        raise ShellError(T("进不了 %r:%s", "cannot enter %r: %s") % (args[0], e.strerror or e))
    print(os.getcwd())


@command("ls", "ls [目录]", "列目录", "list a directory", "shell")
def cmd_ls(args):
    if len(args) > 1:
        raise ShellError("usage: ls [dir]")
    d = args[0] if args else "."
    if os.path.isfile(d):
        print(d)
        return
    if not os.path.isdir(d):
        raise ShellError(T("没有 %r 这个目录(当前在 %s)。", "there is no directory %r (currently in %s).") % (d, os.getcwd()))
    try:
        names = sorted(os.listdir(d))
    except OSError as e:
        raise ShellError(T("列不了 %r:%s", "cannot list %r: %s") % (d, e.strerror or e))
    for n in names:
        print(n + ("/" if os.path.isdir(os.path.join(d, n)) else ""))


@command("sh", "sh <系统命令>", "跑一条系统命令", "run a system command", "shell")
def cmd_sh(args):
    if not args:
        raise ShellError("usage: sh <command>")
    sys.stdout.flush()
    if subprocess.run(" ".join(args), shell=True).returncode != 0:
        raise ShellError("")


@command("exit", "exit [N]", "结束会话(quit 也行);exit N 让进程以退出码 N 结束", "end the session (quit works too); exit N ends the process with exit code N", "shell")
def cmd_exit(args):
    if len(args) > 1 or (args and not args[0].lstrip("-").isdigit()):
        raise ShellError("usage: exit [N]")
    if args:
        S.exit_code = int(args[0]) & 0xFF
    S.quit = True


COMMANDS["quit"] = (cmd_exit, "quit", ("结束会话", "end the session"), "_alias")
COMMANDS["gui_start"] = (cmd_start_gui, "gui_start", ("同 start_gui", "same as start_gui"), "_alias")
COMMANDS["gui_stop"] = (cmd_stop_gui, "gui_stop", ("同 stop_gui", "same as stop_gui"), "_alias")


# ============================ 分发 ============================
def _split_commands(line):
    """按不在引号里的 ; 切开,并去掉 # 之后的注释。"""
    out, cur, q = [], [], None
    for ch in line:
        if q:
            cur.append(ch)
            if ch == q:
                q = None
        elif ch in "\"'":
            q = ch
            cur.append(ch)
        elif ch == "#":
            break
        elif ch == ";":
            out.append("".join(cur))
            cur = []
        else:
            cur.append(ch)
    out.append("".join(cur))
    return [c.strip() for c in out if c.strip()]


def _tokens(text):
    lex = shlex.shlex(text, posix=False)       # posix=False:Windows 路径里的反斜杠原样留着
    lex.whitespace_split = True
    lex.commenters = ""
    toks = list(lex)
    return [t[1:-1] if len(t) >= 2 and t[0] == t[-1] and t[0] in "\"'" else t for t in toks]


def execute(text):
    """执行一条命令(不含 ;)。任何错误都只结束这一条。"""
    ok = _execute(text)
    if not ok:
        S.failed += 1
    return ok


def _execute(text):
    """execute 的本体。返回 True = 这条命令成功。"""
    try:
        toks = _tokens(text)
    except ValueError as e:
        print(T("引号没配对:%s", "unbalanced quotes: %s") % e)
        return False
    if not toks:
        return True
    redirect = None
    for op in (">>", ">"):
        if op in toks[1:]:
            i = toks.index(op, 1)
            if i + 1 >= len(toks):
                print(T("%s 后面要跟文件名", "%s needs a file name") % op)
                return False
            redirect, toks = (toks[i + 1], "a" if op == ">>" else "w"), toks[:i]
            break
    name, args = toks[0], toks[1:]
    if name.replace("_", "-") in PASS_THROUGH and name not in COMMANDS:
        sys.stdout.flush()
        return subprocess.run([sys.executable, os.path.join(ROOT, "aivado.py"), name.replace("_", "-")] + args).returncode == 0
    c = COMMANDS.get(name)
    if c is None:
        import difflib
        near = difflib.get_close_matches(name, list(COMMANDS) + list(PASS_THROUGH), n=1)
        print(T("没有 %r 这个命令%s(help 列出全部)", "there is no command %r%s (help lists all)")
              % (name, (T(";是不是 %s?", "; did you mean %s?") % near[0]) if near else ""))
        return False
    out, ok = None, True
    try:
        if redirect:
            import aivado_io
            try:
                out = io.open(aivado_io.ensure_out_file(redirect[0], T("%s 后面的输出文件", "the output file after %s") % (">>" if redirect[1] == "a" else ">")),
                              redirect[1], encoding="utf-8")
            except aivado_io.UserError as e:
                print(e.message)
                return False
            except OSError as e:
                print(T("写不了 %r:%s", "cannot write %r: %s") % (redirect[0], e.strerror or e))
                return False
        #   命令里往 stderr 写的说明(dse 的报错都走 stderr)并到标准输出,和别的输出保持先后次序
        with contextlib.redirect_stderr(out or sys.stdout), (contextlib.redirect_stdout(out) if out else contextlib.nullcontext()):
            c[0](list(args))
    except ShellError as e:
        ok = False
        if str(e):
            print(str(e))
    except SystemExit as e:                    # dse / check_config 的报错路径是 sys.exit:只结束这一条命令
        ok = e.code in (None, 0)
        if e.code not in (None, 0) and not isinstance(e.code, int):
            print(e.code)
    except KeyboardInterrupt:
        ok = False
        print(T("(这条命令被 Ctrl+C 打断)", "(command interrupted by Ctrl+C)"))
    except Exception as e:                     # 命令内部的意外:说明类型,不把会话带走
        ok = False
        print(T("命令 %s 出错:%s: %s", "command %s failed: %s: %s") % (name, type(e).__name__, e))
    finally:
        if out:
            out.close()
            print(T("输出存到 %s", "output saved to %s") % redirect[0])
    return ok


def execute_line(line):
    for c in _split_commands(line):
        if S.quit:
            return
        ok = execute(c)
        sys.stdout.flush()
        if S.app is not None:
            S.app.processEvents()
        if not ok and S.batch and not S.keep_going:
            #   非交互(-x / 管道 / 没有终端的 -f):一条失败就停,后面的多半建立在它上面。-k 接着跑。
            print(T("(上一条命令失败,后面的没有执行;要接着跑加 -k)", "(the command above failed; the rest was not run. Add -k to keep going)"))
            S.quit = True
            return


# ============================ 补全 ============================
#   complete() 只看「光标之前的那段文字」,返回(正在补的那个词从哪开始, 候选的完整写法)。
#   两种行编辑(readline、Windows 控制台上内置的那个)都调它,所以补全的规则只有这一份。
_OPTIONS = {"read_hf": ["-token", "-o"], "run_dse": ["-top"], "report_latency": ["-all"], "report_dse": ["-all", "-full"],
            "write_project": ["-force", "-canvas", "-dse"], "set_budget": ["-lut"], "history": ["-all"]}
_FIXED_HW_VALUES = {"Tout": (8, 16, 32, 64), "Tin": (8, 16, 32, 64, 128)}


def _json_names(sub, skip=()):
    d = os.path.join(ROOT, "models", sub)
    try:
        return sorted(f[:-5] for f in os.listdir(d) if f.endswith(".json") and f[:-5] not in skip)
    except OSError:
        return []


def _path_candidates(prefix, dirs_only=False, ext=None):
    """文件名补全。目录后面带分隔符(接着还能往下补);分隔符跟用户已经敲的那种走。带空格的路径加引号。"""
    quote = prefix[:1] if prefix[:1] in ("\"", "'") else ""
    body = prefix[len(quote):]
    sep = "\\" if ("\\" in body and "/" not in body) else "/"
    cut = max(body.rfind("/"), body.rfind("\\")) + 1
    head, base = body[:cut], body[cut:]
    try:
        names = sorted(os.listdir(os.path.expanduser(head) if head else "."))
    except OSError:
        return []
    fold = (lambda s: s.lower()) if os.name == "nt" else (lambda s: s)
    out = []
    for n in names:
        if not fold(n).startswith(fold(base)) or (n.startswith(".") and not base.startswith(".")):
            continue
        is_dir = os.path.isdir(os.path.join(os.path.expanduser(head) if head else ".", n))
        if not is_dir and (dirs_only or (ext and not n.lower().endswith(ext))):
            continue
        q = quote or ("\"" if " " in head + n else "")
        out.append(q + head + n + (sep if is_dir else q))
    return out


def _word_start(text):
    """光标前那一段里,当前这条命令从哪开始、当前这个词从哪开始(引号里的空格和 ; 不算分隔)。"""
    cmd_at = word_at = 0
    q = None
    for i, ch in enumerate(text):
        if q:
            if ch == q:
                q = None
        elif ch in "\"'":
            q = ch
        elif ch == ";":
            cmd_at = word_at = i + 1
        elif ch in " \t":
            word_at = i + 1
    return cmd_at, word_at


def complete(text):
    """text = 提示符后面到光标为止的文字。返回 (词的起始下标, [候选])。"""
    cmd_at, word_at = _word_start(text)
    cur = text[word_at:]
    before = text[cmd_at:word_at].split()
    names = sorted(n for n in list(COMMANDS) + list(PASS_THROUGH))
    if not before:                                           # 第一个词:命令名
        return word_at, [n for n in names if n.startswith(cur)]
    name = before[0]
    if before[-1] in (">", ">>"):                            # 重定向的目标文件
        return word_at, _path_candidates(cur)
    cands = []
    if cur.startswith("-") or (not cur and name in _OPTIONS and name not in ("write_project", "read_hf")):
        cands += [o for o in _OPTIONS.get(name, []) if o.startswith(cur) and o not in before]
    if name == "help":
        cands += [n for n in names if n.startswith(cur) and n in COMMANDS]
    elif name == "read_model":
        cands += [n for n in _json_names("nets") if n.startswith(cur)] + _path_candidates(cur, ext=".json")
    elif name in ("prepare", "deploy", "build"):
        cands += [n for n in _json_names("deploy", skip=("check_manifests",)) if n.startswith(cur)] + _path_candidates(cur, ext=".json")
    elif name == "set_board":
        try:
            cands += [b for b in sorted(_dse().BOARDS) if b.startswith(cur)]
        except Exception:                                    # 补全不值得为了读不到板子表而报错
            pass
    elif name == "set_language":
        cands += [x for x in ("zh", "en") if x.startswith(cur)]
    elif name == "set_fixed_hw":
        key, eq, _val = cur.partition("=")
        if eq and key in _FIXED_HW_VALUES:
            cands += ["%s=%d" % (key, v) for v in _FIXED_HW_VALUES[key] if ("%s=%d" % (key, v)).startswith(cur)]
        else:
            done = {b.partition("=")[0] for b in before[1:]}
            cands += [k + "=" for k in ("Tout", "Tin", "DRAM_DW", "buf") if k.startswith(cur) and k not in done]
    elif name in ("cd", "ls", "write_project"):
        if not cur.startswith("-"):
            cands += _path_candidates(cur, dirs_only=True)
    elif name in ("read_hf", "source", "sh", "dse", "generate", "import-hf", "import_hf", "new", "quickstart"):
        if not cur.startswith("-"):
            cands += _path_candidates(cur, ext=".json" if name in ("dse", "generate") else None)
    return word_at, cands


def _common_prefix(words):
    p = os.path.commonprefix(words)
    if os.name == "nt" and len(words) > 1:                   # 文件名不分大小写时,按不分大小写取公共前缀
        low = os.path.commonprefix([w.lower() for w in words])
        p = words[0][:len(low)]
    return p


# ============================ 历史 ============================
HIST_MAX = 1000


def _history_path():
    """跨会话的历史文件。环境变量 AIVADO_SHELL_HISTORY 可以换位置;设成空串 = 不存。"""
    p = os.environ.get("AIVADO_SHELL_HISTORY")
    if p is None:
        p = os.path.join(os.path.expanduser("~"), ".aivado_shell_history")
    return p or None


def _history_load():
    p = _history_path()
    if not p or not os.path.isfile(p):
        return []
    try:
        lines = [ln.rstrip("\r\n") for ln in io.open(p, encoding="utf-8", errors="replace")]
    except OSError:
        return []
    lines = [ln for ln in lines if ln.strip()]
    if len(lines) > HIST_MAX + 200:                          # 长了就截到最近的 HIST_MAX 条
        lines = lines[-HIST_MAX:]
        try:
            io.open(p, "w", encoding="utf-8").write("\n".join(lines) + "\n")
        except OSError:
            pass
    return lines[-HIST_MAX:]


def _history_append(line):
    p = _history_path()
    if not p:
        return
    try:
        with io.open(p, "a", encoding="utf-8") as f:
            f.write(line + "\n")
    except OSError:
        pass                                                 # 主目录不可写:历史只在这次会话里有,不影响别的


# ============================ 行编辑 ============================
#   三种读法,interactive() 开始时选一种(help 的末尾会说现在用的是哪种):
#     readline   能 import readline 时(Linux / macOS / WSL;Windows 上装了 pyreadline3 也算)—— 补全和历史交给它
#     console    Windows 原生 Python、标准输入输出都是真的控制台时 —— 下面这个内置的小编辑器(只用标准库 msvcrt)
#     plain      其余情形(-i 强行按交互读、IDE 里的假终端)—— 就是 input(),没有补全
LINE_EDIT = None          # None = 这次不是交互会话(-x、脚本、管道)
_SAVED = []                # 以前各次会话存下来的历史(上下键能翻到)


def _display_width(s):
    import unicodedata
    return sum(2 if unicodedata.east_asian_width(c) in ("W", "F") else (0 if unicodedata.combining(c) else 1) for c in s)


def _show_candidates(cands, write):
    """把候选列出来(多于 60 个只列前 60 个)。"""
    short = [c.rstrip("\"'") for c in cands]
    short = [os.path.basename(c.rstrip("/\\")) + ("/" if c.endswith(("/", "\\")) else "") if ("/" in c or "\\" in c) else c for c in short]
    more = len(short) - 60
    short = short[:60]
    cols = max(20, __import__("shutil").get_terminal_size((100, 24)).columns)
    w = max(_display_width(c) for c in short) + 2
    per = max(1, cols // w)
    for i in range(0, len(short), per):
        write("".join(c + " " * (w - _display_width(c)) for c in short[i:i + per]).rstrip() + "\n")
    if more > 0:
        write(T("…… 还有 %d 个\n", "... and %d more\n") % more)


def _apply_completion(buf, pos, write=None):
    """在 buf 的 pos 处按一次 Tab。返回 (新 buf, 新 pos, 要不要重画整行)。"""
    start, cands = complete(buf[:pos])
    if not cands:
        return buf, pos, False
    cur = buf[start:pos]
    if len(cands) == 1:
        new = cands[0] + ("" if cands[0].endswith(("/", "\\", "=")) else " ")
    else:
        new = _common_prefix(cands)
        if len(new) <= len(cur):                             # 补不动了:把候选列出来
            if write:
                write("\n")
                _show_candidates(cands, write)
            return buf, pos, True
    if new.endswith(" ") and buf[pos:pos + 1] == " ":
        new = new[:-1]
    return buf[:start] + new + buf[pos:], start + len(new), False


def _console_vt_ok():
    """Windows 控制台:打开「虚拟终端序列」(清到行尾要用)。打不开就不用内置编辑器。"""
    try:
        import ctypes
        k = ctypes.windll.kernel32
        h = k.GetStdHandle(-11)
        mode = ctypes.c_uint32()
        if not k.GetConsoleMode(h, ctypes.byref(mode)):
            return False
        return bool(k.SetConsoleMode(h, mode.value | 0x0004)) or bool(mode.value & 0x0004)
    except Exception:
        return False


class ConsoleLineEditor(object):
    """Windows 控制台上的行编辑:左右 / Home / End / Delete / 退格、上下键翻历史、Tab 补全、Esc 清行。
    getwch 一次读一个键(功能键是两段:'\\x00' 或 '\\xe0' 再跟一个码)。每次改动重画当前这一行:
    回到行首、印提示符和内容、清到行尾,再回到行首印到光标为止 —— 这样中文等宽字符不用自己算列。
    内容比窗口宽时只显示光标附近的一段。getwch / write 可以换成别的,测试时用。"""

    def __init__(self, history, getwch=None, write=None, columns=None):
        self.history = history                     # 与会话共用的列表(只读;新的一行由调用方追加)
        if getwch is None:
            import msvcrt
            getwch = msvcrt.getwch
        self.getwch = getwch
        self.write = write or self._write
        self.columns = columns

    @staticmethod
    def _write(s):
        sys.stdout.write(s)
        sys.stdout.flush()

    def _cols(self):
        return self.columns or __import__("shutil").get_terminal_size((100, 24)).columns

    def _redraw(self, prompt, buf, pos):
        room = max(8, self._cols() - _display_width(prompt) - 1)
        s = 0
        while _display_width(buf[s:pos]) > room - 1:         # 光标要在可见的那一段里
            s += 1
        e = len(buf)
        while _display_width(buf[s:e]) > room:
            e -= 1
        self.write("\r" + prompt + buf[s:e] + "\x1b[K")
        if pos < e:
            self.write("\r" + prompt + buf[s:pos])

    def readline(self, prompt):
        buf, pos = "", 0
        hist = list(self.history)
        hi = len(hist)                             # 在历史里的位置;len(hist) = 正在敲的新行
        draft = ""
        self.write(prompt)
        while True:
            ch = self.getwch()
            if ch in ("\x00", "\xe0"):
                k = self.getwch()
                if k == "H" and hi > 0:                                  # 上
                    if hi == len(hist):
                        draft = buf
                    hi -= 1
                    buf = hist[hi]; pos = len(buf)
                elif k == "P" and hi < len(hist):                        # 下
                    hi += 1
                    buf = draft if hi == len(hist) else hist[hi]
                    pos = len(buf)
                elif k == "K":
                    pos = max(0, pos - 1)
                elif k == "M":
                    pos = min(len(buf), pos + 1)
                elif k == "G":
                    pos = 0
                elif k == "O":
                    pos = len(buf)
                elif k == "S":
                    buf = buf[:pos] + buf[pos + 1:]
                self._redraw(prompt, buf, pos)
            elif ch in ("\r", "\n"):
                self._redraw(prompt, buf, len(buf))
                self.write("\n")
                return buf
            elif ch == "\x03":                                           # Ctrl+C:丢掉这一行
                self.write("^C\n")
                raise KeyboardInterrupt
            elif ch in ("\x1a", "\x04") and not buf:                     # 空行上的 Ctrl+Z / Ctrl+D:输入结束
                self.write("\n")
                raise EOFError
            elif ch == "\x08":
                if pos:
                    buf = buf[:pos - 1] + buf[pos:]; pos -= 1
                self._redraw(prompt, buf, pos)
            elif ch == "\x1b":
                buf, pos = "", 0
                self._redraw(prompt, buf, pos)
            elif ch == "\x15":                                           # Ctrl+U:删到行首
                buf, pos = buf[pos:], 0
                self._redraw(prompt, buf, pos)
            elif ch == "\x0b":                                           # Ctrl+K:删到行尾
                buf = buf[:pos]
                self._redraw(prompt, buf, pos)
            elif ch == "\x01":
                pos = 0
                self._redraw(prompt, buf, pos)
            elif ch == "\x05":
                pos = len(buf)
                self._redraw(prompt, buf, pos)
            elif ch == "\t":
                buf, pos, _listed = _apply_completion(buf, pos, self.write)
                self._redraw(prompt, buf, pos)
            elif ch >= " ":
                if "\ud800" <= ch <= "\udbff":                           # 代理对的前一半:把后一半也取来
                    ch += self.getwch()
                buf = buf[:pos] + ch + buf[pos:]; pos += len(ch)
                if pos == len(buf) and _display_width(prompt + buf) < self._cols() - 1:
                    self.write(ch)                                       # 行尾追加而且没到窗口右边:直接印这个字,不重画
                else:
                    self._redraw(prompt, buf, pos)


def _setup_readline():
    """能用 readline 就接上补全和历史;返回成没成。"""
    try:
        import readline
    except ImportError:
        return False
    try:
        readline.set_completer_delims(" \t;")

        def completer(text, state):
            buf, beg, end = readline.get_line_buffer(), readline.get_begidx(), readline.get_endidx()
            start, cands = complete(buf[:end])
            cut = max(0, beg - start)                        # readline 认的词首比我们的靠后时(引号里有空格),去掉多出的前缀
            out = [c[cut:] + ("" if len(cands) > 1 or c.endswith(("/", "\\", "=")) else " ") for c in cands if len(c) >= cut]
            return out[state] if state < len(out) else None

        readline.set_completer(completer)
        readline.parse_and_bind("bind ^I rl_complete" if "libedit" in (readline.__doc__ or "") else "tab: complete")
        for ln in _SAVED:
            readline.add_history(ln)
        return True
    except Exception:                                        # 残缺的 readline 实现(个别发行版):退回普通的 input()
        return False


def _choose_line_editor(force_tty):
    """决定这次会话怎么读一行。返回一个 readline(prompt) 函数,并把 LINE_EDIT 设成 readline / console / plain。"""
    global LINE_EDIT
    real_tty = sys.stdin.isatty() and sys.stdout.isatty()
    _SAVED[:] = _history_load()
    if real_tty and _setup_readline():
        LINE_EDIT = "readline"
        return input
    if real_tty and os.name == "nt" and _console_vt_ok():
        try:
            ed = ConsoleLineEditor(_HistoryView())
            LINE_EDIT = "console"
            return ed.readline
        except Exception:
            pass
    LINE_EDIT = "plain"
    return input


class _HistoryView(object):
    """内置编辑器看到的历史 = 以前存下来的 + 这次会话的(每次按上下键时现取)。"""

    def __iter__(self):
        out = []
        for ln in list(_SAVED) + list(S.history):
            if not out or out[-1] != ln:
                out.append(ln)
        return iter(out)


# ============================ 读输入 ============================
class Reader(threading.Thread):
    """唯一读标准输入的线程:主线程要下一条时置 want,读到的行放进队列(EOF 放 None)。"""

    def __init__(self, readline=input):
        threading.Thread.__init__(self)
        self.daemon = True
        self.q = queue.Queue()
        self.want = threading.Event()
        self.readline = readline

    def run(self):
        while True:
            self.want.wait()
            self.want.clear()
            while True:
                try:
                    line = self.readline("aivado> ")
                except EOFError:
                    self.q.put(None)
                    return
                except KeyboardInterrupt:              # 内置编辑器里按了 Ctrl+C:这一行不要了,重新给提示符
                    print(T("(结束会话请敲 exit)", "(type exit to end the session)"))
                    continue
                break
            self.q.put(line)


def _handle(line):
    """处理读到的一行;返回 False = 会话该结束了。"""
    if line is None:
        return False
    if line.strip():
        last = S.history[-1] if S.history else (_SAVED[-1] if _SAVED else None)
        S.history.append(line.strip())
        if LINE_EDIT in ("readline", "console") and line.strip() != last:    # 跨会话的历史只在有行编辑(能用上下键翻)时才存
            _history_append(line.strip())
    execute_line(line)
    return not S.quit


def interactive(force_tty=False):
    rd = Reader(_choose_line_editor(force_tty))
    rd.start()
    rd.want.set()
    while True:
        if S.win is not None and S.win.isVisible():
            # 界面开着:主线程跑 Qt 的事件循环,用定时器取命令;窗口全关掉时循环退出,回到下面的阻塞等待
            from PySide6 import QtCore
            state = {"alive": True}

            def poll():
                try:
                    line = rd.q.get_nowait()
                except queue.Empty:
                    return
                state["alive"] = _handle(line)
                if not state["alive"] and S.win is not None:
                    _forget_if_mine(S.win)          # 会话要结束:quit 会去关窗,用户没改过设计就别弹「要不要保存」
                if not state["alive"] or S.win is None:
                    S.app.quit()
                else:
                    rd.want.set()

            timer = QtCore.QTimer()
            timer.timeout.connect(poll)
            timer.start(40)
            try:
                S.app.exec()
            except KeyboardInterrupt:
                pass
            timer.stop()
            if not state["alive"]:
                return
            if S.win is not None and not S.win.isVisible():
                S.win = None
                print("\n" + T("图形界面已关(会话还在;start_gui 再开)。", "GUI closed (the session continues; start_gui reopens it)."))
                # 读线程此刻多半正停在 input() 上,提示符已经印过;不再另要一条
            else:
                rd.want.set()
            continue
        try:
            line = rd.q.get()
        except KeyboardInterrupt:
            print("\n" + T("(结束会话请敲 exit)", "(type exit to end the session)"))
            continue
        if not _handle(line):
            return
        rd.want.set()


def _stdin_is_console():
    """标准输入是不是真的终端。Windows 上 `< NUL`(Git Bash 的 `< /dev/null`、subprocess 的 stdin=DEVNULL)也是字符设备,
    isatty() 对它返回 True —— 于是没有终端的 `-f 脚本` 被当成交互会话:脚本里失败了还去读提示符,读到 EOF 退出码 0。
    这里再问一次控制台:GetConsoleMode 对 NUL 失败,对真的控制台成功。"""
    try:
        if not sys.stdin.isatty():
            return False
    except (AttributeError, ValueError):
        return False
    if sys.platform != "win32":
        return True
    try:
        import ctypes
        import msvcrt
        mode = ctypes.c_uint32()
        return bool(ctypes.windll.kernel32.GetConsoleMode(ctypes.c_void_p(msvcrt.get_osfhandle(sys.stdin.fileno())), ctypes.byref(mode)))
    except Exception:
        return True                             # 问不到就照 isatty() 的


def main(argv):
    if hasattr(sys.stdout, "reconfigure"):
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    if hasattr(sys.stderr, "reconfigure"):
        sys.stderr.reconfigure(encoding="utf-8", errors="replace")
    script = cmds = None
    gui = force_tty = False
    a = list(argv)
    while a:
        x = a.pop(0)
        if x in ("-h", "--help"):
            print(_HELP())
            return 0
        if x in ("-f", "-x"):
            if not a or (a[0].startswith("-") and a[0] not in ("-",)):
                print(T("%s 后面要跟%s。例:python aivado.py shell %s", "%s needs %s. Example: python aivado.py shell %s")
                      % (x, T("脚本文件", "a script file") if x == "-f" else T("一段用引号括起来的命令", "a quoted command string"),
                         "-f flow.aiv" if x == "-f" else '-x "read_model resnet20; run_dse; report_hw"'))
                return 2
            if x == "-f":
                script = a.pop(0)
            else:
                cmds = a.pop(0)
        elif x in ("-gui", "--gui"):
            gui = True
        elif x == "-i":
            force_tty = True                    # 标准输入不是终端(IDE 的终端、包装脚本)时也按交互方式读
        elif x in ("-k", "--keep-going"):
            S.keep_going = True
        else:
            print(T("不认识的选项 %r(-f <脚本>、-x \"命令; 命令\"、-k、-gui、-i、-h)", "unknown option %r (-f <script>, -x \"cmd; cmd\", -k, -gui, -i, -h)") % x)
            return 2
    if script and not os.path.isfile(script):
        print(T("找不到脚本 %r(-f 要一个文件,一行一条命令)", "script not found: %r (-f takes a file with one command per line)") % script)
        return 2
    if cmds is not None and not cmds.replace(";", " ").strip():
        #   -x ""、-x "  "、-x ";" 是用错了,不能当成「没给 -x」掉进提示符(包在脚本里就是挂住)。
        print(T("-x 后面没有命令(给的是空串)。例:python aivado.py shell -x \"read_model resnet20; run_dse; report_hw\"",
                "-x was given no command (an empty string). Example: python aivado.py shell -x \"read_model resnet20; run_dse; report_hw\""))
        return 2
    tty = _stdin_is_console() or force_tty
    #   非交互:给了 -x,或者标准输入不是终端。这时一条命令失败就停(-k 不停),进程的退出码反映成败。
    S.batch = bool(cmds) or not tty
    if tty and not cmds:
        print(T("Aivado Shell —— help 列出命令,start_gui 打开图形界面,exit 结束。",
                "Aivado Shell -- help lists the commands, start_gui opens the GUI, exit ends the session."))
    if gui:
        execute("start_gui")
    if script and not S.quit:
        execute("source " + script)
        if S.batch and S.failed and not S.keep_going:
            S.quit = True                       # 没有终端的 -f:脚本里失败了就结束,不再去读标准输入
    if cmds and not S.quit:
        execute_line(cmds)
    if cmds and not gui:
        S.quit = True                           # -x:执行完就结束(像 dc_shell -x 之后接 exit 的常见用法)
    if not S.quit:
        if tty:
            interactive(force_tty)
        else:
            for line in sys.stdin:              # 管道 / 重定向进来的命令:读完就结束
                if not _handle(line.rstrip("\r\n")):
                    break
    if S.win is not None:
        try:
            _forget_if_mine(S.win)
            S.win.close()
        except Exception:
            pass
    if S.exit_code is not None:
        return S.exit_code
    return 1 if (S.batch and S.failed) else 0


def _HELP():
    return T("""用法:python aivado.py shell [-x "命令; 命令"] [-f 脚本] [-k] [-gui] [-i]

交互式命令行(用法照 dc_shell):一个会话里有一个「当前设计」(一张模型层表)和它的 DSE 结果,命令都作用在它上面。

  (不带选项)        进提示符。Tab 补全命令、选项、文件名和现成的模型名;上下键翻历史
  -x "命令; 命令"   执行这几条命令就结束,不进提示符
  -f 脚本           先执行脚本里的命令(一行一条,# 之后是注释),再进提示符;脚本里写了 exit 就直接结束
  -k, --keep-going  -x / -f / 管道输入时,一条命令失败后接着跑后面的(默认遇错即停)
  -gui              同时打开图形界面(界面和提示符是同一个会话)
  -i                标准输入不是终端时也按交互方式读(IDE 里的终端)

  退出码:-x、管道输入、没有终端的 -f 是「非交互」的 —— 全部成功 0,有命令失败 1;写了 exit N 就是 N。交互会话总是 0(除非 exit N)。

常用的一串:
  read_model resnet20            读层表(models/nets/ 里的名字或一个路径;read_hf 读 HuggingFace 的 config.json)
  check_design                   层表有没有硬件处理不了的填法
  set_fixed_hw Tout=16 Tin=16    (可选)硬件自己定;不设就由 DSE 在板子的预算内选
  run_dse                        选硬件、估延迟
  report_hw / report_latency / report_dse
  write_project <目录>           导出完整的 SoC 工程(钉了硬件就导出钉的那套)
  run_sim                        在导出的工程里跑 RTL 仿真
  start_gui / report_canvas      打开算子画布 / 把画布上的检查结果印到命令行

进了提示符之后:help 列全部命令,help <命令> 看一条的用法。aivado.py 的子命令(dse、generate、build、prepare、deploy、doctor …)在提示符里也能直接敲。""",
             """usage: python aivado.py shell [-x "cmd; cmd"] [-f script] [-k] [-gui] [-i]

Interactive shell (in the style of dc_shell): a session holds one "current design" (a model layer table) and its DSE
result; the commands act on it.

  (no option)       open the prompt. Tab completes commands, options, file names and the shipped model names; up / down recall history
  -x "cmd; cmd"     run these commands and exit, without a prompt
  -f script         run the commands in the script first (one per line, text after # is a comment), then open the prompt;
                    an exit in the script ends the session
  -k, --keep-going  with -x / -f / piped input, keep running after a command fails (default: stop at the first failure)
  -gui              also open the GUI (GUI and prompt share one session)
  -i                read interactively even if stdin is not a terminal (IDE terminals)

  exit code: -x, piped input and -f without a terminal are non-interactive -- 0 if every command succeeded, 1 if one failed;
  exit N gives N. An interactive session always returns 0 (unless exit N).

A typical sequence:
  read_model resnet20            read a layer table (a name from models/nets/ or a path; read_hf reads a HuggingFace config.json)
  check_design                   are there settings the hardware cannot handle
  set_fixed_hw Tout=16 Tin=16    (optional) choose the hardware yourself; otherwise the DSE picks within the board budget
  run_dse                        pick the hardware, estimate the latency
  report_hw / report_latency / report_dse
  write_project <dir>            export the complete SoC project (the pinned hardware, if one is set)
  run_sim                        run the RTL simulation in the exported project
  start_gui / report_canvas      open the operator canvas / print the canvas check results in the shell

At the prompt: help lists every command, help <command> shows one. The aivado.py subcommands (dse, generate, build, prepare,
deploy, doctor ...) can also be typed directly.""")


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
