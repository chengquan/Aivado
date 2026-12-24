"""QSoC007_AXI 加速器的算子节点定义(NodeGraphQt)。

本工程模型 = 「独立 AXI 算子 + 双参数化 crossbar」:
  每个算子是一个独立的 AXI 块(S_AXI 控制从口 + M_AXI 数据主口,各配私有 MCIF)。
  控制 crossbar(common_axi_lite_xbar_1ton)按地址窗口把 CPU 分发到各算子 S_AXI;
  数据 crossbar(axi_xbar_Nto1)把各算子 M_AXI 仲裁合并出 DRAM。

节点 = 算子块;画布上的算子集合翻译成 gen_acc_top.py 的算子清单,生成参数化顶层。
节点本身只携带「生成」需要的元信息(模块名/实例名/控制窗口/私有 SRAM 口)。

GUI 完全自包含于 QSoC007_AXI,不依赖任何外部工程(仅借鉴 NodeGraphQt 用法)。
"""
from __future__ import annotations

import json
import os
import re

from i18n import T
from acc_common import MAX_CTRL_WIN
from mem_path import MEM_PATH_NODE_DESC, MEM_PATH_NODE_NAME
from NodeGraphQt import BaseNode
try:
    from NodeGraphQt.constants import NodePropWidgetEnum
    _HIDDEN = NodePropWidgetEnum.HIDDEN.value      # 注册属性但节点上不显示可调控件
except Exception:
    _HIDDEN = 0

IDENTIFIER = "qsoc_axi"


# ============ 次顶层【边界端口】渲染 ============
# GUI 生成的顶层 = FPGA 工程的【次顶层】biriscv_soc。DRAM/UART/SPI 等是它的【边界端口】:
#   DRAM 暴露 AXI 总线(mem_*,→ 板级顶层的 DDR4),UART/SPI 暴露引脚。这些不是画布内部 IP,
#   画成一个朝画布外的"连接器"标签(五边形),区别于 IP 卡片。PortNodeItem 建不出来时回退默认卡片。
try:
    from PySide6 import QtCore as _QtCore, QtGui as _QtGui
    from NodeGraphQt.qgraphics.node_base import NodeItem as _NodeItemBase
    from acc_theme import NodeTextFit as _NodeTextFit      # 文字框放宽 / 说明折行,和卡片节点同一套

    class PortNodeItem(_NodeTextFit, _NodeItemBase):
        """边界端口图元:朝画布外的连接器标签(琥珀色五边形),不是 IP 卡片。"""
        def auto_switch_mode(self):
            # 与 acc_app.CardNodeItem.auto_switch_mode 同一个理由:不让库在 paint() 里改场景。
            return

        def _paint_horizontal(self, painter, option, widget):
            try:
                painter.save()
                painter.setRenderHint(_QtGui.QPainter.Antialiasing, True)
                painter.setPen(_QtCore.Qt.NoPen); painter.setBrush(_QtCore.Qt.NoBrush)
                br = self.boundingRect(); m = 1.0
                rect = _QtCore.QRectF(br.left()+m, br.top()+m, br.width()-m*2, br.height()-m*2)
                x, y, w, h = rect.x(), rect.y(), rect.width(), rect.height()
                r = 5.0; tip = min(16.0, h*0.35)
                path = _QtGui.QPainterPath()
                path.moveTo(x+r, y)
                path.lineTo(x+w-tip, y)
                path.lineTo(x+w, y+h/2.0)          # 右尖角 → 指向画布外(= 板级顶层)
                path.lineTo(x+w-tip, y+h)
                path.lineTo(x+r, y+h)
                path.quadTo(x, y+h, x, y+h-r)
                path.lineTo(x, y+r)
                path.quadTo(x, y, x+r, y)
                path.closeSubpath()
                grad = _QtGui.QLinearGradient(rect.topLeft(), rect.bottomLeft())
                grad.setColorAt(0.0, _QtGui.QColor("#fff3da"))
                grad.setColorAt(1.0, _QtGui.QColor("#f0d199"))
                painter.setBrush(_QtGui.QBrush(grad))
                sel = bool(getattr(self, "selected", False))
                painter.setPen(_QtGui.QPen(_QtGui.QColor("#2f6fb0") if sel else _QtGui.QColor("#c08a3e"),
                                           1.8 if sel else 1.1))
                painter.drawPath(path)
                painter.restore()
            except Exception:
                try: super()._paint_horizontal(painter, option, widget)   # 出错回退卡片,别崩
                except Exception: pass   # 回退的画法也失败:这一帧不画;绘制过程里不能抛异常
except Exception:
    PortNodeItem = None


def _node_has_prop(n, name):
    """节点是否真注册了某 custom property(get_property 对不存在的也返回 None,故需显式查)。"""
    try:
        return name in (n.model.custom_properties or {})
    except Exception:
        try: return n.has_property(name)
        except Exception: return False   # 两种问法都不支持:当作没有这个属性


def _add_hidden_prop(node, name, value, items=None):
    """注册一个【隐藏】配置属性(像 Vivado IP:参数存在但不在节点上直接调)。
    值仍可经 get/set_property 读写(导出 + 双击配置对话框用),但节点上看不到可调控件
    → 调参只走双击弹窗。items 仅用于记录可选值(对话框据此建下拉)。"""
    try:
        node.create_property(name, value, items=items, widget_type=_HIDDEN)
    except Exception:
        # 退化:老版本 NodeGraphQt 无 HIDDEN → 仍注册为普通属性(不致命)
        try: node.create_property(name, value)
        except Exception as e: from acc_common import report_problem; report_problem(T("节点的隐藏参数「%s」没能建出来。") % name, e)


def refresh_io_summary(node):
    """像 Vivado IP 块:节点上加/刷新一行【接口摘要】= N in · M out · 位宽。
    input/output 数 = 实际端口数;位宽 = 节点 port_dw(若有,取输入/输出口宽),否则留空。"""
    try:
        nin  = len(node.input_ports())
        nout = len(node.output_ports())
    except Exception:
        nin = nout = 0
    # 位宽:优先用节点的 port_dw(每口宽);两端不同则显示 "S→M"
    dw_txt = ""
    try:
        ins  = node.input_ports();  outs = node.output_ports()
        din  = node.port_dw(ins[0])  if (ins  and hasattr(node, "port_dw")) else None
        dout = node.port_dw(outs[0]) if (outs and hasattr(node, "port_dw")) else None
        if din is not None and dout is not None:
            dw_txt = f"{din}b" if din == dout else f"{din}b→{dout}b"
        elif din is not None:
            dw_txt = f"{din}b"
        elif dout is not None:
            dw_txt = f"{dout}b"
    except Exception:
        pass   # 取不到端口位宽:摘要里不写位宽
    summary = f"{nin} in · {nout} out" + (" · " + T("数据 %s") % dw_txt if dw_txt else "")
    try:
        if "_io_summary" in (node.model.custom_properties or {}):
            node.set_property("_io_summary", summary)
        else:
            node.add_text_input("_io_summary", "接口", summary)
    except Exception:
        try: node.add_text_input("_io_summary", "接口", summary)
        except Exception: pass   # 接口摘要这一行加不上;只是显示


def _resize_ports(node, side, n, name_fn):
    """把节点某一侧(side='in'/'out')的端口数动态调到 n 个,端口显示名 = name_fn(i)。
    用于 crossbar 按算子数 N 真撑开成 N 个独立口(1toN 撑输出口 / Nto1 撑输入口),
    而不是一个 multi 口堆 N 根线。删多余口从尾部删(先断其连线);名字唯一带索引,稳定。
    NodeGraphQt 端口名既是查找键又是显示名(必须唯一),name_fn(i) 含索引故天然唯一。
    add/delete_input/output 不支持 undo,只在程序化建链/增删算子时调,无碍。"""
    n = max(0, int(n))
    get  = node.input_ports  if side == "in" else node.output_ports
    dele = node.delete_input if side == "in" else node.delete_output
    cur = list(get())
    # 删口不进撤销栈,而栈里可能还有引用这些口的「连线 / 断线」命令:再 Ctrl+Z 或退出时回收它们会访问已删的口、进程崩溃。
    #   改口数是结构性改动,撤不回来;删口时把撤销栈一起清掉。
    if len(cur) > n:
        try:
            node.graph.clear_undo_stack()
        except Exception:
            pass   # 清不了撤销栈(库版本不带这个接口):只能放过
    # 1) 删尾部多余口(先断它们的连线,避免悬空连线残留)
    while len(cur) > n:
        p = cur.pop()
        try:
            for op in list(p.connected_ports()):
                p.disconnect_from(op, push_undo=False, emit_signal=False)
        except Exception:
            pass   # 断不开的线随后跟着端口一起删
        try: dele(p)
        except Exception: pass   # 删不掉:节点上多留一个空口
    # 2) 已有口:就地改成目标显示名(名字唯一,直接覆盖 model+view 的 name)
    for i, p in enumerate(cur):
        _rename_port(p, name_fn(i))
    # 3) 补足缺的口(新建即用目标名,单连接 multi=False → 一口一线)
    for i in range(len(cur), n):
        nm = name_fn(i)
        try:
            if side == "in":
                node.add_input(nm, multi_input=False, display_name=True)
            else:
                node.add_output(nm, multi_output=False, display_name=True)
        except Exception as e:
            from acc_common import report_problem; report_problem(T("crossbar 的端口没能补到要求的个数。"), e)


def _rename_port(p, new_name):
    """把一个已存在的 Port 的(查找键+显示)名改成 new_name。NodeGraphQt 用 model.name 当键,
    view.name 当画布显示;两边同步改。失败静默(显示名退化但不影响连线)。"""
    try:
        p.model.name = new_name
    except Exception:
        pass   # 模型里的名字改不了:端口沿用旧名
    try:
        p.view.name = new_name
    except Exception:
        pass   # 图元上的名字改不了:画布上显示旧名


def _set_port_badge(p, text):
    """在端口旁画/更新一个独立的位宽小标签(QGraphicsTextItem,挂在端口标签 text item 上)。
    不改端口名(连线查找键不动 → 永不断连),只在端口标签文字后面追加 ' [位宽]' 的视觉效果:
    实现上=端口标签 text item 显示 '<端口名> [位宽]',但 model.name(查找键)保持纯端口名。
    NodeGraphQt 端口标签 text 与 model.name 解耦:改 text item 显示不影响连线字典。"""
    try:
        node = p.node(); nv = node.view
        getter = "get_input_text_item" if p.type_() == "in" else "get_output_text_item"
        ti = getattr(nv, getter)(p.view)
        if ti is not None:
            base = p.name()                        # 纯端口名(连线键,不动)
            #   显示 = 当前语言的端口名 + 位宽(仅视觉,不进 model.name)。要用当前语言:用中文原名的话,
            #   英文界面下每刷一次位宽标注(改 Tout、打开工程、从子图返回)端口名就变回中文。
            ti.setPlainText("%s %s" % (T(base), text))
        for fn in ("align_ports", "draw_node", "update"):
            try: getattr(nv, fn)()
            except Exception: pass   # 重画失败不要紧:下一次重摆时会画
    except Exception:
        pass   # 位宽标注只是显示;画不上不影响连线和导出




