#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""node_rtl_bind —— GUI 节点 ↔ RTL 叶子模块 + 接口 的绑定表,和 图→设计描述 的读取器。

自由原理图捕获 GUI→RTL 的"绑定层":每个节点类声明它对应的 RTL module、每个 in/out 口(按索引)
绑到该 module 的哪个 axi_iface 接口(前缀)。graph_to_design 读 NodeGraphQt 图(节点+连线)→
netlist_emit 能吃的 design 描述。算子模块名随节点(op 的 rtl_module),先覆盖基础设施+算子。
"""
import os, sys
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
#   CSR 窗口分配与生成器 / 导出同一份(gen_acc_top.assign_ctrl_windows / fixed_ctrl_ports):
#   自由网表里控制 crossbar 的第 w 片 = 窗口 w,和生成的顶层、固件的 acc_addr_map.h 一致。
sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "src", "operator", "top"))
from gen_acc_top import assign_ctrl_windows, fixed_ctrl_ports  # noqa: E402

# {NodeClassName: {"module": str|None(算子取节点), "in": [iface_per_input_idx], "out": [iface_per_output_idx],
#                  "params": {P: node_prop_or_const}, "boundary": "port_prefix"(仅边界端口节点)}}
# op_key → RTL 模块名(与 gen_acc_top OP_LIBRARY 一致;CNN INT8 走 _pc 变体)
#   这张表必须盖住 gui/ops_builtin.json 里的每个算子。缺一个的后果不是崩,而是**静默跳过**:
#     画布上摆了它,发出来的网表里就是没有它。新增算子时要补这里
#     (scripts/check_gui_smoke.py 核对"画布上每个已注册算子都得发射出实例")。
#   elem / matrix 是算子组(elem_group / matrix_group):一个实例、每个成员一个 CSR 从口
#   (<成员>_S_AXI_*),各占 gui/ops_builtin.json gen.ctrl_ports 里写死的窗口。
OP_MODULE = {"conv": "conv_shell", "convint8": "conv_shell", "elem": "elem_group",
             "matrix": "matrix_group", "pool": "pool_shell",
             "depthwise": "dw_shell", "convdw": "convdw_shell", "mx": "mx_shell"}


def _load_fixed_params():
    """算子 key → 例化时照抄的固定参数(gui/ops_builtin.json 的 gen.fixed_params)。
    conv(FP16×INT4)和 convint8 是同一个壳 conv_shell 的两档,只靠 PREC 区分。"""
    import json
    p = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "ops_builtin.json")
    try:
        with open(p, encoding="utf-8") as f:
            data = json.load(f)
    except Exception:
        return {}
    return {k: dict(v.get("gen", {}).get("fixed_params") or {})
            for k, v in data.items() if not k.startswith("__") and isinstance(v, dict)}


OP_FIXED_PARAMS = _load_fixed_params()

BIND = {
    # ---- DRAM 尾链(已验证)----  inst=规范 RTL 实例名(唯一件);重复件(算子/resizer)自动加序号。
    "CpuUpsizerNode": {"module": "axi_width_resizer", "inst": "u_cpu_upsizer", "in": ["s_"], "out": ["m_"],
                        "params": {"S_DW": "32", "M_DW": "@dram_dw"}},
    "DmaWideNode":    {"module": "axi_width_resizer", "inst": "u_dma_wide", "in": ["s_"], "out": ["m_"],
                        "params": {"S_DW": "128", "M_DW": "@dram_dw"}},
    "RdSplitNode":    {"module": "axi_rd_4kb_split", "inst": "u_acc_rd_split", "in": ["s_"], "out": ["m_"],
                        "params": {"DW": "@dram_dw", "IDW": "4"}},
    "WideArbNode":    {"module": "axi_arb_wide", "inst": "u_dram_arb", "in": ["in0_", "in1_"], "out": ["out_"],
                        "params": {"ID_WIDTH": "4", "DATA_WIDTH": "@dram_dw"}},
    "SocArbNode":     {"module": "axi4_arb", "inst": "u_arb", "in": ["inport0_", "inport1_", "inport2_"],
                        "out": ["outport_"], "params": {}},
    # ---- 边界端口节点 ----
    "DramNode":       {"module": None, "inst": "u_dram", "boundary": "mem_", "in": ["out_ext"], "out": []},
    # ---- 加速器数据通路:向量束 xbar / 算子 / resizer ----
    #   xbar 向量端:in_vec/out_vec=向量接口 key;每个 GUI 口索引 = 该向量束的一片;N 由连边数自动定。
    "CtrlXbarNode":   {"module": "common_axi_lite_xbar_1ton", "inst": "u_ctrl_xbar", "in": ["S_"], "out_vec": "M_",
                        "params": {"N_SLV": "@fanout", "SEL_LO": "18"}},   # SEL_W 由 N_SLV 推(同 aivado_acc_flat.v)
    "DataXbarNode":   {"module": "axi_xbar_Nto1", "inst": "u_data_xbar", "in_vec": "S_", "out": ["M_"],
                        "params": {"N_MST": "@fanin", "ID_WIDTH": "4", "DATA_WIDTH": "128", "SEL_W": "3"}},
    "AxiResizerNode": {"module": "axi_width_resizer", "inst": "u_rsz", "in": ["s_"], "out": ["m_"],
                        "params": {"S_DW": "@s_dw", "M_DW": "128"}},
    "WrapperResizerNode": {"module": "axi_width_resizer", "inst": "u_rsz_out", "in": ["s_"], "out": ["m_"],
                            "params": {"S_DW": "@s_dw", "M_DW": "128"}},
    "AccSramNode":    {"module": "acc_sram256_mmio_ctrl_8mem", "inst": "u_acc_mmio", "in": ["S_AXI_"],
                        "out": [], "params": {}},
}



def _T(text):
    """DRC 说明跟界面语言走(GUI 里);脚本里单独用这个文件、没有 i18n 模块时原样返回中文。"""
    try:
        from i18n import T
        return T(text)
    except Exception:
        return text   # 没有 GUI 的 i18n 模块(命令行脚本里用):保留原文

def ctrl_slaves(key):
    """算子单元的全部 CSR 从口:[(接口前缀, 固定窗口号或 None)]。
    单窗口算子只有 S_AXI_(窗口由 assign_ctrl_windows 分);算子组 / 融合壳每个成员一个口,窗口写死。"""
    fixed = fixed_ctrl_ports(key)
    if fixed:
        return [(prefix + "S_AXI_", w) for _name, prefix, w in fixed]
    return [("S_AXI_", None)]


def _op_bind(node):
    """算子节点(有 op_key)→ 动态绑定:module 由 op_key 定,CSR 从口 + M_AXI_(DMA 主口)。
    GUI 节点只有一个控制入口;算子组的其余成员口在 graph_to_design 里按窗口接到控制 crossbar 的对应片。"""
    k = getattr(node, "op_key", "")
    mod = OP_MODULE.get(k)
    if not mod:
        return None
    slaves = ctrl_slaves(k)
    # 同一个壳例化成不同档时(conv_shell 的 PREC),参数照抄注册表 gen.fixed_params
    return {"module": mod, "inst": "u_" + k, "in": [slaves[0][0]], "out": ["M_AXI_"],
            "params": dict(OP_FIXED_PARAMS.get(k, {})), "ctrl_slaves": slaves}


def _op_windows(nodes):
    """画布上各算子单元的控制窗口 {op_key: 第一个窗口}:与生成器 / 导出同一个分配器
    (按 GUI 创建顺序 _aiv_seq 排,节点上显式选的 csr_win 优先)。非法分配 → ValueError。"""
    ops = [n for n in nodes if getattr(n, "op_key", "") in OP_MODULE]
    ops.sort(key=lambda n: getattr(n, "_aiv_seq", 0))
    keys, explicit = [], {}
    for n in ops:
        k = n.op_key
        if k not in keys:
            keys.append(k)
        fn = getattr(n, "csr_win_choice", None)
        v = fn() if callable(fn) else None
        if v is not None:
            explicit[k] = v
    return assign_ctrl_windows(keys, explicit)


def bind_of(node):
    """取节点绑定(优先算子动态绑定,否则 BIND 表)。"""
    if getattr(node, "op_key", ""):
        return _op_bind(node)
    return BIND.get(type(node).__name__)


# 未绑定的【固定基座】源节点(RiscvSoc CPU 基座):它不作自由块(内部有 boot/xip 访存回环,折进去会
#   破坏综合等价——实测 DSP 1097→301),而是作【边界】:它驱动数据通路的从口 → 发射成顶层【边界输入端口】
#   (像真 IP 块的 slave 口,由 PS/CPU 基座来驱动)。每个输出口 → 一个端口前缀。全 32b。
UNBOUND_SRC_PORTS = {
    "RiscvSocNode": ["cfg_", "cpui_", "cpud_", "dbg_", "srammmio_"],   # config/取指/访存/JTAG/SRAM-MMIO
}


def dram_dw_of(node, default=256):
    for meth in ("dram_dw", "m_dw"):
        if hasattr(node, meth):
            try: return int(getattr(node, meth)())
            except Exception: pass
    try: return int(node.get_property("dram_dw"))
    except Exception: return default


TAIL_CLASSES = {"DmaWideNode", "CpuUpsizerNode", "RdSplitNode", "WideArbNode", "SocArbNode", "DramNode"}


def _src_iface(b, oidx):
    """节点出口 oidx → (iface_key, slice)。向量出口(ctrl xbar M_)→ slice=oidx。"""
    if b.get("out_vec"):
        return b["out_vec"], oidx
    outs = b.get("out", [])
    return (outs[oidx] if oidx < len(outs) else None), None


def _dst_iface(b, iidx):
    """节点入口 iidx → (iface_key, slice)。向量入口(data xbar S_)→ slice=iidx。"""
    if b.get("in_vec"):
        return b["in_vec"], iidx
    ins = b.get("in", [])
    return (ins[iidx] if iidx < len(ins) else None), None


def graph_to_design(nodes, edges_fn, name="acc_freeform", default_dw=256, bus_dw=128):
    """nodes: NodeGraphQt 节点列表。edges_fn(node)->[(out_idx, dst_node, in_idx)] 该节点的出边。
    覆盖全加速器数据通路:算子(op_key)、向量 xbar(ctrl 1→N / data N→1,自动定 N 和片号)、
    resizer、尾链。返回 (design, skipped)。"""
    design = {"name": name, "params": [("DRAM_DW", str(default_dw)), ("BUS_DW", str(bus_dw))],
              "instances": [], "edges": [], "boundary": []}
    skipped = []; _used = {}; inst_of = {}
    node_bind = {}
    for n in nodes:
        b = bind_of(n)
        if b and b.get("module"):
            node_bind[id(n)] = b

    def instname(n, b):
        base = b.get("inst", "u_" + type(n).__name__.lower())
        c = _used.get(base, 0); _used[base] = c + 1
        return base if c == 0 else "%s_%d" % (base, c)

    # 控制 crossbar 的片号 = 窗口号(不是 GUI 出口序号):算子单元按 assign_ctrl_windows 分到的窗口,
    #   算子组的每个成员接自己写死的窗口。win_of 只对 op_key 节点有意义。
    win_of = _op_windows(nodes)

    def ctrl_slices(dst):
        """控制 crossbar → 算子节点 dst 的那根 GUI 连线,展开成 [(dst 的 CSR 接口, 片号=窗口)]。"""
        db = node_bind.get(id(dst)) or {}
        slaves = db.get("ctrl_slaves")
        k = getattr(dst, "op_key", "")
        if not slaves or k not in win_of:
            return None
        return [(pfx, w if w is not None else win_of[k]) for pfx, w in slaves]

    # 向量 xbar 的 N:out_vec→出边数(N_SLV;控制 crossbar = 最大窗口号 + 1);in_vec→入边数(N_MST)
    fan = {}
    for n in nodes:
        b = node_bind.get(id(n))
        if not b: continue
        if b.get("out_vec"):
            sl = [w for (_o, dst, _i) in edges_fn(n) for (_p, w) in (ctrl_slices(dst) or [])]
            fan[id(n)] = (max(sl) + 1) if sl else sum(1 for _ in edges_fn(n))
        if b.get("in_vec"):
            fan[id(n)] = sum(1 for m in nodes if id(m) in node_bind
                             for (oi, dst, ii) in edges_fn(m) if dst is n)

    def rparams(n, pspec, N):
        out = {}
        for k, v in (pspec or {}).items():
            if v == "@fanout" or v == "@fanin":
                out[k] = str(max(1, N or 1))
            elif isinstance(v, str) and v.startswith("@"):
                prop = v[1:]
                try: out[k] = str(int(n.get_property(prop)))
                except Exception:
                    out[k] = str(dram_dw_of(n)) if prop == "dram_dw" else (str(bus_dw) if prop == "s_dw" else v)
            else:
                out[k] = v
        return out

    for n in nodes:
        b = node_bind.get(id(n))
        if not b: continue
        ins = instname(n, b); inst_of[id(n)] = ins
        design["instances"].append({"inst": ins, "module": b["module"],
                                     "params": rparams(n, b.get("params"), fan.get(id(n))), "ports": {}})

    def edge_dw(a, c):
        # 触及尾链(dma/upsizer/rdsplit/widearb)的边=dram_dw;其余数据通路=bus_dw
        if type(a).__name__ in TAIL_CLASSES or type(c).__name__ in TAIL_CLASSES:
            return dram_dw_of(a, default_dw)
        return bus_dw

    for n in nodes:
        b = node_bind.get(id(n))
        if not b: continue
        for (oidx, dst, iidx) in edges_fn(n):
            src_ifc, s_sl = _src_iface(b, oidx)
            db = bind_of(dst)
            if db and db.get("boundary"):
                design["boundary"].append({"port_prefix": db["boundary"], "inst": inst_of[id(n)],
                                           "key": src_ifc, "DW": edge_dw(n, dst), "IDW": 4})
                continue
            if id(dst) not in node_bind:
                skipped.append((type(n).__name__, type(dst).__name__, "目标未绑定")); continue
            dst_ifc, d_sl = _dst_iface(db, iidx)
            if not src_ifc or not dst_ifc:
                skipped.append((type(n).__name__, type(dst).__name__, "口未绑定")); continue
            cs = ctrl_slices(dst) if b.get("out_vec") and iidx == 0 else None
            if cs:
                #   控制 crossbar → 算子:每个 CSR 从口接 crossbar 的「窗口号」那一片
                for pfx, w in cs:
                    design["edges"].append((inst_of[id(n)], src_ifc, inst_of[id(dst)], pfx,
                                            edge_dw(n, dst), 4, w, None))
                continue
            design["edges"].append((inst_of[id(n)], src_ifc, inst_of[id(dst)], dst_ifc,
                                    edge_dw(n, dst), 4, s_sl, d_sl))

    # 未绑定基座(RiscvSoc)→ 绑定目标:目标那个从接口 = 顶层【边界输入端口】(CPU 基座来驱动),
    #   而不是悬空/tie。这样发射的数据通路模块=干净可复用块,CPU-facing 从口全引出成命名边界口。
    for n in nodes:
        if id(n) in node_bind:
            continue
        labels = UNBOUND_SRC_PORTS.get(type(n).__name__)
        if not labels:
            continue
        for (oidx, dst, iidx) in edges_fn(n):
            if id(dst) not in node_bind:
                continue
            db = bind_of(dst); dst_ifc, d_sl = _dst_iface(db, iidx)
            if not dst_ifc or db.get("in_vec"):     # 向量目标暂不引边界(数据通路 CPU 侧都非向量)
                continue
            pfx = labels[oidx] if oidx < len(labels) else "ext%d_" % oidx
            design["boundary"].append({"port_prefix": pfx, "inst": inst_of[id(dst)],
                                       "key": dst_ifc, "DW": 32, "IDW": 4})
    # 控制 crossbar 上没有算子的窗口(片):生成器在那里补 common_axi_lite_stub,自由网表不补 —— 交给 DRC 报出来
    for n in nodes:
        b = node_bind.get(id(n))
        if b and b.get("out_vec") and id(n) in fan:
            used = {e[6] for e in design["edges"] if e[0] == inst_of[id(n)]}
            design.setdefault("ctrl_gaps", {})[inst_of[id(n)]] = sorted(set(range(fan[id(n)])) - used)
    return design, skipped


def drc(design, ipx):
    """设计规则检查:每个实例的 AXI 接口是否连接(master 未连=悬空输出;slave 未连=tie 0/无配置)、
    向量束片数是否与 xbar N 参数一致。返回 [(级别, 消息)]。"""
    import netlist_emit as NE  # 复用接口查询
    warns = []
    used = set()   # (inst, iface_key)
    for e in design["edges"]:
        used.add((e[0], e[1])); used.add((e[2], e[3]))
    for b in design.get("boundary", []):
        used.add((b["inst"], b["key"]))
    for ins in design["instances"]:
        try:
            ifaces, _ = ipx.get(ins["module"])
        except Exception as ex:
            warns.append(("ERROR", _T("%s(%s):接口推断失败 %s") % (ins["inst"], ins["module"], ex))); continue
        for k, ifc in ifaces.items():
            if ifc.role not in ("master", "slave"):
                continue
            if (ins["inst"], k) not in used:
                lvl = "WARN" if ifc.role == "slave" else "WARN"
                warns.append((lvl, _T("%s.%s(%s %s)未连接 → %s") % (
                    ins["inst"], k, ifc.role, ifc.proto,
                    _T("tie 0/无配置") if ifc.role == "slave" else _T("悬空输出"))))
    for inst, gaps in sorted(design.get("ctrl_gaps", {}).items()):
        if gaps:
            warns.append(("WARN", _T("%s:窗口 %s 没有算子,自由网表不补应答桩(CPU 访问这些窗口会等不到响应;"
                                     "「导出工程」生成的顶层会补)") % (inst, ",".join(str(w) for w in gaps))))
    return warns


def graph_to_rtl(nodes, edges_fn, ipx, name="acc_freeform", default_dw=256, bus_dw=128):
    """一站式:图 → 设计描述 → DRC → 结构 RTL。返回 (rtl, design, skipped, drc_warns)。"""
    import netlist_emit as NE
    design, skipped = graph_to_design(nodes, edges_fn, name=name, default_dw=default_dw, bus_dw=bus_dw)
    warns = drc(design, ipx)
    rtl = NE.emit(design, ipx)
    return rtl, design, skipped, warns


# 加速器数据通路 + 尾链涉及的叶子 IP → 源码相对路径(emit/DRC 用)。算子按 op_key 补。
CORE_MOD_FILES = {
    "axi_width_resizer": "src/operator/common/axi/axi_width_resizer.v",
    "axi_arb_wide": "src/soc/axi_arb_wide.v",
    "axi_rd_4kb_split": "src/soc/axi_rd_4kb_split.v",
    "axi4_arb": "src/soc/axi4_arb.v",
    "common_axi_lite_xbar_1ton": "src/operator/common/axi/common_axi_lite_xbar_1ton.v",
    "axi_xbar_Nto1": "src/operator/common/axi/axi_xbar_Nto1.v",
    "acc_sram256_mmio_ctrl_8mem": "src/operator/top/sysmemctrl.sv",
    #   下面几条路径错了的话发射时直接 FileNotFoundError(GUI 默认画布就含 conv/elem/matrix)。
    "conv_shell": "src/operator/ops/conv/conv_shell.v",     # conv(FP16×INT4)和 convint8 两档共用,PREC 选档
    "pool_shell": "src/operator/ops/pool/pool_shell.v",
    "matrix_group": "src/operator/group/matrix/matrix_group.v",
    "elem_group": "src/operator/group/elem/elem_group.v",
    "dw_shell": "src/operator/ops/dw/dw_shell.v",
    "convdw_shell": "src/operator/ops/convdw/convdw_shell.v",
    "mx_shell": "src/operator/ops/mx/mx_shell.v",
}


def default_edges_fn(node):
    """NodeGraphQt 出边读取器:node → [(out_idx, dst_node, in_idx)]。"""
    res = []
    for oi, op in enumerate(node.output_ports()):
        for cp in op.connected_ports():
            dst = cp.node()
            try: ii = dst.input_ports().index(cp)
            except Exception: ii = 0
            res.append((oi, dst, ii))
    return res
