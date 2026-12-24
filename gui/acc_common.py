#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""节点编辑器 GUI 各模块共用的东西:仓库路径、内置示例表、几个常量和小工具。

它是叶子模块:不 import GUI 的其它模块,
谁都可以 import 它。
"""
from __future__ import annotations

import os
import sys


HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.abspath(os.path.join(HERE, ".."))
TOP_DIR = os.path.join(ROOT, "src", "operator", "top")
GEN = os.path.join(TOP_DIR, "gen_acc_top.py")

# CSR 窗口分配器与生成器/导出共用同一实现(gen_acc_top.assign_ctrl_windows),
# GUI 展示(节点/地址映射/预览)与最终生成的顶层永远同配。
sys.path.insert(0, TOP_DIR)
from gen_acc_top import assign_ctrl_windows, fixed_ctrl_ports, MAX_CTRL_WIN  # noqa: E402,F401


def window_table(wins):
    """CSR 窗口分配 {算子单元 key: 第一个窗口}(assign_ctrl_windows 的结果)→ 每个窗口一行
    [(窗口号, 单元 key, 寄存器表名)],按窗口号排。matrix / elem / convdw 一个单元占几个窗口
    (gui/ops_builtin.json gen.ctrl_ports),这里把它们展开;只看 wins 的值会把 softmax / ln / chpool /
    filter / dw 那几个窗口当成「空」。"""
    rows = []
    for k, w in wins.items():
        fixed = fixed_ctrl_ports(k)
        if fixed:
            rows += [(fw, k, name) for name, _prefix, fw in fixed]
        else:
            rows.append((int(w), k, k))
    return sorted(rows)


def window_gaps(wins):
    """分配之后没有算子的窗口号(0..最大窗口号之间):生成器在那里补 common_axi_lite_stub。"""
    used = {w for w, _k, _n in window_table(wins)}
    return sorted(set(range(max(used) + 1)) - used) if used else []

# DSE(设计空间探索)后端在 models/dse.py;加进 sys.path 供 DSEDialog 懒加载 `import dse`。
MODELS_DIR = os.path.join(ROOT, "models")
if MODELS_DIR not in sys.path:
    sys.path.insert(0, MODELS_DIR)


# 顶层 DRAM 数据位宽默认档(DRAM_DW ∈ {32,64,128,256})。
#   32 = 零回归基线(加速器 128→32 经 32b axi4_arb);>32 = 方案② 加速器宽路 + CPU 升宽 + 宽 arb。
#   _load_example 默认建 32b 路;DramNode 上选了 >32 后,可重新「打开示例」按宽路建链(见 _load_example 的 dram_dw 参数)。
DEFAULT_DRAM_DW = 32


# 内置示例:(显示名, 算子 key 列表)。喂给画布 + gen_acc_top。
# 每条样例:(标题, [算子keys], with_resizer=False, tout_map=None)
#   tout_map={op_key:Tout} —— 预置该算子节点的"阵列 Tout"档(演示 per-op 混合档)。
#   不给则各算子默认 8。with_resizer 见 _load_example。
# 精简:14 条排列组合式示例 → 6 条有实际工程意义的(每条对应真跑过的场景)。
EXAMPLES = [
    # TinyStories LLM(板级实测):推理【只用 matrix + elem】两个算子——
    #   matrix 做 MVM/LN/softmax/GELU,elem 做残差/累加。ts_linux 只用 matrix 组(gemm/softmax/ln)和 elem 的寄存器表。
    #   注:上板 wtbuf17.bit 里还留着 pool,那【不是因为 TinyStories 用它】,而是 RTL 顶层
    #   **没有 DISABLE_POOL 宏**,pool 裁不掉才留着(死算子)。
    #   裁剪宏有 DISABLE_CONV / CONVINT8 / ELEM / MATRIX / DEPTHWISE 五个,唯独 pool 没有。
    #   它值多少面积见 fpga/ooc/ooc_pool.tcl(要不要补 DISABLE_POOL 的决策输入)。
    #   GUI 生成时画布只放 matrix+elem → 导出真的没有 pool,比 wtbuf17 更精简。
    #   配置对齐 wtbuf17:matrix/elem Tout=16(对外256),DRAM_DW=256(DRAM_WIDE)。93ms/token。
    ("★TinyStories LLM (matrix+elem, Tout16, DRAM256)", ["matrix", "elem"], False,
        {"matrix": 16, "elem": 16}, 256),
    # MNIST 全硬件链:convint8(INT8 卷积/FC)+ POOL(INT8 空间池化)。全链 INT8,零重排。
    #   档位=convint8 Tout8/Tin16 + POOL Tout8:三者(bit / acc_mnist_int8.c 程序 / MI82 蓝本)
    #   全冻结在 Tout=8——conv 输出布局==pool 输入布局,CPU 免层间重排(commit 803eb49)。
    #   pool 走私有默认档(不指定=POOL_T8,与 conv Tout8 对齐);别设 pool:16(会布局错位)。
    ("MNIST 全硬件链 (convint8 + pool, 全 Tout8 零重排)", ["convint8", "pool"]),
    # 五算子全集:平铺顶层 aivado_acc_flat(5op)的完整算子集。
    ("五算子全集 (conv+convint8+elem+matrix+pool)", ["conv", "convint8", "elem", "matrix", "pool"]),
    # 最小单算子:仅 ConvInt8(INT8 脉动阵列,验单算子/最省面积)。
    ("仅 ConvInt8 (最小单算子)",        ["convint8"]),
    # per-op 混合档示范:Conv 阵列 16(对外 256,接 256→128 converter)+ 其余 8 直连。
    ("★混合档:Conv=16(256→128) 其余=8 直连", ["conv", "convint8", "elem", "matrix"], True,
        {"conv": 16}),
    # 宽路 DRAM_DW=256(方案②):加速器走宽 DMA + CPU 升宽 + 宽 arb → 宽 DRAM。
    ("★宽路 DRAM_DW=256(方案②)", ["conv", "convint8", "elem", "matrix"], False, None, 256),
]


def _rmtree_force(path):
    """删临时目录,连只读的一起删;删不掉也不抛(调用方都是"用完清场",不该因此失败)。

    导出用的 copytree 会把源目录的属性带过来。仓库放在 OneDrive 下时每个目录都带只读位,
    Windows 上 `os.rmdir` 删不动它们 —— `shutil.rmtree(ignore_errors=True)` 于是只删掉文件、
    留下一整棵空目录树,而且不报错:每点一次「检查 AXI 参数」就在 %TEMP% 里多一棵。
    """
    import shutil, stat

    def _retry(func, p, _exc):
        try:
            os.chmod(p, stat.S_IWRITE | stat.S_IREAD)
            func(p)
        except OSError:
            pass

    try:
        if sys.version_info >= (3, 12):
            shutil.rmtree(path, onexc=_retry)
        else:
            shutil.rmtree(path, onerror=_retry)
    except OSError:
        pass


def _node_has_prop(n, name):
    """节点是否【真的注册了】名为 name 的 custom property(可勾选/可选属性)。
    ★必须用这个判断,不能用 get_property——后者对不存在的属性返回 None 而不抛异常,
      会导致"每个算子都冒出本不该有的选项"(如残差只属于 ConvInt8)。"""
    try:
        props = n.model.custom_properties
        return name in props
    except Exception:
        # 兜底:有些属性经 add_text_input/add_combo_menu 注册,custom_properties 可能不含;
        #   退化为"get_property 不返回 None 即视为有"(对布尔/字符串属性够用)。
        try:
            return n.get_property(name) is not None
        except Exception:
            return False   # 连 get_property 都抛:当作没有这个属性


#   节点 csr_win 属性里表示「自动分配」的值。它是【存进 .quan 的数据】,不是显示文字 ——
#   界面上显示的是 T("自动");这个常量本身不能翻译、也不能改,否则旧工程打不开。
_CSR_WIN_AUTO = "自动"

#   启动时铺的演示画布。_exit_subview 找不回主画布时也退回它。
DEFAULT_EXAMPLE_KEYS = ["conv", "convint8", "elem", "matrix"]

#   没有显示器的 Qt 平台(自检 / CI 用):那里弹模态框没人点,会一直挂着。
_HEADLESS_PLATFORMS = ("offscreen", "minimal")


# =====================================================================
# 出了问题但不该让界面停下来的地方,统一从这里报出来。
#   这类地方若写成 `except Exception: pass`:该写到节点上的 Tout 没写上、连线没连上、读不到算子选项……
#   界面照常,用户拿到的画布 / 导出的工程却和他以为的不一样,而且没有任何提示。
#   report_problem 把这件事记下来(PROBLEMS,最近 200 条),并交给主窗口登记的 PROBLEM_SINK 显示
#   (状态栏一行 + 下方报告区一段)。没有主窗口时(自检脚本直接构造节点)只记不显示。
#   它自己绝不抛异常 —— 调用点都在「不能因为这个再出错」的位置上。
# =====================================================================
def read_json_file(path):
    """读一个 JSON 文件(.quan 工程、模型层表、算子描述)。带 BOM 的 UTF-8 也认(记事本 / PowerShell 5.1 存出来的)。
    出错时抛 ValueError,文字是一句给人看的话加该怎么办,不是 Python 的异常原文
    (不要出现「Expecting property name enclosed in double quotes: line 1 column 3 (char 2)」「[Errno 2] …」
    「'utf-8' codec can't decode byte 0xff」)。"""
    import json
    from i18n import T
    try:
        with open(path, encoding="utf-8-sig") as f:
            return json.load(f)
    except FileNotFoundError:
        raise ValueError(T("找不到这个文件:%s") % path)
    except UnicodeDecodeError:
        raise ValueError(T("这个文件不是 UTF-8 编码(可能是 UTF-16 或 GBK)。用文本编辑器另存为 UTF-8 再试。"))
    except json.JSONDecodeError as e:
        raise ValueError(T("这个文件不是合法的 JSON:第 %d 行第 %d 列附近有语法错误(常见的是多了或少了逗号、引号、括号)。") % (e.lineno, e.colno))
    except OSError as e:
        raise ValueError(T("打不开这个文件(%s):%s") % (e.strerror or type(e).__name__, path))


PROBLEMS = []           # [(说明, 异常的文字)]
PROBLEM_SINK = None     # 主窗口登记:callable(说明, 异常的文字)


def default_out_dir(kind):
    """保存 / 导出对话框一开始停在哪个目录。kind 区分几种对话框("export"、"netlist"、"project"),各记各的。
    上次在这种对话框里用过、现在还在的目录优先;没有就用仓库下的 work/(被 git 忽略,不存在就建)——
    停在仓库根的话,随手点「保存」就会把导出的东西和跟踪的源码混在一起。"""
    try:
        from PySide6 import QtCore
        last = QtCore.QSettings("Aivado", "gui").value("last_dir/" + kind, "")
        if last and os.path.isdir(str(last)):
            return str(last)
    except Exception:
        pass                                    # 读不到设置(没有 Qt、注册表不可写):用默认的 work/
    d = os.path.join(ROOT, "work")
    try:
        os.makedirs(d, exist_ok=True)
    except OSError:
        return os.path.expanduser("~")           # 仓库只读:退到用户目录
    return d


def remember_out_dir(kind, path):
    """记下这次在对话框里选的目录(path 可以是文件,取它所在的目录),下次同一种对话框从这里开始。"""
    try:
        from PySide6 import QtCore
        d = path if os.path.isdir(path) else os.path.dirname(os.path.abspath(path))
        QtCore.QSettings("Aivado", "gui").setValue("last_dir/" + kind, d)
    except Exception:
        pass                                    # 记不下只是下次不从这里开始,不影响这次保存


def report_problem(what, exc=None):
    """记一条「没做成、但没有让界面停下来」的事。what = 一句给人看的说明(已经翻译好的);exc = 当时的异常(可无)。"""
    try:
        detail = "" if exc is None else "%s: %s" % (type(exc).__name__, exc)
        if PROBLEMS and PROBLEMS[-1] == (what, detail):
            return                                  # 同一件事连着报(循环里每个节点都失败)只留一条
        PROBLEMS.append((what, detail))
        del PROBLEMS[:-200]
        if PROBLEM_SINK is not None:
            PROBLEM_SINK(what, detail)
    except Exception:
        pass                                        # 报告问题的路径本身出错:只能放过,否则会把原来的小问题变成崩溃