def _set_cache_defaults(node):
    """把节点各缓存下拉设到它的默认值(= RTL 默认宏 → 零回归)。
    容量类:找到 default(log2bits)对应的标签设上;个数/条数类:设成 str(default)。"""
    for prop, label, kind, choices, default in getattr(type(node), "cache_spec", []):
        try:
            if kind == "buf_log2bits":
                for name, b in (choices or type(node).BUF_CHOICES):
                    if b == default:
                        node.set_property(prop, name); break
            else:
                node.set_property(prop, str(default))
        except Exception as e:
            from acc_common import report_problem; report_problem(T("节点的缓存档位「%s」没能设成默认值。") % prop, e)


class _OpNodeBase(BaseNode):
    """独立 AXI 算子节点基类。

    每个算子有两个方向相反的 AXI 接口(对应 RTL 的两套口):
      * AXI slave (S_AXI / CSR) —— 被 CPU 经控制 crossbar 配寄存器。算子是从设备。
      * AXI master (M_AXI / DMA) —— 算子主动经数据 crossbar 读写 DRAM。算子是主设备。

    生成器元信息(子类覆盖,对应 gen_acc_top.py 的算子清单字段):
      op_key    —— GUI/工程存档用的短键
      mod       —— 算子 RTL 模块名(如 conv_shell)
      inst      —— 例化实例名(如 u_conv)
      ctrl_win  —— 控制地址窗口号(S_AXI_ADDR[19:18];软件基址 = 0x96000000 + win*0x40000)
      mems      —— 私有片上 SRAM 口列表 [{idx, aw, dw}, ...]
    """
    __identifier__ = IDENTIFIER
    op_key = ""
    mod = ""
    inst = ""
    ctrl_win = 0
    mems = []
    conflict_keys = []   # 与之互斥(不能共存)的算子 key 列表;由 acc_app 强制

    # 该算子核是否已做"独立 Tout 参数化"(可在节点上单独选阵列大小)。
    #   True:节点给 Tout 下拉(8/16),对外 M_AXI 数据宽随之 = 16*Tout = 128/256。
    #   False:核仍跟全局 Tout(如 ConvInt8),只读展示。
    tout_configurable = False
    # M_AXI 数据宽是固定值的算子(mx 只支持 256;ops_builtin.json 的 node.axi_dw):不按 PER_CH_BITS × Tout 算
    AXI_DW = None
    # 每算子片上缓存可配旋钮(声明式 cache_spec):各算子缓存结构不同,子类按需声明。
    #   每项 = (prop_key, 显示标签, kind, choices/None)。kind:
    #     "buf_log2bits" → 总容量下拉(标签↔log2bits),GUI 键传 dat_buf_log2bits / wt_buf_log2bits
    #     "bram_num"     → BRAM 个数下拉,GUI 键 dat_bram_num
    #     "wt_max_num"   → Filter 权重条数下拉(Elem 专有),GUI 键 filter_wt_max_num
    #     "rows"         → MX 阵列行数下拉,GUI 键 mx_rows(→ mx_shell 的 ROWS)
    #     "kmax"         → MX 激活缓存的 K 上限下拉,GUI 键 mx_kmax(→ mx_shell 的 KMAX)
    #     "rd_dw"        → MX 读口一拍几位下拉,GUI 键 mx_rd_dw(→ mx_shell 的 RD_DW)
    #   prop_key 同时是 GUI 键(传给生成器 --buf 的键名)。空 cache_spec = 无可配缓存。
    cache_spec = []
    # 容量档位:(显示标签=字节, log2bits)。标签改用字节(KB)更直观:log2bits 是【比特】,
    #   字节 = 2^log2bits / 8。档位都是 2 的整数倍(BRAM 友好):16/32/64/128/256KB。
    #   Genesys2(XC7K325T)总 BRAM = 445×36Kb ≈ 2002KB;所有算子缓存(权重+数据)总和建议
    #     ≤ 70% = 1401KB(留 routing 余量,占满易布线失败)。GUI OK 时校验总量,超了警告。
    #   权重缓存默认值随算子:Conv/INT8 log2bits=20(128KB),Matrix s_WT=16(8KB,故大 transformer 极度分块)。
    BUF_CHOICES = [("16KB", 17), ("32KB", 18), ("64KB", 19), ("128KB", 20), ("256KB", 21), ("512KB", 22), ("1MB", 23)]  # 512KB/1MB:64×32 阵列 CHIN=512 层单组权重 147KB,批处理/权重驻留需 1MB 装多组
    # Genesys2 BRAM 预算(GUI 总量校验用):2002KB 物理,70% 可用。
    GENESYS2_BRAM_KB = 445 * 36 // 8         # 2002 KB
    BRAM_BUDGET_KB   = int(GENESYS2_BRAM_KB * 0.70)   # ≈1401 KB(所有缓存总和上限)

    def __init__(self):
        super().__init__()
        # 端口名固定不带位宽(端口名是连线查找键,动态改名会断连)。位宽用端口旁独立小标签
        #   (_PortDWBadge,挂在端口 view 旁,随 Tout 刷新),既在端口旁又不碰端口名。
        self.add_input("S_AXI (CSR 控制口)")
        self.add_output("M_AXI (DMA 数据口)")
        # 参数像 Vivado IP:不在节点上直接调,注册为【隐藏属性】,双击算子弹配置对话框才调。
        # 阵列并行度 Tout(仅已参数化核)。RTL 支持 8/16/32(TOUT_T8/16/32)。
        if self.tout_configurable:
            _add_hidden_prop(self, "tout", "8", items=["8", "16", "32"])
        # 输入并行度 base_Tin(conv 系列二维阵列:base_Tin × Tout)。RTL TIN_T8/16/32。
        #   约束 base_Tin ≤ 2×Tout(合法档:8×8/16×8/16×16/32×16/32×32);非法档导出时校验。
        if getattr(self, "tin_configurable", False):
            #   "64" = 64×32 矩形阵列(Tout=32 时 base_Tin 可到 2×Tout;VGG16 的 DSE 选的就是它),
            #   与配置对话框的下拉一致(少了 64 的话 DSE→画布 摆不出 Tin=64)。
            _add_hidden_prop(self, "base_tin", "16", items=["8", "16", "32", "64"])
        # 片上缓存(按 cache_spec 声明):各算子按需,默认值由 _set_cache_defaults 设。
        for prop, label, kind, choices, default in self.cache_spec:
            items = ([c[0] for c in (choices or self.BUF_CHOICES)] if kind in ("buf_log2bits",)
                     else (choices or ["1", "2", "4"]))
            _add_hidden_prop(self, prop, items[0] if items else "", items=items)
        # CSR 控制窗口(可显式指定,像 Vivado 手动分基址):默认「自动」= 按画布顺序填
        #   最小空闲窗口;显式 0..MAX_CTRL_WIN(addr[21:18],16 个窗口)时
        #   导出/生成器/驱动三方按 assign_ctrl_windows 同一份分配结果走,冲突在导出前拦截(acc_app._win_assignment)。
        #   算子组(matrix / elem)和融合壳(convdw)的窗口写死在 ops_builtin.json,选别的值会被分配器拒绝。
        _add_hidden_prop(self, "csr_win", "自动", items=["自动"] + [str(i) for i in range(MAX_CTRL_WIN + 1)])
        # AXI 位宽展示:S_AXI(CSR)固定 32/32;M_AXI(DMA)地址 32,数据随 Tout。
        self.add_text_input("_axi_s", "S_AXI 位宽", "地址 32b / 数据 32b (AXI4-Lite)")
        # M_AXI 数据宽 = PER_CH_BITS × Tout(普通算子 16/通道,INT8 路 convint8/pool 8/通道)。
        _pcb = self.PER_CH_BITS
        self.add_text_input("_axi_m", "M_AXI 位宽",
                            (T("地址 32b / 数据 %db (Tout8)") % (_pcb*8)) if not self.tout_configurable
                            else (T("地址 32b / 数据 = %d×Tout(选 8→%db · 16→%db · 32→%db)") % (_pcb, _pcb*8, _pcb*16, _pcb*32)))
        # 配置摘要(只读,像 Vivado IP 块顶部显示当前配置):双击算子弹窗改完调 refresh_config_summary 刷新。
        self.add_text_input("_cfg", "当前配置", "(双击算子配置)")
        # 控制窗口可在属性面板看(只读展示;实际窗口 = 画布顺序自动分配 + 节点「CSR 窗口」
        #   显式指定共同决定,acc_app._refresh 按分配结果调 set_win_display 联动刷新)
        self.add_text_input("_win", "控制窗口", str(self.ctrl_win))
        base = 0x96000000 + self.ctrl_win * 0x40000
        self.add_text_input("_base", "CSR 基址", f"0x{base:08x}")
        self.refresh_config_summary()
        # 算子接口摘要:S_AXI(控制从口,32b) + M_AXI(数据主口,本算子宽)。两口协议不同,分开标。
        try:
            self.set_property("_io_summary",
                T("S_AXI 1 in(控制 32b) · M_AXI 1 out(数据 %db)") % self.axi_data_width()) \
                if _node_has_prop(self, "_io_summary") else \
                self.add_text_input("_io_summary", "接口",
                    T("S_AXI 1 in(控制 32b) · M_AXI 1 out(数据 %db)") % self.axi_data_width())
        except Exception:
            refresh_io_summary(self)

    # 每通道总线位宽:POOL 紧密 INT8(8/通道);conv/convint8/elem/matrix 松散(16/通道)。
    PER_CH_BITS = 16

    def refresh_port_labels(self):
        """Tout 改后刷新 M_AXI 端口名后的 [位宽](端口旁标注)+ 节点上 _axi_m 文本行,
        并【联动刷新下游 per-op resizer 的 S_DW】(算子位宽变 → 它后面的 resizer 输入宽要跟着变)。
        用 _safe_rename_port(断连→改名→重连)避免 KeyError。S_AXI 固定 32b 不变。"""
        dw = self.axi_data_width()
        # 端口旁位宽小标签(改端口标签【显示文字】,不动 model.name → 不断连)。S_AXI 固定 32b。
        try:
            for p in self.input_ports():
                if p.name().startswith("S_AXI"):
                    _set_port_badge(p, "[32b]")
            for p in self.output_ports():
                if p.name().startswith("M_AXI"):
                    _set_port_badge(p, "[%db]" % dw)
        except Exception:
            pass   # 位宽标注只是显示
        # 节点上 _axi_m 文本行(冗余展示)
        try:
            _pcb = self.PER_CH_BITS
            txt = (T("地址 32b / 数据 = %d×Tout = %db") % (_pcb, dw)) if self.tout_configurable \
                  else (T("地址 32b / 数据 %db") % dw)
            if _node_has_prop(self, "_axi_m"):
                self.set_property("_axi_m", txt)
        except Exception:
            pass   # 节点上的说明文字没刷新;只是显示
        # 下游 per-op resizer 的 S_DW 跟着改:导出按算子位宽自动插 resizer,画布上的 resizer 不跟的话,
        #   「检查 AXI 参数」会报一个导出里并不存在的位宽不匹配。
        try:
            for p in self.output_ports():
                if not p.name().startswith("M_AXI"):
                    continue
                for q in p.connected_ports():
                    rz = q.node()
                    t = type(rz)
                    if not getattr(t, "is_axi_resizer", False) or getattr(t, "is_cpu_upsizer", False) \
                            or getattr(t, "is_dma_wide", False):
                        continue
                    if _node_has_prop(rz, "s_dw") and str(rz.get_property("s_dw")) != str(dw):
                        #   跟着算子算出来的,不单独进撤销栈:撤销 Tout 时这里会再跑一遍、把它改回去
                        rz.set_property("s_dw", str(dw), push_undo=False)
                        if hasattr(rz, "refresh_port_labels"):
                            rz.refresh_port_labels()
        except Exception:
            pass   # 联动没做成:下游 resizer 留着旧的 S_DW,「检查 AXI 参数」会报位宽不匹配

    def csr_win_choice(self):
        """节点上显式选的 CSR 窗口:int(0..MAX_CTRL_WIN)或 None(=「自动」,按画布顺序填空闲窗口)。"""
        try:
            v = str(self.get_property("csr_win"))
            return int(v) if v.isdigit() else None
        except Exception:
            return None   # 读不到:当作「自动分配」

    def set_win_display(self, win):
        """按最终分配结果刷新节点上「控制窗口/CSR 基址」两行只读展示(acc_app 联动调)。"""
        try:
            mark = "" if self.csr_win_choice() is None else T("(显式)")
            if _node_has_prop(self, "_win"):
                self.set_property("_win", f"{win}{mark}")
            if _node_has_prop(self, "_base"):
                self.set_property("_base", f"0x{0x96000000 + int(win) * 0x40000:08x}")
        except Exception:
            pass   # 窗口号 / 基址的显示没刷新;只是显示

    def refresh_config_summary(self):
        """刷新节点上的【当前配置】只读摘要(Vivado IP 块风格)。双击弹窗改完由 acc_app 调。"""
        self.refresh_port_labels()    # Tout 可能变了 → 同步 M_AXI 口宽标注
        parts = []
        if self.tout_configurable:
            try: parts.append(f"Tout={self.get_property('tout')}")
            except Exception: pass   # 这个算子没有这一项
        # 显式 CSR 窗口才进摘要(自动分配的不占摘要位,保持默认外观不变)
        _w = self.csr_win_choice()
        if _w is not None:
            parts.append(T("CSR窗口=%s") % _w)
        if _node_has_prop(self, "pool_method"):
            try: parts.append(f"pool={self.get_property('pool_method')}")
            except Exception: pass   # 这个算子没有这一项
        for prop, label, kind, choices, default in self.cache_spec:
            try: parts.append(f"{T(label)}={self.get_property(prop)}")
            except Exception: pass   # 这个算子没有这一项
        try: parts.append(f"M_AXI={self.axi_data_width()}b")
        except Exception: pass   # 摘要里少这一项
        try: self.set_property("_cfg", " · ".join(parts) if parts else T("(无可配参数)"))
        except Exception: pass   # 摘要写不上;只是显示
        #   「接口」那一行里也写着 M_AXI 的位宽:一起刷新,否则改了 Tout 之后节点上的几处位宽互相矛盾。
        try:
            if _node_has_prop(self, "_io_summary"):
                self.set_property("_io_summary", T("S_AXI 1 in(控制 32b) · M_AXI 1 out(数据 %db)") % self.axi_data_width())
        except Exception: pass   # 这一行没刷新;只是显示

    def axi_data_width(self):
        """该算子对外 M_AXI 数据位宽(bit)= PER_CH_BITS × Tout。
        可配的读隐藏属性 Tout;不可配的用全局默认 Tout=8(PER_CH_BITS×8,普通算子=128/INT8路=64);
        登记了固定宽度(AXI_DW)的直接用它。"""
        if self.AXI_DW:
            return self.AXI_DW
        if self.tout_configurable:
            try:
                return self.PER_CH_BITS * int(self.get_property("tout"))
            except Exception:
                return self.PER_CH_BITS * 8
        return self.PER_CH_BITS * 8

    def port_dw(self, port):
        """该口的 AXI 数据位宽(用于连接位宽校验)。S_AXI(CSR 控制从口)=32;M_AXI(DMA 主口)=16×Tout。"""
        try:
            if port.type_() == "in":   # S_AXI 控制口
                return 32
        except Exception:
            pass   # 端口方向取不到:按数据口算(下一行)
        return self.axi_data_width()   # M_AXI 数据口

    def cache_values(self):
        """按 cache_spec 收集当前各缓存旋钮的值,返回 {gui_key: int}(传给生成器 --buf)。
        只返回与默认不同的项由调用方过滤;这里返回全部当前值。"""
        out = {}
        for prop, label, kind, choices, default in self.cache_spec:
            try:
                v = self.get_property(prop)
            except Exception as e:
                #   这一档读不出来就不在返回值里 —— 导出会按默认大小走。说出来,别让人以为选的档位生效了。
                from acc_common import report_problem
                report_problem(T("%s 的缓存档位「%s」读不出来,导出时按默认值") % (self.name(), prop), e)
                continue
            if kind == "buf_log2bits":
                bits = default
                for name, b in (choices or self.BUF_CHOICES):
                    if name == v:
                        bits = b; break
                out[prop] = int(bits)
            else:  # bram_num / wt_max_num:下拉值就是数字字符串
                try: out[prop] = int(v)
                except Exception: out[prop] = int(default)
        return out

    def cache_defaults(self):
        """各缓存旋钮的默认值 {gui_key: int}(用于过滤"非默认才传")。"""
        d = {}
        for prop, label, kind, choices, default in self.cache_spec:
            d[prop] = int(default)
        return d


