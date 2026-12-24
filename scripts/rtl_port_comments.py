#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""rtl_port_comments.py —— 给「名字本身就说明了用途」而没写行尾注释的端口补上标准注释:AXI / AXI-Lite 通道信号、时钟、复位。

    python scripts/rtl_port_comments.py stat  [路径…]    只统计:没有行尾注释的端口按名字归类各有多少
    python scripts/rtl_port_comments.py check [路径…]    报告会补哪些文件、各补几行,不写盘
    python scripts/rtl_port_comments.py apply [路径…]    写盘

不给路径 = src/operator 下全部 .v / .sv(生成器的两份镜像输出除外,它们的样子要改生成器)。

只碰这样的行:一行一个端口(input / output / inout 开头,允许前置逗号),行上还没有 `//`,名字去掉前缀和
`_i` / `_o` 后缀之后正好落在下面的表里。其余端口(需要读懂信号才能写注释的)不碰 —— 那些要人写。
补的注释与同一段端口里已有的行尾注释对齐;这一段都没有注释时,排在最长一行之后两格。

自检(apply 逐文件做,不过就不写):去掉所有 `//` 注释之后,文件与原文逐字节相同;行数不变。
"""
from __future__ import print_function
import io
import os
import re
import sys

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SKIP = ("aivado_acc_flat_fuse.v", "aivado_acc_flat_pc.v", "common_misc_wt_ecc40_dec.v", "common_misc_wt_ecc_fp16_dec.v")

AXI = {
    "AWID": "写地址通道:事务 ID", "AWADDR": "写地址通道:首拍地址", "AWLEN": "写地址通道:突发拍数 - 1",
    "AWSIZE": "写地址通道:每拍字节数(log2)", "AWBURST": "写地址通道:突发类型", "AWLOCK": "写地址通道:锁定类型",
    "AWCACHE": "写地址通道:缓存属性", "AWPROT": "写地址通道:保护属性", "AWQOS": "写地址通道:QoS",
    "AWREGION": "写地址通道:区域", "AWUSER": "写地址通道:用户边带", "AWVALID": "写地址通道:有效",
    "AWREADY": "写地址通道:就绪",
    "WID": "写数据通道:事务 ID", "WDATA": "写数据通道:数据", "WSTRB": "写数据通道:字节选通",
    "WLAST": "写数据通道:突发的最后一拍", "WUSER": "写数据通道:用户边带", "WVALID": "写数据通道:有效",
    "WREADY": "写数据通道:就绪",
    "BID": "写响应通道:事务 ID", "BRESP": "写响应通道:响应码", "BUSER": "写响应通道:用户边带",
    "BVALID": "写响应通道:有效", "BREADY": "写响应通道:就绪",
    "ARID": "读地址通道:事务 ID", "ARADDR": "读地址通道:首拍地址", "ARLEN": "读地址通道:突发拍数 - 1",
    "ARSIZE": "读地址通道:每拍字节数(log2)", "ARBURST": "读地址通道:突发类型", "ARLOCK": "读地址通道:锁定类型",
    "ARCACHE": "读地址通道:缓存属性", "ARPROT": "读地址通道:保护属性", "ARQOS": "读地址通道:QoS",
    "ARREGION": "读地址通道:区域", "ARUSER": "读地址通道:用户边带", "ARVALID": "读地址通道:有效",
    "ARREADY": "读地址通道:就绪",
    "RID": "读数据通道:事务 ID", "RDATA": "读数据通道:数据", "RRESP": "读数据通道:响应码",
    "RLAST": "读数据通道:突发的最后一拍", "RUSER": "读数据通道:用户边带", "RVALID": "读数据通道:有效",
    "RREADY": "读数据通道:就绪",
}
# 时钟 / 复位:只认极性从名字上看得出来的
CLKRST = {
    "clk": "时钟", "aclk": "时钟", "clk_i": "时钟", "csb_clk": "寄存器口(CSB)的时钟",
    "rst_n": "复位,低有效", "rstn": "复位,低有效", "aresetn": "复位,低有效", "rst_n_i": "复位,低有效",
    "csb_rst_n": "寄存器口(CSB)的复位,低有效", "csb_rstn": "寄存器口(CSB)的复位,低有效",
}
# MCIF(算子内部的存储器接口)请求 / 响应通道的握手线:名字以这些结尾
MCIF = [
    ("rd_req_vld", "MCIF 读请求:有效"), ("rd_req_rdy", "MCIF 读请求:就绪"),
    ("rd_resp_vld", "MCIF 读响应(数据):有效"), ("rd_resp_rdy", "MCIF 读响应(数据):就绪"),
    ("wr_req_vld", "MCIF 写请求(命令 / 数据):有效"), ("wr_req_rdy", "MCIF 写请求(命令 / 数据):就绪"),
    # 读口分「特征数据」和「权重」两路的算子(LN 等)
    ("rd_dat_req_vld", "MCIF 读请求(特征数据那一路):有效"), ("rd_dat_req_rdy", "MCIF 读请求(特征数据那一路):就绪"),
    ("rd_dat_resp_vld", "MCIF 读响应(特征数据那一路):有效"), ("rd_dat_resp_rdy", "MCIF 读响应(特征数据那一路):就绪"),
    ("rd_wt_req_vld", "MCIF 读请求(权重那一路):有效"), ("rd_wt_req_rdy", "MCIF 读请求(权重那一路):就绪"),
    ("rd_wt_resp_vld", "MCIF 读响应(权重那一路):有效"), ("rd_wt_resp_rdy", "MCIF 读响应(权重那一路):就绪"),
]
# 板级顶层的 DDR4 引脚(Xilinx MIG 的标准名,c0_ 前缀)
PINS = {
    "c0_sys_clk_p": "DDR4 参考时钟,差分正端(板上晶振)", "c0_sys_clk_n": "DDR4 参考时钟,差分负端",
    "c0_ddr4_adr": "DDR4 地址 / 命令复用线", "c0_ddr4_ba": "DDR4 bank 地址", "c0_ddr4_bg": "DDR4 bank group",
    "c0_ddr4_cke": "DDR4 时钟使能", "c0_ddr4_odt": "DDR4 片上端接使能", "c0_ddr4_cs_n": "DDR4 片选,低有效",
    "c0_ddr4_act_n": "DDR4 激活命令,低有效", "c0_ddr4_ck_t": "DDR4 时钟,差分正端", "c0_ddr4_ck_c": "DDR4 时钟,差分负端",
    "c0_ddr4_reset_n": "DDR4 复位,低有效", "c0_ddr4_dq": "DDR4 数据线", "c0_ddr4_dqs_t": "DDR4 数据选通,差分正端",
    "c0_ddr4_dqs_c": "DDR4 数据选通,差分负端", "c0_ddr4_dm_dbi_n": "DDR4 数据掩码 / 数据总线反相,低有效",
    # SoC 顶层的外设引脚(biRISC-V SoC 的命名)
    "reset_vector_i": "CPU 复位后取指的起始地址",
    "spi_clk_o": "SPI 时钟", "spi_mosi_o": "SPI 主出从入", "spi_miso_i": "SPI 主入从出", "spi_cs_o": "SPI 片选",
    "qspi_clk_o": "QSPI flash 时钟", "qspi_cs_o": "QSPI flash 片选",
    "gpio_input_i": "GPIO 输入", "gpio_output_o": "GPIO 输出", "gpio_output_enable_o": "GPIO 输出使能(1 = 驱动该位)",
    "jtag_tck_i": "JTAG 时钟", "jtag_tms_i": "JTAG 模式选择", "jtag_tdi_i": "JTAG 数据入", "jtag_tdo_o": "JTAG 数据出",
    "uart_txd_i": "UART:SoC 收(对端的 TXD)", "uart_rxd_o": "UART:SoC 发(对端的 RXD)",
}
# 名字以 *_wdata / *_rdata 结尾、但不是 AXI 的总线(调试模块的 DMI、SBA、寄存器口):不按 AXI 的说法注释,留给人写
NOT_AXI_PREFIX = ("dmi_", "tdmi_", "bus_", "dbg_reg_")
PORT = re.compile(r"^(\s*,?\s*)(input|output|inout)\b([^;]*?)([A-Za-z_][A-Za-z0-9_$]*)(\s*,?\s*)$")
RST_HI = ("rst_i", "rst")   # 极性要从用法上认的复位名
KEYS = sorted(AXI, key=len, reverse=True)


def classify(name):
    """返回 (类别, 注释);类别 = axi / clk / pin / mcif / other。"""
    if name in CLKRST:
        return "clk", CLKRST[name]
    if name in PINS:
        return "pin", PINS[name]
    base = re.sub(r"_(i|o)$", "", name)
    up = base.upper()
    if name.startswith(NOT_AXI_PREFIX):
        return "other", None
    if up.endswith("_ACLK"):
        return "clk", "时钟"
    if up.endswith("_ARESETN"):
        return "clk", "复位,低有效"
    for k in KEYS:
        if up == k or up.endswith("_" + k):
            return "axi", AXI[k]
    for suf, cm in MCIF:
        if base == suf or base.endswith("_" + suf):
            return "mcif", cm
    return "other", None


def vwidth(s):
    """显示宽度:汉字和全角标点算 2。"""
    return sum(2 if ord(c) > 0x2E7F else 1 for c in s)


def files_of(args):
    """只处理入库的文件:fpga/ 下有 Vivado 生成的 IP 源码(没入库),不能碰。"""
    import subprocess
    roots = args or ["src/operator"]
    rel = [os.path.relpath(r, REPO) if os.path.isabs(r) else r for r in roots]
    names = subprocess.check_output(["git", "-C", REPO, "ls-files", "-z", "--"] + rel).decode("utf-8").split("\0")
    return sorted(os.path.join(REPO, n) for n in names
                  if n.endswith((".v", ".sv")) and os.path.basename(n) not in SKIP)


def strip_comments(text):
    return "\n".join(ln.split("//", 1)[0].rstrip() for ln in text.split("\n"))


def process(text, stat=None):
    """返回 (新文本, 补了几行)。"""
    lines = text.split("\n")
    todo = {}
    for i, ln in enumerate(lines):
        if "//" in ln or "/*" in ln or "*/" in ln:
            continue
        m = PORT.match(ln)
        if not m:
            continue
        kind, cm = classify(m.group(4))
        if kind == "other" and m.group(4) in RST_HI and re.search(
                r"(posedge\s+%s\b|if\s*\(\s*%s\s*\))" % (m.group(4), m.group(4)), text):
            kind, cm = "clk", "复位,高有效"          # 文件里按高有效在用(posedge rst_i / if (rst_i))
        if stat is not None:
            stat[kind] = stat.get(kind, 0) + 1
            if kind == "other":
                stat.setdefault("_names", {})
                stat["_names"][m.group(4)] = stat["_names"].get(m.group(4), 0) + 1
        if cm:
            todo[i] = cm
    if not todo:
        return text, 0
    # 一段端口 = 连续的端口行 / 空行 / 纯注释行;在段内找已有注释的列
    done = set()
    for i in sorted(todo):
        if i in done:
            continue
        a = i
        while a > 0 and (PORT.match(lines[a - 1].split("//", 1)[0].rstrip()) or lines[a - 1].strip() == ""
                         or lines[a - 1].lstrip().startswith("//")):
            a -= 1
        b = i
        while b + 1 < len(lines) and (PORT.match(lines[b + 1].split("//", 1)[0].rstrip()) or lines[b + 1].strip() == ""
                                      or lines[b + 1].lstrip().startswith("//")):
            b += 1
        cols = [vwidth(lines[j].split("//", 1)[0]) for j in range(a, b + 1)
                if "//" in lines[j] and not lines[j].lstrip().startswith("//")]
        code_w = max(vwidth(lines[j].split("//", 1)[0].rstrip()) for j in range(a, b + 1)
                     if not lines[j].lstrip().startswith("//") and lines[j].strip())
        col = max(cols) if cols else code_w + 2
        col = max(col, code_w + 2)
        for j in range(a, b + 1):
            if j in todo:
                code = lines[j].rstrip()
                lines[j] = code + " " * (col - vwidth(code)) + "// " + todo[j]
                done.add(j)
    return "\n".join(lines), len(todo)


def main():
    if hasattr(sys.stdout, "reconfigure"):
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")   # Windows 控制台默认代码页印不出汉字
    if len(sys.argv) < 2 or sys.argv[1] not in ("stat", "check", "apply"):
        print(__doc__)
        return 2
    mode, stat, nfile, nline, bad = sys.argv[1], {}, 0, 0, 0
    for p in files_of(sys.argv[2:]):
        raw = io.open(p, "rb").read()
        try:
            text = raw.decode("utf-8")
        except UnicodeDecodeError:
            continue
        if "Ultra-Embedded" in text[:4000]:
            continue                                   # 第三方(biRISC-V 及其外设)原样保留,好与上游比对
        new, n = process(text, stat)
        if not n:
            continue
        if strip_comments(new) != strip_comments(text) or new.count("\n") != text.count("\n"):
            bad += 1
            print("自检不过,没动:", os.path.relpath(p, REPO))
            continue
        nfile += 1
        nline += n
        if mode == "check":
            print("%4d  %s" % (n, os.path.relpath(p, REPO).replace("\\", "/")))
        if mode == "apply":
            io.open(p, "wb").write(new.encode("utf-8"))
    if mode == "stat":
        names = stat.pop("_names", {})
        print("没有行尾注释的单端口行:AXI 名 %d、时钟复位 %d、MCIF 握手 %d、其他 %d"
              % (stat.get("axi", 0), stat.get("clk", 0), stat.get("mcif", 0), stat.get("other", 0)))
        for k, v in sorted(names.items(), key=lambda kv: -kv[1])[:60]:
            print("  %4d  %s" % (v, k))
    else:
        print("%s: %d 个文件、%d 行%s;自检不过而没动的 %d 个" % (mode, nfile, nline, "已补" if mode == "apply" else "会补", bad))
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
