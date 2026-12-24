#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""axi_iface —— 从 Verilog 模块端口【自动推断 AXI/AXI-Lite 接口】(GUI→RTL 自由原理图捕获的地基)。

背景:各叶子 IP 的 AXI 端口命名是"动物园"(s_/m_、in0_/out_、inport0_/outport_、大写向量 S_/M_)。
自由布线 netlister 要把"一根 GUI 连线"展开成"一束 AXI 信号连接",必须先知道每个模块端口
【属于哪个接口、是主是从、每个通道信号叫什么真名】。本模块按【前缀分组 + AXI 通道信号识别】自动推断,
省去手写上百个信号映射。

infer_interfaces(module_text) → {iface_key: Interface}
  Interface: role(master/slave)、proto(axi4/axi4lite)、vectored(bool,xbar 向量束)、
             dw_expr(数据位宽表达式)、sigs{canonical: (actual_port, dir, width)}、prefix、extra_ports。
"""
import re, sys, os
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import inline_soc as I

# AXI 各通道的规范信号名(小写)。AXI4-Lite = 去掉 id/len/size/burst/lock/cache/qos/region/last。
_AW = ["awid","awaddr","awlen","awsize","awburst","awlock","awcache","awprot","awqos","awregion","awvalid","awready"]
_W  = ["wid","wdata","wstrb","wlast","wvalid","wready"]
_B  = ["bid","bresp","bvalid","bready"]
_AR = ["arid","araddr","arlen","arsize","arburst","arlock","arcache","arprot","arqos","arregion","arvalid","arready"]
_R  = ["rid","rdata","rresp","rlast","rvalid","rready"]
AXI_SIGS = _AW + _W + _B + _AR + _R
# 长名优先匹配(awvalid 先于 aw…),避免 araddr 被 ar 之类误截(这里无短名,纯保险)。
_AXI_SORTED = sorted(set(AXI_SIGS), key=len, reverse=True)
_LITE_ONLY_MISSING = set(["awid","awlen","awsize","awburst","awlock","awcache","awqos","awregion",
                          "wid","wlast","bid","arid","arlen","arsize","arburst","arlock","arcache",
                          "arqos","arregion","rid","rlast"])
# 主端信号方向(master 视角):这些信号 master 驱动(output);其余(ready/resp/rdata/bid/rid…)master 接收。
_MASTER_DRIVES = set(_AW[:-1] + _W[:-1] + ["bready"] + _AR[:-1] + ["rready"]) - set(["awready","wready","arready"])
# 精确:master 输出 = 所有 *valid/*addr/*data(写)/*strb/*len.. + bready + rready;master 输入 = *ready/b*/r*(读数据)
_MASTER_OUT = set(_AW) - {"awready"} | (set(_W) - {"wready"}) | {"bready"} | (set(_AR) - {"arready"}) | {"rready"}


class Interface:
    __slots__ = ("key", "prefix", "role", "proto", "vectored", "dw_expr", "sigs")
    def __init__(self, key, prefix):
        self.key = key; self.prefix = prefix
        self.role = None; self.proto = "axi4"; self.vectored = False
        self.dw_expr = None; self.sigs = {}   # canonical -> (actual_port, dir, width)
    def __repr__(self):
        return "<Iface %s %s %s dw=%s %dsig%s>" % (
            self.key, self.role, self.proto, self.dw_expr, len(self.sigs),
            " VEC" if self.vectored else "")


def _canon(name):
    """从端口名提取(canonical_axi_signal, prefix)。非 AXI 信号返回 (None, None)。"""
    low = name.lower()
    for sig in _AXI_SORTED:
        i = low.find(sig)
        if i < 0:
            continue
        # 边界:sig 前后不能再接字母(否则是更长单词的一部分)
        before_ok = (i == 0) or (not low[i-1].isalpha())
        j = i + len(sig)
        after_ok = (j == len(low)) or (not low[j].isalpha())
        if before_ok and after_ok:
            return sig, name[:i]      # prefix 保留原大小写(拼真名用)
    return None, None


def infer_interfaces(module_text):
    """解析模块端口,按前缀分组推断 AXI 接口。返回 {iface_key: Interface} + 剩余非 AXI 端口列表。"""
    _, port_text, _ = I.split_module(module_text)
    ports = I.parse_ports(port_text)          # [(name, dir, width), ...]
    groups = {}                               # prefix -> Interface
    extra = []                                # 非 AXI 端口(clk/rst/csr/mem/misc)
    for name, direction, width in ports:
        sig, pfx = _canon(name)
        if sig is None:
            extra.append((name, direction, width)); continue
        key = pfx if pfx else "(anon)"
        iface = groups.get(key)
        if iface is None:
            iface = groups[key] = Interface(key, pfx)
        iface.sigs[sig] = (name, direction, width)
    # 推断每个接口的 role / proto / dw / vectored
    for iface in groups.values():
        # role:看 awvalid(或任一 master-out 信号)的方向。awvalid 是 input → 本模块是 slave。
        probe = iface.sigs.get("awvalid") or iface.sigs.get("arvalid") or iface.sigs.get("wvalid")
        if probe:
            _, d, _ = probe
            iface.role = "slave" if d == "input" else "master"
        else:
            # 只有读或只有写通道时用 rvalid/bvalid 反推(它们方向与 master-out 相反)
            rp = iface.sigs.get("rvalid") or iface.sigs.get("bvalid")
            if rp:
                _, d, _ = rp
                iface.role = "master" if d == "input" else "slave"
        # proto:缺 id/len/burst 等 → AXI-Lite
        present = set(iface.sigs)
        iface.proto = "axi4lite" if not (present & set(["awlen","arlen","awburst","arburst","awid","arid"])) else "axi4"
        # dw:数据信号宽度表达式(wdata / rdata)
        for s in ("wdata", "rdata"):
            if s in iface.sigs:
                w = iface.sigs[s][2]
                if w: iface.dw_expr = w; break
        # vectored:大写向量束(xbar,宽度含 N_MST/N_SLV 或 * 号)→ 多端束,单独标记
        if iface.dw_expr and re.search(r'N_MST|N_SLV|\bN\b|\*', iface.dw_expr):
            iface.vectored = True
    return groups, extra


# ---- 自检:在关键叶子模块上跑,看推断对不对 ----
if __name__ == "__main__":
    try:
        sys.stdout.reconfigure(encoding="utf-8")
    except Exception:
        pass
    ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
    def MOD(relpath, name):
        txt = open(os.path.join(ROOT, relpath), encoding="utf-8", errors="ignore").read()
        return I.get_module(I.strip_comments(txt), name)
    tests = [
        ("src/operator/common/axi/axi_width_resizer.v", "axi_width_resizer"),
        ("src/soc/axi_arb_wide.v", "axi_arb_wide"),
        ("src/soc/axi4_arb.v", "axi4_arb"),
        ("src/operator/common/axi/axi_xbar_Nto1.v", "axi_xbar_Nto1"),
    ]
    for rel, name in tests:
        try:
            m = MOD(rel, name)
            ifaces, extra = infer_interfaces(m)
            print(f"\n=== {name} ===  接口 {len(ifaces)} 个 · 非AXI端口 {len(extra)} 个")
            for k, ifc in sorted(ifaces.items()):
                chans = sorted(set(s[:2] for s in ifc.sigs))
                print(f"  [{ifc.role or '?':6s}] prefix='{ifc.prefix}'  {ifc.proto}  dw={ifc.dw_expr}"
                      f"{'  VECTORED' if ifc.vectored else ''}  通道={chans}  信号数={len(ifc.sigs)}")
        except Exception as e:
            print(f"\n=== {name} === 失败: {type(e).__name__}: {e}")