# ---------------- 三个独立 AXI 算子(与 gen_acc_top.DEFAULT_OPS 对齐)----------------

# ---- 内置五算子节点(conv/convint8/pool/elem/matrix)----
#   没有手写类:由 gui/ops_builtin.json(唯一真相源)经 _make_custom_node
#   工厂统一构建(见文件末尾 _load_builtin_nodes),与自定义算子同一条管线。


# ===== 两个参数化 crossbar(对应 RTL 的双互联)=====

class CtrlXbarNode(BaseNode):
    """控制 crossbar(common_axi_lite_xbar_1ton)。CPU 一个 AXI4-Lite slave → 按 addr[21:18] 分发到各算子的 CSR 窗口。"""
    __identifier__ = IDENTIFIER
    NODE_NAME = "控制 crossbar common_axi_lite_xbar_1ton"
    # 1toN:扇出上限 = N_SLV = 算子数(由 acc_app._xbar_cap 动态判定,与生成器 N=len(ops) 同源)。
    is_ctrl_xbar = True

    def __init__(self):
        super().__init__()
        # 允许运行时删端口(set_fanout 收缩时要 delete_output;NodeGraphQt 默认禁删)。
        try: self.set_port_deletion_allowed(True)
        except Exception: pass   # 库版本不带这个接口时跳过
        self.add_input("CPU slave (AXI4-Lite, 32b)")
        # 1toN:输出口【按实际算子数 N 真撑开成 N 个独立口】(每个算子连自己专属的 S_AXI 口),
        #   而不是一个 multi 口堆 N 根线。N 由 acc_app.set_fanout(N) 在建链/增删算子时动态调整。
        #   与 _resize_ports 补出来的 1..N 号口一样一口一线(add_output 默认 multi_output=True,要显式关掉)
        self.add_output("S_AXI[0] (→win0, 32b)", multi_output=False)
        self.add_text_input("_io", "结构", "1 进 N 出 (1→N)")            # 由 acc_app 写入实际 N
        self.add_text_input("_axi", "AXI 位宽", "地址 32b / 数据 32b (AXI4-Lite,控制面)")
        #   B4:addr[21:18] 选 16 个窗口(0..15);算子组每个成员一个窗口(matrix 3/6/7/8,elem 2/9),
        #   空窗口由生成器补 stub(写丢弃、读 0)。
        self.add_text_input("_info", "约束", "扇出 N_SLV = 最大窗口号 + 1;addr[21:18] 选窗口 0..15(空窗口补 stub)")
        self.add_text_input("_win", "地址窗口", "win 0..15 → 0x96000000 + win*0x40000")

        refresh_io_summary(self)   # 接口摘要: N in · M out · 位宽
    def port_dw(self, port):
        return 32   # 控制面全 32b(AXI4-Lite)

    def set_fanout(self, n):
        """把输出口数调到 n(=算子数)。RTL 的 common_axi_lite_xbar_1ton 有 N_SLV 个 master 口,
        这里就画出 N 个独立 S_AXI[i](win i),每口接一个算子,而不是一个口堆 N 根线。"""
        _resize_ports(self, "out", max(1, int(n)),
                      lambda i: "S_AXI[%d] (→win%d, 32b)" % (i, i))
        refresh_io_summary(self)


