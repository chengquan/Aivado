#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""netlist_emit —— GUI 图 → 结构化 RTL 网表(自由原理图捕获 GUI→RTL 的发射器)。

输入 = 设计描述(节点=实例、边=连线、边界端口),不是固定模板:
  - 每个节点 → 一个叶子 IP 实例(module + 参数 + 每个 GUI 口绑定到 axi_iface 推断的接口)。
  - 每条边(master 口 → slave 口)→ 展开成一束 AXI 信号连接(用规范 AXI 位宽,按边的 DW/IDW)。
  - clk/rst 自动接;边界端口(DRAM 的 mem_* 等)→ 顶层模块端口。
配 axi_iface(接口推断)+ inline_soc(模块解析)。产物可综合,层次 = 图(节点↔实例 1:1)。

这是"真·自由布线":连什么就生成什么(不是选算子+套模板)。先在 DRAM 尾链(5 个真 IP,命名动物园)
上端到端验证 elaborate 通过,再逐迭代扩到 xbar 向量束 / 算子 / RiscvSoc / 全图 + DRC。
"""
import re, os, sys
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import inline_soc as I
import axi_iface as AX

# 规范 AXI 信号位宽规则(用 DW=数据宽、IDW=id 宽、AW=地址宽 表达)。避免解析各模块五花八门的宽度表达式。
def axi_widths(DW, IDW=4, AW=32):
    return {
        "awid": IDW, "awaddr": AW, "awlen": 8, "awsize": 3, "awburst": 2, "awlock": 1,
        "awcache": 4, "awprot": 3, "awqos": 4, "awregion": 4, "awvalid": 1, "awready": 1,
        "wid": IDW, "wdata": DW, "wstrb": DW // 8, "wlast": 1, "wvalid": 1, "wready": 1,
        "bid": IDW, "bresp": 2, "bvalid": 1, "bready": 1,
        "arid": IDW, "araddr": AW, "arlen": 8, "arsize": 3, "arburst": 2, "arlock": 1,
        "arcache": 4, "arprot": 3, "arqos": 4, "arregion": 4, "arvalid": 1, "arready": 1,
        "rid": IDW, "rdata": DW, "rresp": 2, "rlast": 1, "rvalid": 1, "rready": 1,
    }


class IPIndex:
    """缓存每个叶子模块的接口推断结果(module → (ifaces, extra_ports))。"""
    def __init__(self, src_root, mod_files):
        self.src_root = src_root
        self.mod_files = mod_files          # {module: relpath}
        self._cache = {}
    def get(self, module):
        if module not in self._cache:
            rel = self.mod_files[module]
            txt = open(os.path.join(self.src_root, rel), encoding="utf-8", errors="ignore").read()
            m = I.get_module(I.strip_comments(txt), module)
            self._cache[module] = AX.infer_interfaces(m)
        return self._cache[module]
    def iface(self, module, key):
        ifaces, _ = self.get(module)
        return ifaces[key]
    def extras(self, module):
        return self.get(module)[1]


def _wname(w):
    return "" if not w else " [%s]" % w


def emit(design, ipx):
    """design = {
        name, params:[(pname,default)], param_defs:{DW,IDW,AW 用于位宽解析},
        instances:[{inst, module, params:{P:V}, ports:{gui_key: iface_key}}],
        edges:[(src_inst, src_key, dst_inst, dst_key, DW, IDW)],   # src=master 侧, dst=slave 侧
        boundary:[{port_prefix, inst, key, DW, IDW}],              # 某实例的接口引到【顶层端口】(如 DRAM mem_*)
        clk:'clk_i', rst:'rst_i',
     }
    返回结构化 Verilog 文本(module design.name … endmodule)。"""
    clk = design.get("clk", "clk_i"); rst = design.get("rst", "rst_i")
    lines_wire = []; lines_inst = []
    # inst -> {actual_port_name: net_name}  连接表
    conn = {ins["inst"]: {} for ins in design["instances"]}
    inst_mod = {ins["inst"]: ins["module"] for ins in design["instances"]}

    def bind(inst, iface_key, sig):
        """实例某接口的规范信号 → 该实例的真实端口名(None=该接口无此信号)。"""
        ifc = ipx.iface(inst_mod[inst], iface_key)
        s = ifc.sigs.get(sig)
        return s[0] if s else None

    # ---- 向量束端口:xbar 的 S_/M_ 是 N 片拼接总线。为每个(inst,iface)向量端口建一根宽 bundle 线,
    #      端口连整束,对端(每片)连 bundle 的 bit-slice。先统计每个向量端口的片数 N。----
    vec_ports = {}   # (inst, iface_key) -> {"N":片数, "DW":.., "IDW":.., "bundles":{sig: netname}}
    def vkey(inst, key):
        ifc = ipx.iface(inst_mod[inst], key)
        return (inst, key) if ifc.vectored else None
    for (si, sk, di, dk, DW, IDW, *rest) in [e + (None, None)[len(e)-6:] if len(e) < 8 else e for e in design["edges"]]:
        for inst, key, DWv in ((si, sk, DW), (di, dk, DW)):
            vk = vkey(inst, key)
            if vk and vk not in vec_ports:
                vec_ports[vk] = {"N": 0, "DW": DWv, "IDW": IDW, "bundles": {}}
    # 片数 N = 连到该向量端口的边数(用显式 slice 的最大值+1 兜底)
    for (si, sk, di, dk, DW, IDW, *rest) in [tuple(e) + (None, None) for e in design["edges"]]:
        ss, ds = (rest + [None, None])[:2]
        for inst, key, sl in ((si, sk, ss), (di, dk, ds)):
            vk = vkey(inst, key)
            if vk:
                vec_ports[vk]["N"] = max(vec_ports[vk]["N"], (sl if sl is not None else 0) + 1)
    # 建向量端口 bundle 宽线 + 把 xbar 实例端口连整束
    for (inst, key), info in vec_ports.items():
        ifc = ipx.iface(inst_mod[inst], key); wr = axi_widths(info["DW"], info["IDW"]); N = max(1, info["N"])
        for sig, (actual, d, _w) in ifc.sigs.items():
            w = wr.get(sig, 1); tot = w * N
            net = "vb_%s_%s_%s" % (inst, key.strip("_"), sig)
            lines_wire.append("wire [%d:0] %s;   // 向量束 x%d" % (tot - 1, net, N))
            info["bundles"][sig] = (net, w)
            conn[inst][actual] = net

    def endpoint_net(inst, key, sig, slice_idx, base_net):
        """端点连接名:向量端口→bundle 的 bit-slice;普通端口→整根线。"""
        vk = (inst, key)
        if vk in vec_ports and sig in vec_ports[vk]["bundles"]:
            net, w = vec_ports[vk]["bundles"][sig]
            i = slice_idx or 0
            return "%s[%d +: %d]" % (net, i * w, w) if w > 1 else "%s[%d]" % (net, i)
        return base_net

    # ---- 边:一束 AXI 信号连接(支持向量片)----
    #   两端普通:建一根线两端都连;一端向量:向量端已连整束,普通端直连该向量束的 bit-slice(=同一网)。
    assigns = []
    for ei, e in enumerate([tuple(x) + (None, None) for x in design["edges"]]):
        si, sk, di, dk, DW, IDW = e[:6]; ss, ds = e[6], e[7]
        sifc = ipx.iface(inst_mod[si], sk)      # master 侧
        difc = ipx.iface(inst_mod[di], dk)      # slave 侧
        common = sorted(set(sifc.sigs) & set(difc.sigs), key=lambda x: AX.AXI_SIGS.index(x) if x in AX.AXI_SIGS else 99)
        wr = axi_widths(DW, IDW)
        tag = "e%d_%s_%s" % (ei, si.split("__")[-1][-8:], di.split("__")[-1][-8:])
        s_vec = (si, sk) in vec_ports; d_vec = (di, dk) in vec_ports
        for sig in common:
            w = wr.get(sig, 1)
            if not s_vec and not d_vec:      # 两端普通
                net = "w_%s_%s" % (tag, sig)
                lines_wire.append("wire%s %s;" % (_wname("%d:0" % (w - 1) if w > 1 else ""), net))
                conn[si][bind(si, sk, sig)] = net
                conn[di][bind(di, dk, sig)] = net
            elif s_vec and not d_vec:        # src 向量:dst 普通端直连 src 束的 slice
                conn[di][bind(di, dk, sig)] = endpoint_net(si, sk, sig, ss, None)
            elif d_vec and not s_vec:        # dst 向量:src 普通端直连 dst 束的 slice
                conn[si][bind(si, sk, sig)] = endpoint_net(di, dk, sig, ds, None)
            else:                            # 两端都向量(罕见):slice→slice 用 assign 桥
                a = endpoint_net(si, sk, sig, ss, None); b = endpoint_net(di, dk, sig, ds, None)
                # 方向:master-out 信号 src→dst,其余 dst→src
                if sig in AX._MASTER_OUT: assigns.append("assign %s = %s;" % (b, a))
                else: assigns.append("assign %s = %s;" % (a, b))

    # ---- 边界端口:实例接口 → 顶层模块端口(mem_* 等)----
    top_ports = [(clk, "input", ""), (rst, "input", "")]
    for b in design.get("boundary", []):
        inst = b["inst"]; ifc = ipx.iface(inst_mod[inst], b["key"])
        DW = b["DW"]; IDW = b.get("IDW", 4); wr = axi_widths(DW, IDW)
        pfx = b["port_prefix"]
        for sig, (actual, d, _w) in ifc.sigs.items():
            w = wr.get(sig, 1)
            portname = "%s%s" % (pfx, sig)
            # 顶层端口方向 = 该实例端口方向(master 驱动=output 引出)
            top_ports.append((portname, d, ("%d:0" % (w - 1)) if w > 1 else ""))
            conn[inst][actual] = portname

    # ---- 实例发射(side-band 自动连接 + tie-off)----
    def is_clk(pn):
        l = pn.lower()
        return l in ("clk", "clk_i", "csb_clk", "clk_in", "aclk") or l.endswith("_clk") or l.startswith("clk")
    def is_rst_hi(pn):
        return pn.lower() in ("rst", "rst_i", "reset", "arst")
    def is_rst_lo(pn):
        l = pn.lower()
        return l in ("rst_n", "rst_ni", "resetn", "rst_n_i", "aresetn", "arst_n")
    need_rst_n = False
    for ins in design["instances"]:
        _, pt, _ = I.split_module(open_mod(ipx, ins["module"]))
        if any(is_rst_lo(p[0]) for p in I.parse_ports(pt)): need_rst_n = True

    for ins in design["instances"]:
        inst = ins["inst"]; mod = ins["module"]
        ptxt = ""
        if ins.get("params"):
            ptxt = " #(" + ", ".join(".%s(%s)" % (k, v) for k, v in ins["params"].items()) + ")"
        pins = []
        _, port_text, _ = I.split_module(open_mod(ipx, mod))
        for (pn, d, w) in I.parse_ports(port_text):
            net = conn[inst].get(pn)
            if net is not None:
                pins.append(".%s(%s)" % (pn, net))
            elif is_clk(pn):
                pins.append(".%s(%s)" % (pn, clk))
            elif is_rst_hi(pn):
                pins.append(".%s(%s)" % (pn, rst))
            elif is_rst_lo(pn):
                pins.append(".%s(%s)" % (pn, "rst_n_auto"))
            elif d == "input":
                pins.append(".%s('0)" % pn)     # 未连输入 → tie 0(-sv 无宽字面量,任意宽安全)
            else:
                pins.append(".%s()" % pn)        # 未连输出 → 悬空
        lines_inst.append("%s%s %s (\n    %s\n);" % (mod, ptxt, inst, ",\n    ".join(pins)))

    # ---- 顶层模块头 ----
    params = design.get("params", [])
    phdr = ""
    if params:
        phdr = "\n#(\n    " + ",\n    ".join("parameter %s = %s" % (p, v) for p, v in params) + "\n)"
    porthdr = ",\n    ".join("%s%s %s" % (d, _wname(w), n) for (n, d, w) in top_ports)
    out = []
    out.append("// %s.v —— 自由原理图捕获(GUI→RTL 结构网表,netlist_emit 生成,无 yosys)" % design["name"])
    out.append("module %s%s\n(\n    %s\n);" % (design["name"], phdr, porthdr))
    if need_rst_n:
        out.append("wire rst_n_auto = ~%s;   // 低有效复位自动派生" % rst)
    out.append("\n".join(lines_wire))
    if assigns:
        out.append("// 向量束 slice→slice 桥接")
        out.append("\n".join(assigns))
    out.append("")
    out.append("\n\n".join(lines_inst))
    out.append("endmodule")
    return "\n".join(out)


_MODTXT = {}
def open_mod(ipx, module):
    if module not in _MODTXT:
        rel = ipx.mod_files[module]
        txt = open(os.path.join(ipx.src_root, rel), encoding="utf-8", errors="ignore").read()
        _MODTXT[module] = I.get_module(I.strip_comments(txt), module)
    return _MODTXT[module]


# ---- 自检 demo:DRAM 尾链(4 个真 IP,命名动物园)从图描述发射结构网表 ----
#   已实测:emit 产物 read_verilog -sv + 3 叶子 IP → synth_design OK(elaborate+synth 通过)。
def demo_dram_tail(src_root="."):
    mod_files = {
        "axi_width_resizer": "src/operator/common/axi/axi_width_resizer.v",
        "axi_arb_wide": "src/soc/axi_arb_wide.v",
        "axi_rd_4kb_split": "src/soc/axi_rd_4kb_split.v",
    }
    ipx = IPIndex(src_root, mod_files)
    DW = 256
    design = {
        "name": "dram_tail_freeform", "params": [("DRAM_DW", "256")],
        "instances": [
            {"inst": "u_cpu_upsizer", "module": "axi_width_resizer",
             "params": {"S_DW": "32", "M_DW": "DRAM_DW"}, "ports": {"s": "s_", "m": "m_"}},
            {"inst": "u_dma_wide", "module": "axi_width_resizer",
             "params": {"S_DW": "128", "M_DW": "DRAM_DW"}, "ports": {"s": "s_", "m": "m_"}},
            {"inst": "u_acc_rd_split", "module": "axi_rd_4kb_split",
             "params": {"DW": "DRAM_DW", "IDW": "4"}, "ports": {"s": "s_", "m": "m_"}},
            {"inst": "u_dram_arb", "module": "axi_arb_wide",
             "params": {"ID_WIDTH": "4", "DATA_WIDTH": "DRAM_DW"},
             "ports": {"in0": "in0_", "in1": "in1_", "out": "out_"}},
        ],
        "edges": [
            ("u_cpu_upsizer", "m_", "u_dram_arb", "in0_", DW, 4),   # CPU 升宽 → 宽 arb in0
            ("u_dma_wide", "m_", "u_acc_rd_split", "s_", DW, 4),    # 加速器宽 DMA → 读 4KB 拆分器
            ("u_acc_rd_split", "m_", "u_dram_arb", "in1_", DW, 4),  # 拆分器 → 宽 arb in1
        ],
        "boundary": [
            {"port_prefix": "mem_", "inst": "u_dram_arb", "key": "out_", "DW": DW, "IDW": 4},
            {"port_prefix": "cpu_", "inst": "u_cpu_upsizer", "key": "s_", "DW": 32, "IDW": 4},
            {"port_prefix": "acc_", "inst": "u_dma_wide", "key": "s_", "DW": 128, "IDW": 4},
        ],
    }
    return emit(design, ipx)


if __name__ == "__main__":
    try:
        sys.stdout.reconfigure(encoding="utf-8")
    except Exception:
        pass
    root = sys.argv[1] if len(sys.argv) > 1 else os.path.dirname(
        os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
    rtl = demo_dram_tail(root)
    print(rtl)