class DataXbarNode(BaseNode):
    """数据 crossbar(axi_xbar_Nto1)。各算子 M_AXI → 固定优先级仲裁合并 → 1 个 M_AXI 出 DRAM。
    ★数据位宽 DATA_WIDTH 下拉(32/64/128/256):⚠ 已核实:平铺顶层生成器不读它 ——
      数据 crossbar 在 RTL 里按 ACC_DW(随 Tout 档)例化。它只决定画布上连线的位宽标注;
      两端不一致的连线保留、由「检查 AXI 参数」报出(acc_app._on_port_connected)。"""
    __identifier__ = IDENTIFIER
    NODE_NAME = "数据 crossbar axi_xbar_Nto1"
    # Nto1:扇入上限 = N_MST = 算子数(由 acc_app._xbar_cap 动态判定,与生成器 N=len(ops) 同源)。
    is_data_xbar = True
    DATA_DW_CHOICES = ["32", "64", "128", "256"]   # 数据位宽档(= BUS_DW 合法档)
    DEFAULT_DATA_DW = "128"

    def __init__(self):
        super().__init__()
        # 允许运行时删端口(set_fanin 收缩时要 delete_input;NodeGraphQt 默认禁删)。
        try: self.set_port_deletion_allowed(True)
        except Exception: pass   # 库版本不带这个接口时跳过
        # 数据位宽 DATA_WIDTH(隐藏属性,双击弹窗调下拉):默认 128。两端口(slave/master)都用它。
        _add_hidden_prop(self, "data_dw", str(self.DEFAULT_DATA_DW), items=list(self.DATA_DW_CHOICES))
        # Nto1:输入口【按实际算子数 N 真撑开成 N 个独立口】(每个算子的 per-op resizer 接自己专属的
        #   M_AXI 口),而不是一个 multi 口堆 N 根线。N 由 acc_app.set_fanin(N) 动态调整。
        # 端口名【不带位宽数字】:NodeGraphQt 用 port name 当连接字典键,改名会破坏已连线接;
        #   位宽由 port_dw()/接口摘要/_axi 行体现,改 data_dw 不动端口名(连接安全)。
        self.add_input("M_AXI[0] (←win0)")
        self.add_output("DRAM master×1")
        self.add_text_input("_io", "结构", "N 进 1 出 (N→1)")            # 由 acc_app 写入实际 N
        #   平铺顶层的数据 crossbar 按 ACC_DW 例化(随 Tout 档),DATA_WIDTH 下拉不进 RTL;算子最多 8 个(8 个控制窗口)。
        self.add_text_input("_axi", "AXI 位宽", "地址 32b / 数据 = ACC_DW(随 Tout 档);DATA_WIDTH 下拉只作画布标注")
        self.add_text_input("_info", "约束", "扇入 N = N_MST = 算子数(最多 8);固定优先级仲裁,ID 高位打来源")
        self.add_text_input("_tail", "下游(随 DRAM_DW)",
                            "合并出 BUS_DW 总线 → 仲裁后 resizer u_rsz_out(在平铺顶层 aivado_acc_flat 内)。"
                            "其后统一走 u_dma_wide(128→DRAM_DW)+ axi_arb_wide 宽路旁路 32b arb。")

        refresh_io_summary(self)   # 接口摘要: N in · M out · 位宽
    def data_dw(self):
        """数据位宽(int)。默认 128。"""
        try:
            return int(self.get_property("data_dw"))
        except Exception:
            return 128   # 属性还没建好或不是数字:按默认位宽
    def port_dw(self, port):
        return self.data_dw()   # slave/master 两端同宽 = DATA_WIDTH(须 = BUS_DW)

    def set_fanin(self, n):
        """把输入口数调到 n(=算子数)。RTL 的 axi_xbar_Nto1 有 N_MST 个 slave 口(各算子 master 进),
        这里就画出 N 个独立 M_AXI[i](win i,固定优先级 i),每口接一个算子,而不是一个口堆 N 根线。
        端口名不带位宽(改名会破坏 NodeGraphQt 连接键),位宽看 port_dw/接口摘要。"""
        _resize_ports(self, "in", max(1, int(n)),
                      lambda i: "M_AXI[%d] (←win%d)" % (i, i))
        refresh_io_summary(self)


class _WidthResizerBase(BaseNode):
    """统一的【AXI 位宽转换器】基类 —— 位宽转换器就是位宽转换器。

    底层全是同一个 RTL axi_width_resizer(S_DW→M_DW 位宽桥;各级降/升/直通都是它的同源特例)。
    几个用法(role)只是【接在哪一级 + 哪一端手调/哪一端固定 +
    端口名/导出实例名】不同,逻辑(port_dw/refresh_port_labels/badge)完全一致 → 全部提到此基类。

    每个子类只声明类属性(无需重写 __init__/port_dw/refresh_port_labels):
      ROLE          —— "per_op"/"wrapper"/"dma_wide"/"cpu_upsizer"/"dma_32"(标识 + 导出实例名映射)
      IN_PORT_NAME  —— 输入端口名(连线查找键,固定不带位宽;位宽走 badge)
      OUT_PORT_NAME —— 输出端口名(同上)
      S_DW_FIXED    —— None=S_DW 手调(配 s_dw 属性);int=S_DW 固定(无 s_dw 属性,port_dw 输入恒此值)
      M_DW_FIXED    —— None=M_DW 手调;int=M_DW 固定(输出恒此值,无 m_dw 配置)
      S_DW_ITEMS    —— S_DW 手调时下拉候选(仅 S_DW_FIXED is None 时用)
      M_DW_ITEMS    —— M_DW 手调时下拉候选(仅 M_DW_FIXED is None 时用)
      M_DW_VISIBLE  —— M_DW 用可见 text_input(True,宽路件 m_dw=DRAM_DW 展示)还是隐藏属性(False)
      WANT_IO_SUMMARY—— 是否加「接口摘要」行(CpuUpsizer 现状无,故 False)
      AXI_TEXT / INFO_TEXT —— _axi / _info 初始说明文本(None=不建该文本框)

    手调端(S_DW_FIXED/M_DW_FIXED is None)→ 注册 's_dw'/'m_dw' 配置属性;
    固定端 → 不注册该属性,port_dw 返回固定值。宽路件(M_DW_VISIBLE)用可见 text_input 'm_dw'
    并暴露 m_dw() 方法(导出/检查按 DRAM_DW 读),与现状逐一致。
    """
    __identifier__ = IDENTIFIER
    is_axi_resizer = True

    ROLE = ""
    IN_PORT_NAME = "S_AXI (S_DW)"
    OUT_PORT_NAME = "M_AXI (M_DW)"
    S_DW_FIXED = None
    M_DW_FIXED = None
    S_DW_ITEMS = ["64", "128", "256", "512"]
    M_DW_ITEMS = ["32", "64", "128", "256", "512"]
    S_DW_DEFAULT = "128"
    M_DW_DEFAULT = "128"
    M_DW_VISIBLE = False
    M_DW_LABEL = "输出位宽 DRAM_DW"
    WANT_IO_SUMMARY = True
    AXI_TEXT = None
    INFO_TEXT = None

    def __init__(self):
        super().__init__()
        self.add_input(self.IN_PORT_NAME)
        self.add_output(self.OUT_PORT_NAME)
        # S_DW:手调端注册隐藏属性 s_dw;固定端不建(port_dw 直接返回 S_DW_FIXED)。
        if self.S_DW_FIXED is None:
            _add_hidden_prop(self, "s_dw", self.S_DW_DEFAULT, items=self.S_DW_ITEMS)
        # M_DW:手调端注册;固定端不建。宽路件(M_DW_VISIBLE)= 可见 text_input(展示 DRAM_DW)。
        if self.M_DW_FIXED is None:
            if self.M_DW_VISIBLE:
                self.add_text_input("m_dw", self.M_DW_LABEL, self.M_DW_DEFAULT)
            else:
                _add_hidden_prop(self, "m_dw", self.M_DW_DEFAULT, items=self.M_DW_ITEMS)
        if self.AXI_TEXT is not None:
            self.add_text_input("_axi", "AXI 位宽", self.AXI_TEXT)
        if self.INFO_TEXT is not None:
            self.add_text_input("_info", "说明", self.INFO_TEXT)
        if self.WANT_IO_SUMMARY:
            refresh_io_summary(self)   # 接口摘要: N in · M out · 位宽

    # --- 取两端实际位宽:固定端=类属性,手调端=配置属性 ---
    def _s_dw(self):
        if self.S_DW_FIXED is not None:
            return self.S_DW_FIXED
        try:
            return int(self.get_property("s_dw"))
        except Exception:
            return 128   # 属性还没建好或不是数字:按默认位宽

    def m_dw(self):
        """宽路件(DmaWide/CpuUpsizer)暴露的 M_DW=DRAM_DW 取值方法;手调 M_DW 时也据此。"""
        if self.M_DW_FIXED is not None:
            return self.M_DW_FIXED
        try:
            return int(self.get_property("m_dw"))
        except Exception:
            return int(self.M_DW_DEFAULT)

    def port_dw(self, port):
        """位宽桥:输入口=S_DW(固定/手调),输出口=M_DW(固定/手调)。"""
        try:
            if port.type_() == "in":
                return self._s_dw()
        except Exception:
            pass   # 端口方向取不到:按输出口算(下一行)
        return self.m_dw()

    def refresh_port_labels(self):
        """据两端位宽刷新:输入口旁 [S_DWb] + 输出口旁 [M_DWb] badge(不动端口名)+ _axi/_info 文本。"""
        try:
            sdw = self._s_dw(); mdw = self.m_dw()
            for p in self.input_ports():
                _set_port_badge(p, "[%db]" % sdw)
            for p in self.output_ports():
                _set_port_badge(p, "[%db]" % mdw)
            mode = T("直通") if sdw == mdw else (T("上采 g_up→%d") % mdw if sdw < mdw else T("下采→%d") % mdw)
            if _node_has_prop(self, "_axi"):
                self.set_property("_axi", T("地址 32b(两端不变);数据 S_DW=%db → M_DW=%db(%s)") % (sdw, mdw, mode))
            if _node_has_prop(self, "_info"):
                self.set_property("_info", T("S_DW=%db → M_DW=%db:%s。") % (sdw, mdw, mode))
        except Exception:
            pass   # 位宽标注和说明文字没刷新;只是显示


class AxiResizerNode(_WidthResizerBase):
    """per-op AXI 位宽转换器 IP(axi_width_resizer u_rsz_k,在平铺顶层 aivado_acc_flat.v)。
    每个算子 M_AXI 后面接一个,把算子天然宽 S_DW(=16×Tout)收到总线 M_DW(128)。位置在【仲裁前】。
    生成器对每个算子无条件例化:S_DW=op_dw(随该算子 Tout),M_DW=BUS_DW=128。
    op_dw==128(Tout<=8)→ 内部直通(0开销,零回归);op_dw>128(Tout=16→256)→ 下采。"""
    NODE_NAME = "per-op 位宽转换器 axi_width_resizer (u_rsz_k)"
    # 这是个可配置 IP 节点(类似 Vivado AXI Data Width Converter)。S_DW 跟算子 Tout 自动联动。
    is_per_op_resizer = True
    ROLE = "per_op"
    IN_PORT_NAME = "算子 M_AXI (S_DW)"     # 端口名固定;位宽用端口旁 badge(随所连算子刷新)
    OUT_PORT_NAME = "总线 M_AXI (M_DW)"    # 端口名固定;总线侧统一 128
    # S_DW 跟所连算子联动(_layout 据算子 axi_data_width 写入);M_DW 手调(=BUS_DW)。
    #   普通算子 S_DW=16×Tout;INT8 路(convint8/pool)S_DW=8×Tout(如 Tout8→64)。
    S_DW_ITEMS = ["64", "128", "256", "512"]
    M_DW_ITEMS = ["32", "64", "128", "256", "512"]
    AXI_TEXT = "地址 32b(两端不变);数据 S_DW(随算子) → M_DW(=BUS_DW)"
    INFO_TEXT = "每算子一个(仲裁前)。S_DW=M_DW 直通;S_DW<M_DW 上采 g_up;S_DW>M_DW 下采。"


class WrapperResizerNode(_WidthResizerBase):
    """仲裁后 AXI 位宽转换器(axi_width_resizer u_rsz_out,在平铺顶层 aivado_acc_flat.v)。
    数据 crossbar 合并出的总线(ACC_DW)→ SoC 总线 128。ACC_DW==128(Tout<=8 全局档)时
    内部直通=零回归;ACC_DW>128(全局16)时下采。与 per-op resizer 同一 IP,位置在【仲裁后】。
    ★末级 DMA 宽度由 DMA_DW(=DRAM_DW)决定:统一走 u_dma_wide(axi_width_resizer 128→DMA_DW,
      DMA_DW=32 时降宽、=128 直通、>128 升宽)。本节点表示 u_rsz_out(收到 128)。
    平铺:u_rsz_out/u_dma_wide 都在单层 aivado_acc_flat.v 里。"""
    NODE_NAME = "仲裁后位宽转换器 axi_width_resizer (u_rsz_out)"
    is_wrapper_resizer = True   # 内部标识(导出实例名映射键),保留不变
    ROLE = "wrapper"            # 内部键(勿改):标识 u_rsz_out 这级 resizer 的角色
    IN_PORT_NAME = "总线 (ACC_DW)"          # 数据 xbar 合并出的总线宽
    OUT_PORT_NAME = "SoC 总线 (128)"        # 收到 SoC 统一 128
    S_DW_ITEMS = ["128", "256", "512"]      # 输入(ACC_DW),手调
    M_DW_ITEMS = ["32", "64", "128", "256", "512"]   # 输出 M_DW=BUS_DW,手调(须==data crossbar)
    AXI_TEXT = "地址 32b;数据 ACC_DW → M_DW(=BUS_DW)"
    INFO_TEXT = ("aivado_acc_flat 内例化(.S_DW=ACC_DW,.M_DW=BUS_DW)。S_DW=M_DW 直通;否则上/下采。仲裁【后】。"
                 "其后末级统一走 u_dma_wide(128→DMA_DW)。")

    def refresh_port_labels(self):
        # 与基类一致刷 badge,但 _axi 文本沿用 wrapper 措辞(ACC_DW)。
        try:
            sdw = self._s_dw(); mdw = self.m_dw()
            for p in self.input_ports():  _set_port_badge(p, "[%db]" % sdw)
            for p in self.output_ports(): _set_port_badge(p, "[%db]" % mdw)
            if _node_has_prop(self, "_axi"):
                self.set_property("_axi", T("地址 32b;数据 ACC_DW=%db → M_DW=%db(=BUS_DW)") % (sdw, mdw))
        except Exception:
            pass   # 位宽标注和说明文字没刷新;只是显示


class DmaWideNode(_WidthResizerBase):
    """加速器 DMA 末级 axi_width_resizer(u_dma_wide,在平铺顶层 aivado_acc_flat.v 的 g_dmawide 分支)。
    SoC 总线 128 → 加速器 DMA master DRAM_DW(.S_DW(128),.M_DW(DMA_DW=DRAM_DW))。
    DMA_DW==128 直通;<128(如 32)降宽;>128(256)升宽。★统一宽路:恒例化此件(一个 resizer 全覆盖各 DRAM_DW);
    其输出 DMA 被引出 SoC → axi_arb_wide in1(加速器 DMA)。"""
    NODE_NAME = "加速器 DMA 末级 axi_width_resizer (u_dma_wide, 128→DRAM_DW)"
    is_dma_wide = True
    ROLE = "dma_wide"
    DEFAULT_DRAM_DW = 128
    IN_PORT_NAME = "SoC 总线 (128)"
    OUT_PORT_NAME = "→ 宽 arb in1 (DRAM_DW)"   # 加速器宽 DMA 引出 → axi_arb_wide in1
    S_DW_FIXED = 128                            # S_DW 固定 128(SoC 总线侧)
    M_DW_VISIBLE = True                         # M_DW=DRAM_DW 用可见 text_input(由 _layout 写实际值)
    M_DW_DEFAULT = "128"
    AXI_TEXT = "地址 32b;数据 128 → DRAM_DW(DMA_DW)"
    INFO_TEXT = ("aivado_acc_flat g_dmawide:axi_width_resizer #(.S_DW(128),.M_DW(DMA_DW)) u_dma_wide。"
                 "128==DMA_DW 直通;<128 降;>128(256)升。统一宽路恒例化(一件覆盖各档)。")


class AccSramNode(BaseNode):
    """加速器片上 scratchpad SRAM(acc_sram256_mmio_ctrl_8mem u_acc_mmio,在 aivado_acc_flat 内)。
    8 个存储 bank(mem0..7,每 bank 独立 wen/waddr/wdata + ren/raddr/rdata),存算子中间激活。
    双面访问:①CPU 经 MMIO(S_AXI,来自 SoC 的 axi4_lite_tap output7)读写(灌输入/取输出);
             ②算子经 mem0..7 直连口读写激活(compute datapath)。★RD_LATENCY=1,与 tap output6=算子 CSR 并列。"""
    __identifier__ = IDENTIFIER
    NODE_NAME = "加速器片上 SRAM scratchpad (acc_sram256_mmio_ctrl_8mem, 8 banks)"
    is_acc_sram = True
    _BANK_PORT = "算子 scratchpad 口 (8 banks: mem0..7)"
    # 按设计【不在画布内连线】的口:8 个 bank 直连各算子,块图上不逐 bank 画线。
    #   acc_app 的「检查 AXI 参数」据此不把它报成"悬空口"。
    EXTERNAL_PORTS = (_BANK_PORT,)

    def __init__(self):
        super().__init__()
        self.add_input("CPU MMIO (from RiscvSoc tap output7, 32b)")
        self.add_output(self._BANK_PORT)   # 面向算子的 bank 直连(块图不逐 bank 连线)
        self.add_text_input("_io", "结构",
                            "S_AXI MMIO 从口 + 8 bank 直连算子(mem0..7 各 wen/waddr/wdata/ren/raddr/rdata)")
        self.add_text_input("_axi", "AXI 位宽", "MMIO 地址 32b / 数据 32b(AXI4-Lite);bank 数据宽 256b")
        self.add_text_input("_info", "作用",
                            "aivado_acc_flat 内:acc_sram256_mmio_ctrl_8mem #(.RD_LATENCY(1)) u_acc_mmio。"
                            "算子中间激活的片上 scratchpad,8 独立 bank;CPU 经 SoC tap output7 MMIO 灌/取,"
                            "算子经 mem0..7 口 compute。与算子 CSR(tap output6→u_ctrl_xbar)并列,同属加速器 MMIO 区。")
        refresh_io_summary(self)   # 接口摘要: N in · M out · 位宽

    def port_dw(self, port):
        return 32   # MMIO 侧 32b(bank 侧 256 是内部,不画在端口)


class RdSplitNode(BaseNode):
    """加速器读突发 4KB 边界拆分器(axi_rd_4kb_split u_acc_rd_split,在 biriscv_soc.v 的 g_dramwide 分支)。
    位置:加速器宽 DMA 读口(u_dma_wide 读通道)→ 本件 → axi_arb_wide in1。只拆【读】突发:
    一笔跨 4KB 页边界的 INCR 读 → 按边界切成多笔下游突发,R 流拼接(吞掉中间 RLAST);写通道不经此件。
    背景:算子特征行按字节连续排布,读突发天然跨 4KB;AXI 协议禁止跨界突发,真 MIG 跨界读尾数据错
    (Genesys2 实测污染 → 预测恒 0)。单笔在途、地址已对齐、非 INCR 原样透传。★两端全 DRAM_DW。"""
    __identifier__ = IDENTIFIER
    NODE_NAME = "加速器读 4KB 拆分器 axi_rd_4kb_split (u_acc_rd_split)"
    is_rd_split = True          # 生成器/布局识别键
    DEFAULT_DRAM_DW = 128       # 展示用默认(真实值由 _layout 按 DRAM_DW 写入)

    def __init__(self):
        super().__init__()
        self.add_input("加速器宽DMA读 (from u_dma_wide, DRAM_DW)")
        self.add_output("→ 宽 arb in1 (DRAM_DW)")
        self.add_text_input("dram_dw", "数据位宽 DW(=DRAM_DW)", str(self.DEFAULT_DRAM_DW))  # 由 _layout 写实际 DRAM_DW
        self.add_text_input("_io", "结构", "1 进 1 出(读突发拆分,写通道不经此件)")
        self.add_text_input("_axi", "AXI 位宽", "地址 32b / 数据 = DRAM_DW(两端同宽)")
        self.add_text_input("_info", "作用",
                            "biriscv_soc g_dramwide:axi_rd_4kb_split #(.DW(DRAM_DW),.IDW(4)) u_acc_rd_split。"
                            "跨 4KB 页边界的 INCR 读突发切成多笔下游突发→R 流拼接(真 MIG 跨界读会错,仿真模型不查)。"
                            "位于 u_dma_wide 读口 → axi_arb_wide in1 之间;写通道直连不经此件。")
        refresh_io_summary(self)   # 接口摘要: N in · M out · 位宽

    def dram_dw(self):
        try:
            return int(self.get_property("dram_dw"))
        except Exception:
            return self.DEFAULT_DRAM_DW

    def port_dw(self, port):
        return self.dram_dw()   # 读拆分器两端同宽 = DRAM_DW


class SocArbNode(BaseNode):
    """SoC AXI 仲裁器 axi4_arb(在 soc.v)。3 进 1 出 32bit:把 CPU 三路(JTAG调试 + 取指 + 访存)
    仲裁合并成 1 路 32bit → 再经 CpuUpsizer 升宽 + axi_arb_wide(2→1) → DRAM。
    接法:inport0=JTAG调试, inport1=cpu_d(访存), inport2=cpu_i(取指), outport→升宽器。
    架构统一:加速器 DMA 恒走独立宽路(u_dma_wide)旁路本 arb,不管 DRAM_DW 多少都不进。
      axi4_arb 模块是 4-in,inport3 恒 tie-off。"""
    __identifier__ = IDENTIFIER
    NODE_NAME = "SoC 仲裁器 axi4_arb (3→1, 32b)"
    is_soc_arb = True
    arb_inports = 3          # 统一宽路后:只合 CPU 三路(jtag/cpu_d/cpu_i),加速器旁路不进 arb

    def __init__(self):
        super().__init__()
        # 3 个【独立】inport(与 RTL axi4_arb 实际使用的三路一一对应)。
        #   架构统一:加速器 DMA 恒走独立宽路(旁路本 arb)。axi4_arb 模块是 4-in,inport3 在 RTL 里接 0;
        #   GUI 只画实际用的 3 路。
        self.add_input("inport[0] JTAG调试 (32b)")
        self.add_input("inport[1] cpu_d 访存 (32b)")
        self.add_input("inport[2] cpu_i 取指 (32b)")
        self.add_output("DRAM master×1 (→升宽器→2→1宽arb, 32b)")
        self.add_text_input("_io", "结构", "3 进 1 出 (3→1, 固定;只合 CPU 三路,加速器旁路)")
        self.add_text_input("_axi", "AXI 位宽", "地址 32b / 数据 32b(全 32b)")
        self.add_text_input("_info", "inport 映射",
                            "0=JTAG调试 · 1=cpu_d(访存) · 2=cpu_i(取指) → outport→升宽器→2→1宽arb→DRAM。"
                            "★2026-07 统一宽路(所有 DRAM_DW 档,含32):加速器 DMA 恒走独立宽路旁路本 arb,故只 3 路"
                            "(原 inport3 加速器口已删)。本 arb 只合 CPU/boot 三路,再经 CpuUpsizer 升宽 → axi_arb_wide。")

        refresh_io_summary(self)   # 接口摘要: N in · M out · 位宽
    def port_dw(self, port):
        return 32   # arb 全 32b


# ===== 宽路节点(统一宽路后【所有 DRAM_DW 档,含32】都存在;在 biriscv_soc.v 的 g_dramwide 分支)=====

class CpuUpsizerNode(_WidthResizerBase):
    """CPU 升宽器 axi_width_resizer(u_cpu_upsizer,在 biriscv_soc.v 的 g_dramwide 分支)。
    把 32b axi4_arb 合并出的「CPU/boot 合并流(32b)」升宽到 DRAM_DW(.S_DW(32), .M_DW(DRAM_DW)),
    再送进宽仲裁器 axi_arb_wide 的 in0。★统一宽路:所有 DRAM_DW 档(含32)都例化;DRAM_DW=32 时为 32→32 直通。"""
    NODE_NAME = "CPU 升宽器 axi_width_resizer (u_cpu_upsizer, 32→DRAM_DW)"
    is_cpu_upsizer = True
    ROLE = "cpu_upsizer"
    DEFAULT_DRAM_DW = 128   # 展示用默认(真实值由 _layout 按 DRAM_DW 写入)
    IN_PORT_NAME = "CPU/boot 合并流 (32b)"     # axi4_arb 32b 合流输出
    OUT_PORT_NAME = "→ 宽 arb (DRAM_DW)"        # 升宽后进 axi_arb_wide in0
    S_DW_FIXED = 32                             # S_DW 固定 32(CPU 侧)
    M_DW_VISIBLE = True                         # M_DW=DRAM_DW 用可见 text_input(由 _layout 写实际值)
    M_DW_DEFAULT = "128"
    WANT_IO_SUMMARY = False                     # 沿用现状:本节点无「接口摘要」行
    AXI_TEXT = "地址 32b(不变);数据 32 → DRAM_DW(升宽)"
    INFO_TEXT = ("biriscv_soc g_dramwide:axi_width_resizer #(.S_DW(32),.M_DW(DRAM_DW)) u_cpu_upsizer。"
                 "把 CPU/boot 32b 合并流升宽到 DRAM_DW → axi_arb_wide in0。统一宽路:所有档都在(32档为直通)。")


class WideArbNode(BaseNode):
    """宽仲裁器 axi_arb_wide(u_dram_arb,在 biriscv_soc.v 的 g_dramwide 分支)。
    2 进 1 出 DRAM_DW:in0=CPU 升宽流(经 u_cpu_upsizer),in1=加速器宽 DMA(aivado_acc_flat 的 u_dma_wide),
    合流出 1 路 DRAM_DW → 宽 DRAM(mem_*)。★统一宽路:所有 DRAM_DW 档(含32)都例化(.DATA_WIDTH(DRAM_DW))。"""
    __identifier__ = IDENTIFIER
    NODE_NAME = "宽仲裁器 axi_arb_wide (2→1, DRAM_DW)"
    is_wide_arb = True
    arb_inports = 2          # 固定 2 inport(in0=CPU升宽 · in1=加速器宽DMA)
    DEFAULT_DRAM_DW = 128    # 展示用默认(真实值由 _layout 按 DRAM_DW 写入)

    def __init__(self):
        super().__init__()
        # 2 个【独立】inport(与 RTL axi_arb_wide 的 in0/in1 一一对应,不用单个 multi 口堆 2 根线)。
        self.add_input("in0 CPU升宽 (DRAM_DW)")
        self.add_input("in1 加速器宽DMA (DRAM_DW)")
        self.add_output("DRAM master×1 (DRAM_DW)")
        self.add_text_input("dram_dw", "数据位宽 DRAM_DW", str(self.DEFAULT_DRAM_DW))   # 由 _layout 写实际 DRAM_DW
        self.add_text_input("_io", "结构", "2 进 1 出 (2→1, 固定;2 个独立 inport)")
        self.add_text_input("_axi", "AXI 位宽", "地址 32b / 数据 = DRAM_DW(全宽)")
        self.add_text_input("_info", "inport 映射",
                            "in0=CPU 升宽流(u_cpu_upsizer 32→DRAM_DW) · in1=加速器宽 DMA(u_dma_wide 128→DRAM_DW) "
                            "→ outport=宽 DRAM(mem_*)。biriscv_soc g_dramwide: axi_arb_wide #(.DATA_WIDTH(DRAM_DW))。")

    def dram_dw(self):
        try:
            return int(self.get_property("dram_dw"))
        except Exception:
            return self.DEFAULT_DRAM_DW

    def port_dw(self, port):
        return self.dram_dw()   # 宽 arb 两端全 DRAM_DW


# 片外 DRAM:AXI slave(被 32b axi4_arb 或宽 axi_arb_wide 合并出的总线访问)
#   DRAM 数据位宽可配 DRAM_DW ∈ {32,64,128,256}(对应 tb/common/axi4_ram_wide.v 的 DATA_WIDTH)。
#     DRAM_DW=32(默认)= 窄路(加速器走 128→32 → 32b axi4_arb);
#     DRAM_DW>32 = 方案② 宽路(加速器宽 DMA + CPU 升宽流在 axi_arb_wide 合流 → 宽 DRAM)。
class DramNode(BaseNode):
    # 次顶层【边界端口】,不是画布内部 IP:暴露的是次顶层 biriscv_soc 的 DRAM AXI master 总线
    #   (mem_*,数据宽=DRAM_DW),连出去到【板级顶层】里的 DDR4 控制器(DDR4 不在 GUI 生成的这层)。
    __identifier__ = IDENTIFIER
    NODE_NAME = MEM_PATH_NODE_NAME   # 接到哪块内存的说法统一在 gui/mem_path.py
    is_dram = True   # 双击 → DRAM_DW 配置对话框(选 32/64/128/256,联动数据通路)
    is_boundary_port = True   # 边界端口标记(生成器据此当次顶层端口,不例化内部实例)
    port_kind = "axi"         # 暴露 AXI 总线(区别于 UART/SPI 的引脚端口)
    # DRAM_DW 顶层参数:biriscv_soc #(.DRAM_DW) → soc #(.DRAM_DW) → aivado_acc_flat #(.DMA_DW(DRAM_DW))。
    DRAM_DW_CHOICES = ["32", "64", "128", "256"]
    DEFAULT_DRAM_DW = "32"

    def __init__(self):
        super().__init__(qgraphics_item=PortNodeItem)   # 端口图元(None → 回退默认卡片,不崩)
        self.add_input("AXI 总线 (mem_*, DRAM_DW)", multi_input=True)
        # DRAM 数据位宽(DRAM_DW):隐藏属性,双击 DRAM 端口弹窗调(不在节点上直接调)。
        _add_hidden_prop(self, "dram_dw", str(self.DEFAULT_DRAM_DW), items=list(self.DRAM_DW_CHOICES))
        #   平台读通路:256 位一个 HP 口(交付)/ 512 位两个 HP 口(models/platform_rd.json;双击 DRAM 端口在同一个对话框里选)
        _add_hidden_prop(self, "rd_bits", "256", items=["64", "128", "256", "512"])
        self.add_text_input("_boundary", "边界端口", MEM_PATH_NODE_DESC)

        refresh_io_summary(self)   # 接口摘要: N in · M out · 位宽
    def dram_dw(self):
        """DRAM 数据位宽(int)。默认 32(零回归基线)。"""
        try:
            return int(self.get_property("dram_dw"))
        except Exception:
            return 32   # 属性还没建好或不是数字:按默认位宽

    def port_dw(self, port):
        return self.dram_dw()   # DRAM 侧 = DRAM_DW(32 时经 128→32;>32 时经宽 arb)


# RISC-V + SoC 底座(永远在,不可裁)。对加速器是 AXI master(CPU 配 CSR + 访存)。
# 像 Vivado 的 Zynq MPSoC block:片内外设(uart_lite/spi_lite/…)的引脚接口【集成在本节点身上】
#   直接暴露到外部(板级顶层接物理引脚),不另摆端口节点。
class RiscvSocNode(BaseNode):
    is_undeletable = True     # 每个工程都要有的底座:主窗口的删除动作跳过它(节点上写着「永远在,不可裁」)
    __identifier__ = IDENTIFIER
    NODE_NAME = "biRISC-V SoC (底座)"
    # 集成在本节点上的对外引脚端口名(MPSoC 风)。UART 必引;SPI/GPIO 跟 Keep 复选框联动。
    _UART_PORT = "UART (→外部引脚 uart_tx/rx)"
    _SPI_PORT  = "SPI (→外部引脚 spi_clk/mosi/miso/cs)"
    _GPIO_PORT = "GPIO (→外部引脚 gpio)"
    _PERIPH_PORT = {"periph_spi": _SPI_PORT, "periph_gpio": _GPIO_PORT}
    # 按设计【不在画布内连线】的口:它们直接引到次顶层的物理引脚(板级顶层去接),
    #   画布里永远是悬着的。acc_app 的「检查 AXI 参数」据此不把它们报成"悬空口"。
    EXTERNAL_PORTS = (_UART_PORT, _SPI_PORT, _GPIO_PORT)

    def __init__(self):
        super().__init__()
        self.set_port_deletion_allowed(True)   # 允许动态增删端口(SPI/GPIO 跟 Keep 复选框联动必需)
        self.add_output("配置流 (→CSR, 32b)")    # 0x96xxxxxx:经控制 crossbar 配算子 CSR
        self.add_output("取指 cpu_i (→arb, 32b)")  # 0x80000000 取指 → axi4_arb inport2
        self.add_output("访存 cpu_d (→arb, 32b)")  # load/store → axi4_arb inport1
        # JTAG 调试 master(dbg_*,OpenOCD SBA 读写内存/外设,不暂停核)→ axi4_arb inport0。
        #   RTL:biriscv_soc 的 dbg_* → soc.inport_* → axi4_arb inport0(见 biriscv_soc.v:294)。
        self.add_output("JTAG调试 dbg (→arb inport0, 32b)")  # JTAG SBA → axi4_arb inport0
        # 加速器片上 SRAM 的 MMIO 配置口(SoC axi4_lite_tap output7 → acc_sram256_mmio_ctrl_8mem)。
        #   与算子 CSR(output6→控制 crossbar)并列的另一路 MMIO,CPU 直接灌/取片上激活 scratchpad。
        self.add_output("加速器SRAM MMIO (→scratchpad, 32b)")  # tap output7 → u_acc_mmio(片上 SRAM)
        # MPSoC 风:片内外设引脚接口集成在本节点上,直接暴露到外部(板级顶层接物理引脚)。
        #   放【左侧】= input 口(NodeGraphQt input 画左边缘),悬空朝外,与右侧 CPU/加速器口分开。
        #   UART 必引(恒有);SPI/GPIO 可选,跟下面 Keep 复选框联动(见 sync_periph_ports)。
        self.add_input(self._UART_PORT, multi_input=False)   # UART:必引,恒有,左侧悬空对外
        self.add_text_input("_cpu", "CPU", "biRISC-V RV32 + JTAG 调试(SBA)")
        self.add_text_input("_axi", "AXI 位宽", "配置流 32b(AXI4-Lite) · 取指/访存/JTAG 32b → 经 axi4_arb 汇 DRAM")
        self.add_text_input("_note", "状态", "永远在,不可裁。取指(cpu_i)+访存(cpu_d)+JTAG 调试(dbg)各一路进 arb")
        # 可选外设 SPI/GPIO:Keep 勾上 → 引出对外端口;不勾 → 不引(导出 +DISABLE_SPI/DISABLE_GPIO)。
        #   UART/QSPI/JTAG 必选(不列复选框,UART 恒引端口)。
        self.add_checkbox("periph_spi",  "SPI (spi_lite @0x93)",  "保留 SPI",  True)
        self.add_checkbox("periph_gpio", "GPIO (gpio @0x94)",     "保留 GPIO", True)
        # 直接挂复选框控件的 value_changed 信号 → 勾选【实时】增删对外端口。
        #   (NodeGraphQt 复选框勾选不发 graph.property_changed,只发 widget 自己的 value_changed。)
        for _prop in ("periph_spi", "periph_gpio"):
            try:
                _w = self.get_widget(_prop)
                if _w is not None and hasattr(_w, "value_changed"):
                    _w.value_changed.connect(lambda *a: self.sync_periph_ports())
            except Exception:
                pass   # 接不上也行:主窗口的 property_changed 那条路同样会调 sync_periph_ports
        self.sync_periph_ports()   # 按 Keep 复选框(默认都勾)引出 SPI/GPIO 端口

    def sync_periph_ports(self):
        """SPI/GPIO 对外端口跟随 Keep 复选框:勾上→引出端口,不勾→删端口(=DISABLE_*)。
        UART 必引(恒有,不在此列)。由复选框 value_changed 信号实时触发。"""
        try:
            ins = self.inputs()   # {name: Port} —— 外设口在【左侧】= input
        except Exception:
            return   # 节点还没建完:这次不同步
        # 先删掉现有的 SPI/GPIO 端口(它们无连线,安全),再按固定顺序 SPI→GPIO 按勾选重加 → 顺序稳定。
        for pname in self._PERIPH_PORT.values():
            if pname in ins:
                try: self.delete_input(ins[pname])
                except Exception: pass   # 删不掉(这个口本来就不在):下面照常按勾选重加
        for prop, pname in self._PERIPH_PORT.items():
            try:
                _w = self.get_widget(prop)                 # 读控件当前值(最新,不怕 property 滞后)
                want = bool(_w.get_value()) if _w is not None else bool(self.get_property(prop))
            except Exception:
                try: want = bool(self.get_property(prop))
                except Exception: want = True
            if want:
                try: self.add_input(pname, multi_input=False)
                except Exception as e: from acc_common import report_problem; report_problem(T("外设端口没能跟上勾选的变化。"), e)

    # 取消勾选的外设 → DISABLE 宏(供 export 收集)。UART/QSPI/JTAG 不可裁,不在此列。
    PERIPH_CUT = [("periph_spi", "DISABLE_SPI"), ("periph_gpio", "DISABLE_GPIO")]

    def disabled_periph_macros(self):
        out = []
        for prop, macro in self.PERIPH_CUT:
            try:
                if not bool(self.get_property(prop)):   # 未勾选 = 裁掉
                    out.append(macro)
            except Exception as e:
                from acc_common import report_problem
                report_problem(T("外设裁剪选项「%s」读不出来,导出时按保留这个外设处理") % prop, e)
        return out

    def port_dw(self, port):
        return 32   # 配置流(AXI4-Lite)+ 访存流都是 32b


# 画布上可作为「算子」的节点(带 op_key,翻译成 gen_acc_top 算子清单)
# BUILTIN_NODES 在文件末尾由 gui/ops_builtin.json 构建(须在 _make_custom_node 定义后)。


# ===================== 算子内部架构(双击进子画布)=====================
# 每个算子的内部数据通路:子模块节点 + 连线。双击算子节点 → 进子画布画出来。
# blocks: [(id, 显示名, 一句话)],edges: [(from_id, to_id)]。尽量贴近真实 RTL 子模块。
class _InternalNode(BaseNode):
    """子画布里的「内部子模块」节点(只展示,不参与生成)。"""
    __identifier__ = IDENTIFIER + ".internal"
    NODE_NAME = "internal_block"

    def __init__(self):
        super().__init__()
        self.add_input("in", multi_input=True)
        self.add_output("out", multi_output=True)


def _make_internal_node(blk_id, label, desc):
    def __init__(self):
        _InternalNode.__init__(self)
        if desc:
            self.add_text_input("_desc", "说明", desc)
    cls_name = "Int_" + re.sub(r"[^0-9A-Za-z_]", "_", blk_id)
    return type(cls_name, (_InternalNode,), {"NODE_NAME": label, "__init__": __init__,
                                             "__module__": __name__})


# 内部拓扑(贴合 RTL:conv/convint8 = conv_top / conv_top 的 6 大子模块;elem/matrix 取代表性级)
OP_INTERNALS = {
    "conv": {
        "title": "Conv 核内部 (FP16×INT4 → FP20 累加 → FP16)",
        "blocks": [
            ("reg",  "convfp_reg (CSR)",       "S_AXI 控制寄存器,配尺寸/基址/start"),
            ("dma",  "conv_dma",             "激活/权重 DMA(经 MCIF 读 DRAM)"),
            ("buf",  "conv_buf (mem0/1)",    "片上激活/权重 SRAM + 取数 FSM"),
            ("fsm",  "conv_fsm",             "卷积循环 FSM(出激活/权重读地址)"),
            ("mac",  "Systolic MAC",           "脉动阵列 FP16×INT4 乘累加 → FP20"),
            ("acc",  "Accumulation",           "部分和累加 → FP20"),
            ("act",  "Activation (BN/ResAdd)", "BN/残差加 + FP20→FP16 + wdma 写回"),
        ],
        "edges": [("reg","dma"),("reg","fsm"),("dma","buf"),("fsm","buf"),
                  ("buf","mac"),("mac","acc"),("acc","act")],
    },
    "convint8": {
        "title": "ConvInt8 核内部 (INT8×INT8 → INT32 → requantize → INT8)",
        "blocks": [
            ("reg",  "convi8_reg (CSR)",       "S_AXI 控制寄存器(窗口1)"),
            ("dma",  "conv_dma",             "INT8 激活/权重 DMA(经 MCIF)"),
            ("buf",  "conv_buf (mem6/7)",    "INT8 激活/权重 SRAM(独立 mem6/7)+ 取数"),
            ("fsm",  "conv_fsm",           "卷积 FSM(chout 内层 reorder,配紧密打包)"),
            ("mac",  "Systolic MAC (INT8)",    "脉动阵列 INT8×INT8 → INT20 部分和"),
            ("acc",  "Accumulation (INT32)",   "INT32 累加 + requantize(右移+饱和)→ INT8"),
            ("res",  "ResAdd (INT8, 可选)",    "INT8 残差加 + 饱和(节点勾 ResAdd 才启用)"),
            ("pack", "conv_post_pack",        "2 通道组 8+8 → 紧密 16 INT8/像素"),
            ("wdma", "wdma",                   "满 16-INT8 笔写回 DRAM"),
        ],
        "edges": [("reg","dma"),("reg","fsm"),("dma","buf"),("fsm","buf"),
                  ("buf","mac"),("mac","acc"),("acc","res"),("res","pack"),("pack","wdma")],
    },
    "elem": {
        "title": "Elementwise 核内部",
        "blocks": [
            ("reg",  "elem/filter CSR",       "elem 和 filter 各一张寄存器表、一个 CSR 窗口(2/9)"),
            ("rdma", "rdma (mcif_rd_1r)",     "读两路输入(经 MCIF)"),
            ("op",   "EW op / Filter",        "逐元素运算(add/mul…)或 Filter 路"),
            ("wdma", "wdma (mcif_wr_1w)",     "结果写回 DRAM"),
        ],
        "edges": [("reg","rdma"),("rdma","op"),("op","wdma")],
    },
    "matrix": {
        "title": "Matrix 核内部 (含 Softmax/LN/CHpool/MVM/MVMtrp)",
        "blocks": [
            ("reg",   "gemm/softmax/ln/chpool CSR", "每个子算子一张寄存器表、一个 CSR 窗口(3/6/7/8)"),
            ("rdma",  "rdma (mcif_rd_2r)",     "dat + Wt 读(Wt 口与 Aux 复用)"),
            ("gemm",  "GEMM (systolic)",       "MVM/Trans/FWtrans 脉动阵列(mem4/5)"),
            ("sm",    "Softmax",               "FP20 累加 + 除法(用 Conv 的 Argmax)"),
            ("chpool","CHPool",                "通道池化(Tout_ACC)"),
            ("ln",    "LayerNorm",             "层归一化(mem2/3)"),
            ("wdma",  "wdma (mcif_wr_1w)",     "结果写回 DRAM"),
        ],
        # 子功能块的 id 要和 MatrixNode.subfuncs 的 internal_block_id 对上(chpool/ln/gemm)
        "edges": [("reg","rdma"),("rdma","gemm"),("rdma","sm"),("rdma","chpool"),("rdma","ln"),
                  ("gemm","wdma"),("sm","wdma"),("chpool","wdma"),("ln","wdma")],
    },
}


def internal_node_classes_for(op_key):
    """为某算子的内部拓扑动态生成 {blk_id: 节点类};未知 key 返回 None。"""
    spec = OP_INTERNALS.get(op_key)
    if not spec:
        return None
    return {b[0]: _make_internal_node(f"{op_key}_{b[0]}", b[1], b[2]) for b in spec["blocks"]}


# ---------------- GUI 注册的自定义算子(gui/custom_ops.json)----------------
# 「注册新算子」对话框写进 JSON,这里启动时读出来动态造节点类、并进算子列表,
# 不必手改本文件。每条目字段见 custom_ops.py。
_SUBFUNC_BLOCK_ALIAS = {"sconv": "gemm"}   # 旧内部块 id -> 新 id(见 _make_custom_node)


def _make_custom_node(key, spec, cls_name=None):
    """按一条算子 spec 动态生成一个 _OpNodeBase 子类(内置与自定义算子共用的唯一工厂)。

    spec 里的【旋钮字段】(tout_param/tin_param/int8/cache_spec/subfuncs/res_add…)映射成
    与节点同名的【类属性】(tout_configurable/PER_CH_BITS/cache_spec/…),双击配置对话框、
    导出旋钮透传全部走同一套逻辑(_OpNodeBase.__init__ 与 acc_app._open_node_config)。
    内置五算子也由本工厂从 gui/ops_builtin.json 构建:
      额外识别 ctrl_win(仅初始展示,实际窗口走分配器;ops_builtin 已不带)/
      hints{mcif,mem,axi_m,res_add_text}(mem 缺省自动由 mems 格式化)/ method_prop(pool 池化方式)/
      显式 tout_configurable/tin_configurable(pool:tout_param=None 但走 PL_ 宏可切档)/
      tout_experimental / per_ch_bits / cls_name 覆盖(保持 ConvInt8Node 等历史类名)。"""
    mems = spec.get("mems", [])
    mem_desc = ", ".join(f"mem{m['idx']}({m['aw']}b/{m['dw']}b)" for m in mems) or "无"
    has_res = bool(spec.get("res_add"))
    # 内部块 id 的旧名:矩阵乘核从 s_CONV 改名为 GEMM 时,块 id 跟着从 sconv 改成 gemm;
    #   旧的 gui/custom_ops.json 里写的 sconv 在这里换成新 id,照样能和内部架构图对上。
    subfuncs = [list(sf[:3]) + [_SUBFUNC_BLOCK_ALIAS.get(sf[3], sf[3])] + list(sf[4:]) if len(sf) >= 4 else sf
                for sf in (spec.get("subfuncs") or [])]
    # 加法型子功能:[[prop,标签,宏],...],【勾选才发宏】(与 subfuncs 的 DISABLE_* 相反)。
    #   用于 ELEM_VLA 这种"默认不开、开了才多出算子 mode"的特性。
    enable_subfuncs = spec.get("enable_subfuncs") or []
    hints = spec.get("hints") or {}
    method_prop = spec.get("method_prop")

    def __init__(self):
        _OpNodeBase.__init__(self)   # base 已按 tout_configurable/cache_spec 挂好 Tout/缓存旋钮
        if hints.get("axi_m"):       # 覆盖 base 的 M_AXI 说明(如 pool 的 INT8 8×Tout 宽)
            self.set_property("_axi_m", T(hints["axi_m"]))
        self.add_text_input("_mcif", "MCIF", hints.get("mcif", "(自定义算子,专用 MCIF 见 export 登记)"))
        self.add_text_input("_mem", "私有 SRAM", hints.get("mem", mem_desc))
        if spec.get("conflict_keys"):
            self.add_text_input("_note", "互斥", T("与 %s 抢 mem,不能共存") % "/".join(spec["conflict_keys"]))
        # ResAdd 复选框(核有残差旁路时;conv/convint8 同款)
        if has_res:
            self.add_checkbox("res_add", "ResAdd 残差加", hints.get("res_add_text", "启用残差加"), False)
        # 可裁子功能复选框(默认保留=勾选;取消 → 导出发 +define+<宏> 不例化)
        for prop, label, macro, blk in subfuncs:
            self.add_checkbox(prop, label, T("保留 %s") % T(label), True)
        # 加法型:默认【不勾】,勾了才发宏
        for prop, label, macro in enable_subfuncs:
            self.add_checkbox(prop, label, T("启用 %s") % T(label), False)
        # 隐藏方法属性(pool 的池化方式 max/min/avg,双击弹窗调)
        if method_prop:
            _add_hidden_prop(self, method_prop["name"], method_prop["default"],
                             items=list(method_prop["items"]))
        if getattr(type(self), "cache_spec", None):
            _set_cache_defaults(self)

    # per_ch_bits:节点上 M_AXI 每通道位宽(int8 路=8,FP16 路=16);缺省按 int8 推。
    per_ch = spec.get("per_ch_bits", 8 if spec.get("int8") else 16)
    attrs = {
        "enable_subfuncs": enable_subfuncs,
        "NODE_NAME": spec.get("node_name", f"{key} 核 (独立 AXI)"),
        "op_key": key,
        "mod": spec.get("mod", ""),
        "inst": spec.get("inst", ""),
        "mems": mems,
        "conflict_keys": spec.get("conflict_keys", []),
        # —— 旋钮 → 类属性(显式给了就用显式;否则按有无 param 名推)——
        "tout_configurable": bool(spec.get("tout_configurable", spec.get("tout_param"))),
        "tin_configurable":  bool(spec.get("tin_configurable",  spec.get("tin_param"))),
        "PER_CH_BITS": int(per_ch),
        "AXI_DW": spec.get("axi_dw"),
        "cache_spec": [tuple(c) for c in (spec.get("cache_spec") or [])],
        "subfuncs":   [tuple(sf) for sf in subfuncs],
        "__init__": __init__,
        "__module__": __name__,    # 让 NodeGraphQt 能按 identifier.类名 注册
    }
    if "ctrl_win" in spec:
        attrs["ctrl_win"] = spec["ctrl_win"]
    if "tout_experimental" in spec:
        attrs["tout_experimental"] = spec["tout_experimental"]
    # 类名:显式覆盖(内置保持历史类名如 ConvInt8Node) > 按 key 派生
    if not cls_name:
        cls_name = "".join(p.capitalize() for p in key.split("_")) + "Node"
    return type(cls_name, (_OpNodeBase,), attrs)


# ---- 内置六算子:从 gui/ops_builtin.json(唯一真相源)构建 ----
#   ⚠ 节点类是按 json 动态建的,但【注册给画布的清单 BUILTIN_NODES 是显式列举的】——
#     加了新算子只改 json 不够,这里漏一个,acc_app 的 by_key 就没有它,
#     _load_example 的 `valid_keys = [k for k in op_keys if k in by_key]` 会把它【静默丢掉】:
#     画布上不出现该算子、导出的工程也没有,而且一句警告都没有。
_BUILTIN_JSON = os.path.join(os.path.dirname(os.path.abspath(__file__)), "ops_builtin.json")
_BUILTIN_CLS_NAMES = {"conv": "ConvNode", "convint8": "ConvInt8Node", "pool": "PoolNode",
                      "elem": "ElemNode", "matrix": "MatrixNode", "depthwise": "DepthwiseNode",
                      "convdw": "ConvDWNode", "mx": "MxNode"}


def _load_builtin_nodes():
    """读 ops_builtin.json → {key: 节点类}。node 段 + gen 段(接线/旋钮参数)合成工厂 spec。"""
    with open(_BUILTIN_JSON, encoding="utf-8") as f:
        data = json.load(f)
    out = {}
    for key, entry in data.items():
        if key.startswith("__"):
            continue
        g, n = entry["gen"], entry["node"]
        spec = dict(n)
        spec.update({"mod": g["mod"], "inst": g["inst"], "mems": g.get("mems", []),
                     "tout_param": g.get("tout_param"), "tin_param": g.get("tin_param"),
                     "int8": g.get("int8", False)})
        out[key] = _make_custom_node(key, spec, cls_name=_BUILTIN_CLS_NAMES.get(key))
    return out


_BUILTIN_NODE_MAP = _load_builtin_nodes()
ConvNode     = _BUILTIN_NODE_MAP["conv"]
ConvInt8Node = _BUILTIN_NODE_MAP["convint8"]
PoolNode     = _BUILTIN_NODE_MAP["pool"]
ElemNode     = _BUILTIN_NODE_MAP["elem"]
MatrixNode   = _BUILTIN_NODE_MAP["matrix"]
DepthwiseNode = _BUILTIN_NODE_MAP["depthwise"]
ConvDWNode    = _BUILTIN_NODE_MAP["convdw"]
MxNode        = _BUILTIN_NODE_MAP["mx"]
# 这张表要和 ops_builtin.json 的算子集合一致;下面的断言就是防"加了 json 忘了加这里"。
BUILTIN_NODES = [ConvNode, ConvInt8Node, PoolNode, ElemNode, MatrixNode, DepthwiseNode,
                 ConvDWNode, MxNode]
assert {getattr(c, "op_key", None) for c in BUILTIN_NODES} == set(_BUILTIN_NODE_MAP), (
    "BUILTIN_NODES 与 ops_builtin.json 不一致,漏注册的算子会在画布上被静默丢掉: "
    + str(set(_BUILTIN_NODE_MAP) - {getattr(c, "op_key", None) for c in BUILTIN_NODES}))


def load_custom_nodes():
    """读 custom_ops.json,返回动态生成的节点类列表(失败/空 → [])。"""
    try:
        import custom_ops
    except Exception:
        return []
    out = []
    for key, spec in custom_ops.loaded_specs().items():
        try:
            out.append(_make_custom_node(key, spec))
        except Exception as e:
            #   自定义算子的描述有问题:它不会出现在「添加 IP」里,要报出来,不然用户只看到菜单里少一项。
            from acc_common import report_problem
            report_problem(T("自定义算子「%s」没有装上(不会出现在「添加 IP」里)") % key, e)
    return out
