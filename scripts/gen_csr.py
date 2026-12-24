#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""gen_csr.py —— 从一份算子寄存器描述(JSON)生成寄存器文件 RTL、C 头文件和 markdown 寄存器表。

    python scripts/gen_csr.py --all                            # 按 scripts/csr/specs/*.json 生成全部,写到各自的位置
    python scripts/gen_csr.py --check                          # 只比:仓库里的生成物和现在生成的一样吗(check_all 的 csr-gen 用)
    python scripts/gen_csr.py <spec.json> --out <目录>        # 只生成一份,写 <name>_csr.v / .h / .md 到指定目录
    python scripts/gen_csr.py <spec.json> --check-only         # 只校验描述本身

一份描述生成三样东西,三者同源,不会互相对不上:
    RTL      <rtl_dir>/<name>_csr.v                    (rtl_dir 写在描述里)
    C 头     sdk/baremetal/examples/<name>_csr.h       (固件和 Linux 用户态都 include 它)
    文档     docs/csr/<name>_csr.md                    (docs/CSR-寄存器表.md 是这些表的索引,也由本脚本写)

名字:op 是算子编号表里的 id(ID 寄存器 [7:0] 读到的就是它);name 是模块 / 文件 / 宏前缀,默认等于 op。
  同一种算子有两份不同布局的实现时用不同的 name(conv 的 convfp 和 convi8 是一个 op、两份描述)。

固定寄存器(每个算子都一样,描述里不写,由本脚本加):
    reg0 0x00 CTRL    [0] start(写 1 起跑,读回 0)  [7:4] subfunc(可读写)
    reg1 0x04 STATUS  [0] done  [1] err  [2] busy  [3] berr           只读
    reg2 0x08 ID      [7:0] 算子编号  [15:8] 布局版本  [31:16] FMT_SET 只读
    reg3 0x0C CYCLES  起跑后 busy 期间的时钟数                        只读
    reg4 0x10 FMT     [3:0] act_fmt  [7:4] wt_fmt  [11:8] out_fmt     可读写;复位值 = 各掩码里编号最小的格式
  状态组(描述里的 status,可选):reg5..15 = 0x14..0x3C,只读,值由引擎从输入端口给(性能计数、配置错误码、旁路结果)。
  分组:addr 0x40..0x7C、shape 0x80..0xBC、mode 0xC0..0xFC,各 16 个寄存器,全部可读写。
  寄存器里只存描述里声明了的位;没声明的位读 0、写无效。

状态位的规矩(单元测试 scripts/csr/tb_dw_csr.v 逐条测):
    done  引擎 done_i 置 1;**只有下一次 start 清它**(读不清,写别的寄存器也不清)。
    err   引擎 err_i 的上升沿置 1(锁存),或者起跑时 FMT 里有本实例不支持的格式;同样只有 start 清。
          只认上升沿:有的引擎(mx_fsm)把 err 当电平挂着,看到下一个 start 才落,比 CSR 清 err_q 晚一两拍;
          按电平锁存会把上一次的 err 带进这一次(MX 自测连跑两次时,第二次的第一个用例会报 rc=2)。
          STATUS.err 读的是 err_q | err_i,电平挂着的 err 照样读得到。
          格式不支持时不出 start 脉冲,busy 不置位,done 永远不来 —— 固件靠超时 + 读 err 发现。
    busy  start 置 1,done_i 清。
    berr  berr_i 为 1(本算子主口有一拍读数据的 RRESP 或一个写响应的 BRESP 是 SLVERR / DECERR)置 1,只有 start 清。
          不只在 busy 期间记:有的算子最后一笔写数据发出就给 done,写响应晚几拍才回来,那时已不 busy。
          引擎照常算完、照常给 done(数据错了但不挂死),固件读到 done 后看 berr 才知道这次的结果不可信。
          共用一个访存口的几个算子(矩阵组、逐元素组),由组把 berr_i 只送给最近一次起跑的那个。
    done_i 与 start 同拍时 done_i 赢。

地址译码:窗口内偏移 [WIN_AW-1:2](WIN_AW 默认 18 = 控制互联给每个窗口的 256 KB)。[WIN_AW-1:8] 不为 0 的访问
  按映射外处理(读 0、写无效)—— 不然窗口里 0x100 以上的地址会是 0x00..0xFC 的别名,旧固件写到旧布局的地址上
  会悄悄改到新布局的寄存器(比如写 0x200 等于写 CTRL)。

AXI-Lite 时序:地址握手与响应错开一拍(common_axi_lite_xbar_1ton 的隐含约定,
  同拍会让 xbar 的读通路卡死,原因写在 common_axi_lite_xbar_1ton.v 的文件头)。WSTRB 忽略,一律整字写。

tmr:寄存器标了 "tmr": true 时,它的每个字段存成 common_misc_tmr_reg(三份副本 + 多数表决),
  多出一个输出 <字段>_tmr_mismatch。给「翻了就全错」的开关用(INT8 卷积的抗辐射开关)。

不依赖第三方库;描述的格式见 scripts/csr/csr_spec_schema.json,这里做的校验是它的子集加上
「字段不重叠、名字唯一」这类 schema 表达不了的规则。
"""
import argparse
import glob
import json
import os
import re
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SPEC_DIR = os.path.join(ROOT, "scripts", "csr", "specs")
C_DIR = os.path.join(ROOT, "sdk", "baremetal", "examples")
MD_DIR = os.path.join(ROOT, "docs", "csr")
INDEX_MD = os.path.join(ROOT, "docs", "CSR-寄存器表.md")

#   格式编号 = common/fmt/acc_fmt.vh 里的位号(FMT_SET 掩码的第几位)
FMT_BITS = ["INT4", "INT8", "FP16", "BF16", "FP8_E4M3", "FP8_E5M2", "FP20", "MXINT8",
            "MXFP8_E4M3", "MXFP8_E5M2", "MXFP6_E3M2", "MXFP6_E2M3", "MXFP4", "NVFP4"]
#   算子编号(ID 寄存器 [7:0])。0 留给「没有算子」,读到 0 说明地址窗口错了。
OP_CODES = {"conv": 1, "gemm": 2, "elem": 3, "filter": 4, "softmax": 5, "ln": 6,
            "chpool": 7, "pool": 8, "dw": 9, "mx": 10}
GROUPS = [("addr", 16, 0x40), ("shape", 32, 0x80), ("mode", 48, 0xC0)]   # (名字, 首个寄存器号, 首地址)
STATUS_REG0, STATUS_MAX = 5, 11                                           # 状态组:reg5..reg15
FIXED = [
    (0, "ctrl",   "rw", [("start", 0, 1, "写 1 起跑(出一拍 start 脉冲),读回 0"), ("subfunc", 4, 4, "子功能")]),
    (1, "status", "ro", [("done", 0, 1, "引擎做完;只有 start 清"), ("err", 1, 1, "出错(锁存);只有 start 清"),
                         ("busy", 2, 1, "start 置,done 清"),
                         ("berr", 3, 1, "总线出错:这次 start 以来读 / 写响应出过 SLVERR / DECERR(锁存);只有 start 清")]),
    (2, "id",     "ro", [("op_code", 0, 8, "算子编号"), ("version", 8, 8, "布局版本"),
                         ("fmt_set", 16, 16, "支持的格式掩码 = ACT|WT|OUT")]),
    (3, "cycles", "ro", [("cycles", 0, 32, "start 之后 busy 期间的时钟数")]),
    (4, "fmt",    "rw", [("act_fmt", 0, 4, "激活格式编号"), ("wt_fmt", 4, 4, "权重格式编号"),
                         ("out_fmt", 8, 4, "输出格式编号")]),
]
NAME_RE = re.compile(r"^[a-z][a-z0-9_]*$")
RESERVED_PORTS = {"clk", "rst_n", "start", "subfunc", "act_fmt", "wt_fmt", "out_fmt", "done_i", "err_i", "berr_i", "done_o",
                  "start_ok_i", "start_subfunc"}


class SpecError(Exception):
    pass


def load_spec(path):
    with open(path, encoding="utf-8") as f:
        spec = json.load(f)
    validate(spec)
    return spec


def name_of(s):
    return s.get("name", s["op"])


def validate(s):
    def need(cond, msg):
        if not cond:
            raise SpecError(msg)
    need(s.get("spec") == "aivado-csr/1", "spec 必须是 \"aivado-csr/1\"")
    need(s.get("op") in OP_CODES, "op 必须是 %s 之一" % "/".join(OP_CODES))
    need(NAME_RE.match(name_of(s)), "name 要小写下划线: %r" % name_of(s))
    need(isinstance(s.get("version"), int) and 0 <= s["version"] <= 255, "version 是 0..255 的整数")
    allowed_top = {"spec", "op", "name", "version", "desc", "rtl_dir", "subfuncs", "fmt_set", "fmt_reset", "status",
                   "groups", "start_guard", "start_guard_subfunc"}
    need(not set(s) - allowed_top, "不认识的顶层键: %s" % sorted(set(s) - allowed_top))
    codes = set()
    for sf in s.get("subfuncs", []):
        need(isinstance(sf.get("code"), int) and 0 <= sf["code"] <= 15, "subfunc code 是 0..15")
        need(sf["code"] not in codes, "subfunc code %d 重复" % sf["code"])
        need(NAME_RE.match(sf.get("name", "")), "subfunc 名字要小写下划线: %r" % sf.get("name"))
        codes.add(sf["code"])
    fs = s.get("fmt_set", {})
    for k in ("act", "wt", "out"):
        need(isinstance(fs.get(k), list) and fs[k], "fmt_set.%s 要是非空列表" % k)
        for f in fs[k]:
            need(f in FMT_BITS, "fmt_set.%s 里的 %r 不是已知格式" % (k, f))
    for k, f in s.get("fmt_reset", {}).items():
        need(k in ("act", "wt", "out"), "fmt_reset 的键只能是 act/wt/out: %r" % k)
        need(f in fs.get(k, []), "fmt_reset.%s = %r 不在 fmt_set.%s 里" % (k, f, k))
    groups = s.get("groups", {})
    need(not set(groups) - {g for g, _, _ in GROUPS}, "groups 只能有 addr/shape/mode")
    names = set(RESERVED_PORTS)
    regnames = {r[1] for r in FIXED}
    lists = [(g, 16, groups.get(g, [])) for g, _, _ in GROUPS] + [("status", STATUS_MAX, s.get("status", []))]
    for g, nmax, regs in lists:
        idx = set()
        need(len(regs) <= nmax, "%s 组最多 %d 个寄存器" % (g, nmax))
        for r in regs:
            need(NAME_RE.match(r.get("name", "")), "寄存器名要小写下划线: %r" % r.get("name"))
            need(r["name"] not in regnames, "寄存器名 %r 重复" % r["name"])
            regnames.add(r["name"])
            need(isinstance(r.get("index"), int) and 0 <= r["index"] < nmax, "%s.index 是 0..%d" % (r["name"], nmax - 1))
            need(r["index"] not in idx, "%s 组 index %d 重复" % (g, r["index"]))
            need(not (g == "status" and r.get("tmr")), "状态寄存器 %s 不能标 tmr" % r["name"])
            if "if_fmt" in r:
                need(g != "status" and not r.get("tmr"), "%s:if_fmt 只给配置组的普通寄存器(不能是状态 / 三模冗余)" % r["name"])
                cond = r["if_fmt"]
                need(isinstance(cond, dict) and cond and not set(cond) - {"act", "wt", "out"},
                     "%s.if_fmt 的键只能是 act / wt / out" % r["name"])
                for k, v in cond.items():
                    need(isinstance(v, list) and v and all(f in FMT_BITS for f in v),
                         "%s.if_fmt.%s 要是已知格式的非空列表" % (r["name"], k))
            idx.add(r["index"])
            used = 0
            for f in fields_of(r):
                need(NAME_RE.match(f["name"]), "字段名要小写下划线: %r" % f["name"])
                need(f["name"] not in names, "字段名 %r 重复或与固定端口撞名" % f["name"])
                names.add(f["name"])
                lsb, w = f.get("lsb"), f.get("width")
                need(isinstance(lsb, int) and isinstance(w, int) and w >= 1 and 0 <= lsb and lsb + w <= 32,
                     "%s.%s 位段越界" % (r["name"], f["name"]))
                m = ((1 << w) - 1) << lsb
                need(not used & m, "%s.%s 与同一寄存器里别的字段重叠" % (r["name"], f["name"]))
                used |= m
                need(0 <= f.get("reset", 0) < (1 << w), "%s.%s 复位值放不进位宽" % (r["name"], f["name"]))
                need(not (g == "status" and (f.get("reset") or f.get("zero_as_one"))),
                     "状态字段 %s 没有复位值 / zero_as_one" % f["name"])


def fields_of(r):
    return r.get("fields") or [{"name": r["name"], "lsb": 0, "width": 32}]


def group_regs(s):
    """[(组名, 寄存器号, 偏移, 寄存器描述)],按寄存器号排序。"""
    out = []
    for g, base_reg, base_off in GROUPS:
        for r in s.get("groups", {}).get(g, []):
            out.append((g, base_reg + r["index"], base_off + 4 * r["index"], r))
    return sorted(out, key=lambda t: t[1])


def status_regs(s):
    """[(寄存器号, 偏移, 寄存器描述)],按寄存器号排序。"""
    return sorted(((STATUS_REG0 + r["index"], 4 * (STATUS_REG0 + r["index"]), r) for r in s.get("status", [])),
                  key=lambda t: t[0])


def fmt_mask(names):
    m = 0
    for n in names:
        m |= 1 << FMT_BITS.index(n)
    return m


def if_fmt_param(r):
    """有 if_fmt 的寄存器:(localparam 名, 条件表达式, 说明);没有返回 None。
    条件 = 对应角色的掩码参数里有 if_fmt 列的任一格式(构建期常数;不成立时寄存器读 0、写无效,综合后连触发器都没有)。"""
    cond = r.get("if_fmt")
    if not cond:
        return None
    mask = {"act": "FMT_SET_ACT", "wt": "FMT_SET_WT", "out": "FMT_SET_OUT"}
    expr = " | ".join("|(%s & 16'h%04X)" % (mask[k], fmt_mask(v)) for k, v in sorted(cond.items()))
    why = ";".join("%s 含 %s" % (mask[k], " / ".join(v)) for k, v in sorted(cond.items()))
    return "HAS_" + r["name"].upper(), expr, why


def sl(f):
    return "[%d]" % f["lsb"] if f["width"] == 1 else "[%d:%d]" % (f["lsb"] + f["width"] - 1, f["lsb"])


def wdecl(w):
    return "      " if w == 1 else ("[%d:0]" % (w - 1)).ljust(6)


def concat(fields, src):
    """按位段把字段拼回 32 位,没声明的位补 0。src(f) 给出字段的信号名。"""
    parts, pos = [], 32
    for f in sorted(fields, key=lambda f: -f["lsb"]):
        top = f["lsb"] + f["width"]
        if pos > top:
            parts.append("%d'd0" % (pos - top))
        parts.append(src(f))
        pos = f["lsb"]
    if pos > 0:
        parts.append("%d'd0" % pos)
    return parts[0] if len(parts) == 1 else "{" + ", ".join(parts) + "}"


# --------------------------------------------------------------------------- RTL
def _port_lines(plist):
    """plist = [(声明, 注释)];声明为空表示分节标题(注释即标题)。逗号放在最后一个真端口之外的每个端口后,注释对齐。"""
    real = [i for i, (d, _) in enumerate(plist) if d]
    width = max(len(d) for d, _ in plist if d) + 1 if real else 0
    out = []
    for i, (d, c) in enumerate(plist):
        if not d:
            out += ["", "    " + c]
            continue
        out.append("%s  // %s" % ((d + ("," if i != real[-1] else " ")).ljust(width), c))
    return out


def gen_rtl(s):
    op, nm = s["op"], name_of(s)
    mod = "%s_csr" % nm
    regs = group_regs(s)
    sregs = status_regs(s)
    fa, fw, fo = (fmt_mask(s["fmt_set"][k]) for k in ("act", "wt", "out"))
    cfg_ports = [(f, n, r) for _, n, _, r in regs for f in fields_of(r)]
    st_ports = [(f, n) for n, _, r in sregs for f in fields_of(r)]
    plain = [(f, n, r) for f, n, r in cfg_ports if not r.get("tmr") and not r.get("if_fmt")]
    conds = [(f, n, r) for f, n, r in cfg_ports if r.get("if_fmt")]
    tmr = [(f, n, r) for f, n, r in cfg_ports if r.get("tmr")]
    L = []
    a = L.append
    a("// %s.v -- %s 的控制寄存器文件(由 scripts/gen_csr.py 从 scripts/csr/specs/%s.json 生成,不要手改)。" % (mod, nm, nm))
    if s.get("desc"):
        a("//   %s" % s["desc"])
    a("//")
    a("// 布局(规则见 docs/算子重构-模板与路线.md §3;每个字段的含义见 docs/csr/%s.md):" % mod)
    a("//   reg0  0x00 CTRL   [0]start(写 1 出一拍 start,读回 0) [7:4]subfunc;子功能号不在表里 -> 不起跑,err=1")
    a("//   reg1  0x04 STATUS [0]done [1]err [2]busy [3]berr;done / err / berr 只有 start 清;berr = 这次 start 以来主口的读 / 写响应出过错")
    a("//   reg2  0x08 ID     [7:0]op_code=%d(%s) [15:8]version=%d [31:16]FMT_SET" % (OP_CODES[op], op, s["version"]))
    a("//   reg3  0x0C CYCLES busy 期间的时钟数,start 清零")
    a("//   reg4  0x10 FMT    [3:0]act_fmt [7:4]wt_fmt [11:8]out_fmt;起跑时格式不在 FMT_SET_* 里 -> 不起跑,err=1")
    if s.get("start_guard"):
        a("//   起跑检查 start_ok_i 为 0 -> 同样不起跑,err=1。start_ok_i 的含义:%s" % s["start_guard"])
    for n, off, r in sregs:
        a("//   reg%-2d 0x%02X status %s(只读)" % (n, off, " ".join("%s%s" % (f["name"], sl(f)) for f in fields_of(r))))
    for g, n, off, r in regs:
        fl = " ".join("%s%s" % (f["name"], sl(f)) for f in fields_of(r))
        cp = if_fmt_param(r)
        a("//   reg%-2d 0x%02X %-6s %s%s%s" % (n, off, g, fl, "(三模冗余)" if r.get("tmr") else "",
                                          "(只在 %s 时存在)" % cp[2] if cp else ""))
    a("//   其余偏移读 0、写无效;窗口内 0x100 以上(偏移 [WIN_AW-1:8] 不为 0)同样按映射外处理。")
    a("//")
    a("// AXI-Lite:地址握手与响应错开一拍(common_axi_lite_xbar_1ton 的隐含约定,原因见那个文件的文件头);")
    a("//   WSTRB 忽略,一律整字写。")
    a("module %s #(" % mod)
    a("    parameter [15:0] FMT_SET_ACT = 16'h%04X,  // 本实例支持的激活格式掩码(位号见 common/fmt/acc_fmt.vh)" % fa)
    a("    parameter [15:0] FMT_SET_WT  = 16'h%04X,  // 权重格式掩码" % fw)
    a("    parameter [15:0] FMT_SET_OUT = 16'h%04X,  // 输出格式掩码" % fo)
    a("    parameter        WIN_AW      = 18        // 窗口内偏移的位数(控制互联每窗 256 KB);[WIN_AW-1:8] 不为 0 = 映射外")
    a(") (")
    plist = [
        ("    input             clk", "时钟"),
        ("    input             rst_n", "复位,低有效"),
        ("", "// ---- AXI-Lite 从口 ----"),
        ("    input             S_AXI_AWVALID", "写地址有效"),
        ("    output reg        S_AXI_AWREADY", "AW 与 W 同拍有效的下一拍高一拍"),
        ("    input      [31:0] S_AXI_AWADDR", "窗口内偏移;[7:2] = 寄存器号"),
        ("    input      [31:0] S_AXI_WDATA", "写数据"),
        ("    input             S_AXI_WVALID", "写数据有效"),
        ("    output reg        S_AXI_WREADY", "与 AWREADY 同拍"),
        ("    input      [3:0]  S_AXI_WSTRB", "忽略"),
        ("    output     [1:0]  S_AXI_BRESP", "恒 OKAY"),
        ("    output reg        S_AXI_BVALID", "AWREADY 的下一拍起拉高,等 BREADY"),
        ("    input             S_AXI_BREADY", "写响应就绪"),
        ("    input             S_AXI_ARVALID", "读地址有效"),
        ("    output reg        S_AXI_ARREADY", "收到 ARVALID 的下一拍高一拍"),
        ("    input      [31:0] S_AXI_ARADDR", "窗口内偏移;[7:2] = 寄存器号"),
        ("    output reg [31:0] S_AXI_RDATA", "读数据"),
        ("    output     [1:0]  S_AXI_RRESP", "恒 OKAY"),
        ("    output reg        S_AXI_RVALID", "ARREADY 的下一拍起拉高,等 RREADY"),
        ("    input             S_AXI_RREADY", "读数据就绪"),
        ("", "// ---- 控制与状态 ----"),
        ("    output reg        start", "一拍脉冲"),
        ("    output     [3:0]  subfunc", "CTRL[7:4]"),
        ("    output     [3:0]  act_fmt", "FMT[3:0]"),
        ("    output     [3:0]  wt_fmt", "FMT[7:4]"),
        ("    output     [3:0]  out_fmt", "FMT[11:8]"),
        ("    input             done_i", "引擎 done 脉冲"),
        ("    input             err_i", "引擎出错(电平或脉冲都行;上升沿锁存,读 STATUS 时再或上电平)"),
        ("    input             berr_i", "主口的读 / 写响应出错(R 或 B 握手那一拍 RESP[1] = 1);锁存进 STATUS.berr,下一次 start 清"),
        ("    output            done_o", "STATUS.done 的电平(给顶层做中断的边沿检测)"),
    ]
    if s.get("start_guard"):
        plist.append(("    input             start_ok_i", "起跑前的配置检查,0 = 不起跑、置 err:" + s["start_guard"]))
    if s.get("start_guard_subfunc"):
        #   起跑检查要按「这次要起跑的子功能」分情况时用(filter:S0 / S1 / S2 读的字段不同)。subfunc 端口是寄存过的,
        #   写 CTRL 那一拍还是上一次的值;这个端口是这次写进来的 [7:4],只在写 CTRL 那一拍有意义
        plist.append(("    output     [3:0]  start_subfunc", "这次写 CTRL 的子功能号(组合,= WDATA[7:4]),给 start_ok_i 按子功能分情况用"))
    if st_ports:
        plist.append(("", "// ---- 状态组的值(引擎给,只读) ----"))
        for f, n in st_ports:
            plist.append(("    input      %s %s" % (wdecl(f["width"]), f["name"]), "reg%d%s" % (n, sl(f))))
    if cfg_ports:
        plist.append(("", "// ---- 配置字段(电平,直接送引擎) ----"))
        for f, n, r in cfg_ports:
            note = "reg%d%s" % (n, sl(f)) + (",写 0 当 1" if f.get("zero_as_one") else "") + \
                   (",三模冗余" if r.get("tmr") else "") + \
                   (",只在 %s 时存在,否则恒 0" % if_fmt_param(r)[2] if r.get("if_fmt") else "")
            plist.append(("    output     %s %s" % (wdecl(f["width"]), f["name"]), note))
    if tmr:
        plist.append(("", "// ---- 三模冗余字段的三份副本是否一致 ----"))
        for f, n, r in tmr:
            plist.append(("    output            %s_tmr_mismatch" % f["name"], "%s 的三份副本不一致(检出一次翻转)" % f["name"]))
    L += _port_lines(plist)
    a(");")
    a("    assign S_AXI_BRESP = 2'b00;")
    a("    assign S_AXI_RRESP = 2'b00;")
    a("")
    a("    localparam [7:0]  OP_CODE = 8'd%d;" % OP_CODES[op])
    a("    localparam [7:0]  VERSION = 8'd%d;" % s["version"])
    a("    localparam [15:0] FMT_SET = FMT_SET_ACT | FMT_SET_WT | FMT_SET_OUT;")
    a("")
    a("    // FMT 的复位值取各掩码里编号最小的格式:只支持一种格式的算子,固件不写 FMT 也能起跑")
    a("    function [3:0] lowest_fmt(input [15:0] m);")
    a("        integer fmt_bit;")
    a("        begin")
    a("            lowest_fmt = 4'd0;")
    a("            for (fmt_bit = 15; fmt_bit >= 0; fmt_bit = fmt_bit - 1)")
    a("                if (m[fmt_bit]) lowest_fmt = fmt_bit[3:0];")
    a("        end")
    a("    endfunction")
    def reset_of(k, mask):
        f = s.get("fmt_reset", {}).get(k)
        if f is None:
            return "lowest_fmt(%s)" % mask
        n = FMT_BITS.index(f)
        return "(%s[%d] ? 4'd%d : lowest_fmt(%s))" % (mask, n, n, mask)
    if s.get("fmt_reset"):
        a("    // fmt_reset 指定的格式(%s)在掩码里时用它,否则退回编号最小的" % ", ".join(
            "%s=%s" % kv for kv in sorted(s["fmt_reset"].items())))
    a("    localparam [11:0] FMT_RESET = {%s, %s, %s};" % (
        reset_of("out", "FMT_SET_OUT"), reset_of("wt", "FMT_SET_WT"), reset_of("act", "FMT_SET_ACT")))
    creg = [(n, r, if_fmt_param(r)) for _, n, _, r in regs if r.get("if_fmt")]
    if creg:
        a("    // 只给某些格式用的寄存器(if_fmt):掩码里没有那些格式时不生成触发器,读 0、写无效")
        for n, r, (pn, expr, why) in creg:
            a("    localparam %s = %s;  // reg%d %s:%s" % (pn, expr, n, r["name"], why))
    a("")
    a("    // 寄存器号 = 偏移[7:2];偏移[WIN_AW-1:8] 不为 0 的访问不命中任何寄存器")
    a("    wire       w_in_map = (S_AXI_AWADDR[WIN_AW-1:8] == 0);")
    a("    wire       r_in_map = (S_AXI_ARADDR[WIN_AW-1:8] == 0);")
    a("    wire [5:0] waddr    = S_AXI_AWADDR[7:2];")
    a("    wire [5:0] raddr    = S_AXI_ARADDR[7:2];")
    a("")
    a("    localparam W_IDLE = 1'b0, W_RESP = 1'b1;")
    a("    localparam R_IDLE = 1'b0, R_RESP = 1'b1;")
    a("    reg        w_state, r_state;")
    a("    reg [3:0]  subfunc_q;")
    a("    reg [11:0] fmt_q;")
    a("    reg        done_q, err_q, busy_q, berr_q;")
    a("    reg        err_i_d;                    // err_i 上一拍,取上升沿")
    a("    reg [31:0] cycles_q;")
    if plain:
        a("")
        a("    // 配置字段(只存声明了的位)")
        for f, n, r in plain:
            a("    reg %s f_%s;  // reg%d%s" % (("[%d:0]" % (f["width"] - 1) if f["width"] > 1 else "").ljust(6),
                                            f["name"], n, sl(f)))
    a("")
    a("    assign subfunc = subfunc_q;")
    a("    assign act_fmt = fmt_q[3:0];")
    a("    assign wt_fmt  = fmt_q[7:4];")
    a("    assign out_fmt = fmt_q[11:8];")
    a("    assign done_o  = done_q;")
    a("    // 起跑那一刻用【这次写进来之前】的 FMT 判格式;CTRL 与 FMT 不在同一个寄存器,不会同拍写")
    a("    wire fmt_ok = FMT_SET_ACT[fmt_q[3:0]] & FMT_SET_WT[fmt_q[7:4]] & FMT_SET_OUT[fmt_q[11:8]];")
    sf_mask = 0
    for sf in s.get("subfuncs", []) or [{"code": 0}]:
        sf_mask |= 1 << sf["code"]
    a("    // 子功能号要在表里(这次 CTRL 写进来的 [7:4]):%s" % ", ".join(
        "%d %s" % (sf["code"], sf["name"]) for sf in s.get("subfuncs", [])))
    a("    localparam [15:0] SUBFUNC_SET = 16'h%04X;" % sf_mask)
    a("    wire sf_ok = SUBFUNC_SET[S_AXI_WDATA[7:4]];")
    if s.get("start_guard_subfunc"):
        a("    assign start_subfunc = S_AXI_WDATA[7:4];  // 起跑检查按这次的子功能分情况(subfunc 端口写 CTRL 那一拍还是旧值)")
    if s.get("start_guard"):
        a("    // 配置检查(start_ok_i,引擎组合给出):%s" % s["start_guard"])
        a("    wire start_ok = fmt_ok & sf_ok & start_ok_i;")
    else:
        a("    wire start_ok = fmt_ok & sf_ok;")
    go = "start_ok"
    a("    // 一次写被收下的那一拍(地址 + 数据同拍有效、本拍还没回 READY)")
    a("    wire w_accept = (w_state == W_IDLE) & S_AXI_AWVALID & S_AXI_WVALID & ~S_AXI_AWREADY;")
    if tmr:
        a("")
        a("    // ---- 三模冗余字段:写那一拍三份同时写,输出取多数表决 ----")
        for f, n, r in tmr:
            a("    wire %s f_%s;" % (("[%d:0]" % (f["width"] - 1)).ljust(6) if f["width"] > 1 else "      ", f["name"]))
            a("    common_misc_tmr_reg #(.W(%d), .RST_VAL(32'd%d)) u_%s_tmr (" % (f["width"], f.get("reset", 0), f["name"]))
            a("        .clk        (clk),")
            a("        .rst_n      (rst_n),")
            a("        .wr_en      (w_accept & w_in_map & (waddr == 6'd%d))," % n)
            a("        .wr_dat     (S_AXI_WDATA%s)," % sl(f))
            a("        .dat_o      (f_%s)," % f["name"])
            a("        .mismatch_o (%s_tmr_mismatch)" % f["name"])
            a("    );")
    if conds:
        a("")
        a("    // ---- 只给某些格式用的寄存器:放在主状态机外面,没编进时连这段都不生成(交付掩码下主状态机与没有它们时逐字相同)----")
        for f, n, r in conds:
            a("    wire %s f_%s;  // reg%d%s" % (("[%d:0]" % (f["width"] - 1) if f["width"] > 1 else "").ljust(6), f["name"], n, sl(f)))
        a("    generate")
        for n, r, (pn, expr, why) in creg:
            a("        if (%s) begin: g_%s" % (pn, r["name"]))
            for f in fields_of(r):
                a("            reg %s q_%s;" % (("[%d:0]" % (f["width"] - 1) if f["width"] > 1 else "").ljust(6), f["name"]))
            a("            always @(posedge clk or negedge rst_n)")
            a("                if (~rst_n) begin")
            for f in fields_of(r):
                a("                    q_%s <= %d'd%d;" % (f["name"], f["width"], f.get("reset", 0)))
            a("                end else if (w_accept & w_in_map & (waddr == 6'd%d)) begin" % n)
            for f in fields_of(r):
                a("                    q_%s <= S_AXI_WDATA%s;" % (f["name"], sl(f) if f["width"] < 32 else ""))
            a("                end")
            for f in fields_of(r):
                a("            assign f_%s = q_%s;" % (f["name"], f["name"]))
            a("        end else begin: g_no_%s" % r["name"])
            for f in fields_of(r):
                a("            assign f_%s = %d'd0;" % (f["name"], f["width"]))
            a("        end")
        a("    endgenerate")
        a("    // 读这几个寄存器的数据(主状态机读口的 default 支用它;没编进时恒 0)")
        a("    wire [31:0] rdata_if_fmt = %s;" % " | ".join(
            "((raddr == 6'd%d) ? %s : 32'd0)" % (n, concat(fields_of(r), lambda f: "f_" + f["name"])) for n, r, _ in creg))
    a("")
    a("    always @(posedge clk or negedge rst_n) begin")
    a("        if (~rst_n) begin")
    a("            S_AXI_AWREADY <= 1'b0; S_AXI_WREADY <= 1'b0; S_AXI_BVALID <= 1'b0;")
    a("            S_AXI_ARREADY <= 1'b0; S_AXI_RVALID <= 1'b0; S_AXI_RDATA <= 32'b0;")
    a("            w_state <= W_IDLE; r_state <= R_IDLE;")
    a("            start <= 1'b0; subfunc_q <= 4'd0; fmt_q <= FMT_RESET;")
    a("            done_q <= 1'b0; err_q <= 1'b0; busy_q <= 1'b0; berr_q <= 1'b0; cycles_q <= 32'd0; err_i_d <= 1'b0;")
    for f, n, r in plain:
        a("            f_%s <= %d'd%d;" % (f["name"], f["width"], f.get("reset", 0)))
    a("        end else begin")
    a("            start <= 1'b0;                        // 单周期脉冲")
    a("            if (busy_q) cycles_q <= cycles_q + 32'd1;")
    a("")
    a("            // ---- 写:第 1 拍收地址+数据,第 2 拍才给 B ----")
    a("            S_AXI_AWREADY <= 1'b0; S_AXI_WREADY <= 1'b0;")
    a("            case (w_state)")
    a("            W_IDLE: if (w_accept) begin")
    a("                        S_AXI_AWREADY <= 1'b1; S_AXI_WREADY <= 1'b1;")
    a("                        if (w_in_map) case (waddr)")
    a("                        6'd0: begin")
    a("                                  subfunc_q <= S_AXI_WDATA[7:4];")
    a("                                  if (S_AXI_WDATA[0]) begin")
    a("                                      done_q <= 1'b0; berr_q <= 1'b0; cycles_q <= 32'd0;")
    a("                                      if (%s) begin start <= 1'b1; busy_q <= 1'b1; err_q <= 1'b0; end" % go)
    a("                                      %s begin busy_q <= 1'b0; err_q <= 1'b1; end" % "else".ljust(len(go) + 5))
    a("                                  end")
    a("                              end")
    a("                        6'd4: fmt_q <= S_AXI_WDATA[11:0];")
    by_reg = {}
    for f, n, r in plain:
        by_reg.setdefault(n, []).append(f)
    for n in sorted(by_reg):
        fl = by_reg[n]
        if len(fl) == 1:
            f = fl[0]
            a("                        6'd%d: f_%s <= S_AXI_WDATA%s;" % (n, f["name"], sl(f) if f["width"] < 32 else ""))
        else:
            a("                        6'd%d: begin" % n)
            for f in fl:
                a("                                  f_%s <= S_AXI_WDATA%s;" % (f["name"], sl(f)))
            a("                              end")
    a("                        default: ;                    // 只读、保留%s:写无效" % ("(三模冗余字段在上面写)" if tmr else ""))
    a("                        endcase")
    a("                        w_state <= W_RESP;            // B 留到下一拍,和 AW 握手错开")
    a("                    end")
    a("            W_RESP: begin")
    a("                        S_AXI_BVALID <= 1'b1;")
    a("                        if (S_AXI_BVALID & S_AXI_BREADY) begin")
    a("                            S_AXI_BVALID <= 1'b0;")
    a("                            w_state <= W_IDLE;")
    a("                        end")
    a("                    end")
    a("            endcase")
    a("")
    a("            // ---- 读:第 1 拍收地址,第 2 拍才给 R ----")
    a("            S_AXI_ARREADY <= 1'b0;")
    a("            case (r_state)")
    a("            R_IDLE: if (S_AXI_ARVALID & ~S_AXI_ARREADY) begin")
    a("                        S_AXI_ARREADY <= 1'b1;")
    a("                        if (~r_in_map) S_AXI_RDATA <= 32'd0;")
    a("                        else case (raddr)")
    a("                        6'd0: S_AXI_RDATA <= {24'd0, subfunc_q, 4'd0};")
    a("                        6'd1: S_AXI_RDATA <= {28'd0, berr_q, busy_q, err_q | err_i, done_q};")
    a("                        6'd2: S_AXI_RDATA <= {FMT_SET, VERSION, OP_CODE};")
    a("                        6'd3: S_AXI_RDATA <= cycles_q;")
    a("                        6'd4: S_AXI_RDATA <= {20'd0, fmt_q};")
    for n, off, r in sregs:
        a("                        6'd%d: S_AXI_RDATA <= %s;" % (n, concat(fields_of(r), lambda f: f["name"])))
    for g, n, off, r in regs:
        if not r.get("if_fmt"):
            a("                        6'd%d: S_AXI_RDATA <= %s;" % (n, concat(fields_of(r), lambda f: "f_" + f["name"])))
    a("                        default: S_AXI_RDATA <= %s" % ("rdata_if_fmt;           // if_fmt 寄存器(没编进时恒 0)" if conds else "32'd0;"))
    a("                        endcase")
    a("                        r_state <= R_RESP;            // R 留到下一拍,和 AR 握手错开")
    a("                    end")
    a("            R_RESP: begin")
    a("                        S_AXI_RVALID <= 1'b1;")
    a("                        if (S_AXI_RVALID & S_AXI_RREADY) begin")
    a("                            S_AXI_RVALID <= 1'b0;")
    a("                            r_state <= R_IDLE;")
    a("                        end")
    a("                    end")
    a("            endcase")
    a("")
    a("            // ---- 状态锁存:写在 start 之后,同拍时引擎的 done/err 赢 ----")
    a("            if (done_i) begin done_q <= 1'b1; busy_q <= 1'b0; end")
    a("            if (err_i & ~err_i_d) err_q <= 1'b1;  // 只认上升沿:上一次挂着没落的 err 不算到这一次")
    a("            err_i_d <= err_i;")
    a("            if (berr_i) berr_q <= 1'b1;  // done 之后才回来的写响应也算这一次的;写在 start 之后,同拍时它赢")
    a("        end")
    a("    end")
    if cfg_ports:
        a("")
        nw = max(len(f["name"]) for f, _, _ in cfg_ports)
        for f, n, r in cfg_ports:
            src = "f_%s" % f["name"]
            if f.get("zero_as_one"):
                a("    assign %s = (%s == %d'd0) ? %d'd1 : %s;" % (f["name"].ljust(nw), src, f["width"], f["width"], src))
            else:
                a("    assign %s = %s;" % (f["name"].ljust(nw), src))
    a("")
    a("endmodule")
    return "\n".join(L) + "\n"


# --------------------------------------------------------------------------- C header
def gen_header(s):
    op, nm = s["op"], name_of(s)
    P = nm.upper()
    guard = "%s_CSR_H" % P
    L = []
    a = L.append
    a("/* %s_csr.h -- %s 的寄存器偏移与字段(由 scripts/gen_csr.py 从 scripts/csr/specs/%s.json 生成,不要手改)。" % (nm, nm, nm))
    a(" *   偏移是相对本算子控制窗口的字节偏移;窗口基址 = ACC_CSR_BASE + ACC_WIN_<算子> * ACC_WIN_SPAN(acc_addr_map.h)。")
    a(" *   字段含义见 docs/csr/%s_csr.md。 */" % nm)
    a("#ifndef %s" % guard)
    a("#define %s" % guard)
    a("")
    a("#define %s_OP_CODE %d      /* ID[7:0]:%s */" % (P, OP_CODES[op], op))
    a("#define %s_CSR_VERSION %d  /* ID[15:8] */" % (P, s["version"]))
    a("")
    a("/* 访问本算子(先 #include \"acc_csr.h\";窗口号 ACC_WIN_%s 在 acc_addr_map.h 里)" % P)
    a(" *   %s_WR(寄存器名, 值)   写,寄存器名去掉 %s_CSR_ 前缀,例如 %s_WR(FMT, v)" % (P, P, P))
    a(" *   %s_RD(寄存器名)       读" % P)
    a(" *   %s_START(子功能)      起跑(写 CTRL)" % P)
    a(" *   %s_DONE()             STATUS.done,0 / 1 */" % P)
    a("#define %s_WR(reg, v)  acc_csr_wr(ACC_WIN_%s, %s_CSR_##reg, (v))" % (P, P, P))
    a("#define %s_RD(reg)     acc_csr_rd(ACC_WIN_%s, %s_CSR_##reg)" % (P, P, P))
    a("#define %s_START(sf)   acc_csr_start(ACC_WIN_%s, (sf))" % (P, P))
    a("#define %s_DONE()      acc_csr_done(ACC_WIN_%s)" % (P, P))
    a("")
    a("/* 固定寄存器 */")
    for n, name, acc, flds in FIXED:
        a("#define %s_CSR_%s 0x%02X  /* %s */" % (P, name.upper(), 4 * n, acc))
        for fname, lsb, w, desc in flds:
            a("#define   %s_%s_SHIFT %d" % (P, fname.upper(), lsb))
            a("#define   %s_%s_MASK  0x%08Xu  /* %s */" % (P, fname.upper(), ((1 << w) - 1) << lsb, desc))
    for i, fmt in enumerate(FMT_BITS):
        a("#define %s_FMT_%s %d" % (P, fmt, i))
    if s.get("subfuncs"):
        a("")
        a("/* 子功能(写 CTRL 时放在 [7:4]) */")
        for sf in s["subfuncs"]:
            a("#define %s_SUBFUNC_%s %d  /* %s */" % (P, sf["name"].upper(), sf["code"], sf.get("desc", "")))
    if s.get("status"):
        a("")
        a("/* 状态组(只读) */")
        for n, off, r in status_regs(s):
            a("#define %s_CSR_%s 0x%02X  /* %s */" % (P, r["name"].upper(), off, r.get("desc", "")))
            for f in fields_of(r):
                if f["width"] == 32:
                    continue
                a("#define   %s_%s_SHIFT %d" % (P, f["name"].upper(), f["lsb"]))
                a("#define   %s_%s_MASK  0x%08Xu" % (P, f["name"].upper(), ((1 << f["width"]) - 1) << f["lsb"]))
    a("")
    a("/* 分组寄存器 */")
    for g, n, off, r in group_regs(s):
        a("#define %s_CSR_%s 0x%02X  /* %s 组;%s */" % (P, r["name"].upper(), off, g, r.get("desc", "")))
        for f in fields_of(r):
            if f["width"] == 32:
                continue
            a("#define   %s_%s_SHIFT %d" % (P, f["name"].upper(), f["lsb"]))
            a("#define   %s_%s_MASK  0x%08Xu" % (P, f["name"].upper(), ((1 << f["width"]) - 1) << f["lsb"]))
    a("")
    a("#endif /* %s */" % guard)
    return "\n".join(L) + "\n"


# --------------------------------------------------------------------------- markdown
def gen_md(s):
    op, nm = s["op"], name_of(s)
    L = []
    a = L.append
    a("# %s 寄存器表" % nm)
    a("")
    a("由 `scripts/gen_csr.py` 从 `scripts/csr/specs/%s.json` 生成,不要手改。%s" % (nm, s.get("desc", "")))
    a("")
    a("算子编号 %d(`%s`),布局版本 %d。RTL `%s_csr`(`%s/`),C 头 `sdk/baremetal/examples/%s_csr.h`。" % (
        OP_CODES[op], op, s["version"], nm, s.get("rtl_dir", "?"), nm))
    a("支持格式:激活 %s;权重 %s;输出 %s。" % (
        ", ".join(s["fmt_set"]["act"]), ", ".join(s["fmt_set"]["wt"]), ", ".join(s["fmt_set"]["out"])))
    rst = {k: s.get("fmt_reset", {}).get(k) or min(s["fmt_set"][k], key=FMT_BITS.index) for k in ("act", "wt", "out")}
    a("FMT 复位值:激活 %s;权重 %s;输出 %s(固件不写 FMT 时就是这一组)。" % (rst["act"], rst["wt"], rst["out"]))
    a("")
    a("偏移是相对本算子控制窗口的字节偏移(窗口基址 = `ACC_CSR_BASE + ACC_WIN_<算子> × ACC_WIN_SPAN`,见 `acc_addr_map.h`)。")
    a("没列出的偏移读 0、写无效;一个寄存器里没列出的位同样读 0。")
    a("")
    a("| 寄存器号 | 偏移 | 组 | 寄存器 | 读写 | 字段 | 说明 |")
    a("|---|---|---|---|---|---|---|")
    for n, name, acc, flds in FIXED:
        for i, (fname, lsb, w, desc) in enumerate(flds):
            f = {"lsb": lsb, "width": w}
            a("| %s | %s | %s | %s | %s | `%s%s` | %s |" % (
                n if i == 0 else "", "0x%02X" % (4 * n) if i == 0 else "", "固定" if i == 0 else "",
                name.upper() if i == 0 else "", acc if i == 0 else "", fname, sl(f), desc))
    rows = [("status", n, off, r, "ro") for n, off, r in status_regs(s)]
    rows += [(g, n, off, r, "rw") for g, n, off, r in group_regs(s)]
    for g, n, off, r, acc in sorted(rows, key=lambda t: t[1]):
        for i, f in enumerate(fields_of(r)):
            desc = f.get("desc") or (r.get("desc", "") if len(fields_of(r)) == 1 else "")
            if f.get("zero_as_one"):
                desc += "(写 0 当 1)"
            if i == 0 and r.get("tmr"):
                desc += "(三模冗余存储)"
            if i == 0 and r.get("if_fmt"):
                desc += "(只在 %s 时存在;否则读 0、写无效)" % if_fmt_param(r)[2]
            a("| %s | %s | %s | %s | %s | `%s%s` | %s |" % (
                n if i == 0 else "", "0x%02X" % off if i == 0 else "", g if i == 0 else "",
                r["name"] if i == 0 else "", acc if i == 0 else "", f["name"], sl(f), desc))
    if s.get("subfuncs"):
        a("")
        a("子功能(CTRL[7:4]):" + ";".join("%d = `%s`%s" % (sf["code"], sf["name"],
                                                             "(%s)" % sf["desc"] if sf.get("desc") else "")
                                           for sf in s["subfuncs"]))
    legacy = [(f, n, off) for g, n, off, r in group_regs(s) for f in fields_of(r) if f.get("legacy")]
    legacy += [(f, n, off) for n, off, r in status_regs(s) for f in fields_of(r) if f.get("legacy")]
    if legacy:
        a("")
        a("B4 之前的位置(迁移用;新布局没有兼容视图):")
        a("")
        a("| 字段 | 新位置 | 旧位置 | 旧名 |")
        a("|---|---|---|---|")
        for f, n, off in sorted(legacy, key=lambda t: (t[1], t[0]["lsb"])):
            lg0 = f["legacy"]
            #   by_subfunc:不同子功能取不同的旧寄存器(gemm 的 k / n);scale:新值 = 旧值 × scale(组数 -> 通道数)
            items = sorted(lg0["by_subfunc"].items()) if "by_subfunc" in lg0 else [(None, lg0)]
            for sfn, lg in items:
                w = lg.get("width", f["width"])
                where = lg.get("where", lg0.get("where"))
                note = ("子功能 %s:" % sfn if sfn else "") + ("× %d " % lg["scale"] if lg.get("scale", 1) != 1 else "")
                #   旧名单独一列:写成「reg39[7:0](`名字`)」的话,markdown 把 `[7:0](...)` 当成链接
                a("| `%s` | 0x%02X%s | %s%sreg%d%s | `%s` |" % (
                    f["name"], off, sl(f) if f["width"] < 32 else "", note, (where + " ") if where else "",
                    lg["reg"], sl({"lsb": lg.get("lsb", 0), "width": w}) if w < 32 else "", lg["name"]))
    v1 = [(f, n, off) for g, n, off, r in group_regs(s) for f in fields_of(r) if f.get("v1")]
    if v1:
        a("")
        a("CSR v1 里的名字(现行名字按矩阵口径,见 docs/算子寄存器-矩阵口径-设计.md):")
        a("")
        a("| 字段 | 新位置 | v1 的名字 |")
        a("|---|---|---|")
        for f, n, off in sorted(v1, key=lambda t: (t[1], t[0]["lsb"])):
            a("| `%s` | 0x%02X%s | %s |" % (f["name"], off, sl(f) if f["width"] < 32 else "", f["v1"]))
    return "\n".join(L) + "\n"


def gen_index(specs):
    """docs/CSR-寄存器表.md:各算子寄存器表的索引 + 所有算子共同的部分。"""
    L = []
    a = L.append
    a("<!-- 本文件由 scripts/gen_csr.py --all 生成,不要手改;`python scripts/gen_csr.py --check` 在 check_all 里守着它不过期。 -->")
    a("# CSR 寄存器表")
    a("")
    a("每个算子的寄存器由一份描述 `scripts/csr/specs/<名字>.json` 定义,`scripts/gen_csr.py` 从它生成 RTL(`<名字>_csr.v`)、")
    a("C 头(`sdk/baremetal/examples/<名字>_csr.h`)和下面链接的寄存器表,三者同源。布局规则见 [算子重构-模板与路线](算子重构-模板与路线.md) §3。")
    a("")
    a("- **地址** = 算子的控制窗口基址 + 偏移。窗口基址 = `0x96000000 + 窗口号 × 0x40000`;窗口号见 GUI 的「地址映射」")
    a("  或 `acc_addr_map.h`(交付 SoC 的默认值由 `models/gen_addr_map.py` 定)。")
    a("- 所有算子的前 5 个寄存器一样:CTRL(0x00,`[0]` start、`[7:4]` subfunc)、STATUS(0x04,`[0]` done、`[1]` err、`[2]` busy、`[3]` berr)、")
    a("  ID(0x08)、CYCLES(0x0C)、FMT(0x10)。done、err、berr 只有下一次 start 清。")
    a("- berr:这次 start 以来,算子的主口收到过 SLVERR / DECERR 的读数据或写响应(包括 done 之后才回来的写响应)。算子照常做完、照常给 done,")
    a("  但这次的结果不可信;固件等到 done 之后要看 berr。")
    a("- 0x14..0x3C 是各算子的只读状态,0x40 / 0x80 / 0xC0 起是 addr / shape / mode 三组配置。")
    a("- 起跑检查不过(子功能 / 格式不在本算子的集合里,或算子自己的配置检查)时不起跑,只置 err、busy 保持 0,")
    a("  所以等 done 的循环要有超时;超时后读 STATUS 看 err。")
    a("- B4 之前的布局(Conv 0..63 / Elementwise 128..191 / Matrix 192..254 三段、各算子自己的启动寄存器)不再支持,")
    a("  旧位置写在各表末尾的「B4 之前的位置」里。")
    a("")
    a("C 里访问:`#include \"acc_csr.h\"`(手写的公共部分,`sdk/baremetal/examples/`),它再 include 全部生成的 `<名字>_csr.h`。")
    a("每个算子有 `<名字>_WR(寄存器, 值)` / `<名字>_RD(寄存器)` / `<名字>_START(子功能)` / `<名字>_DONE()`,")
    a("例如 `GEMM_WR(WT_BASE, w); GEMM_START(GEMM_SUBFUNC_F2W); while (!GEMM_DONE()) ;`。")
    a("多字段寄存器用 `ACC_FLD(<名字>_<字段>, 值)` 拼,FMT 用 `ACC_FMT_WORD(激活, 权重, 输出)`。")
    a("Linux 用户态 `sdk/linux/acc_operator.h` 把同一套宏指到 mmap 出来的窗口上。")
    a("")
    a("| 名字 | 算子 | 编号 | 子功能 | 寄存器表 | RTL |")
    a("|---|---|---|---|---|---|")
    for s in specs:
        nm = name_of(s)
        sfs = ", ".join("%d %s" % (sf["code"], sf["name"]) for sf in s.get("subfuncs", []))
        a("| `%s` | %s | %d | %s | [%s_csr.md](csr/%s_csr.md) | `%s/%s_csr.v` |" % (
            nm, s["op"], OP_CODES[s["op"]], sfs or "-", nm, nm, s.get("rtl_dir", "?"), nm))
    return "\n".join(L) + "\n"


# --------------------------------------------------------------------------- 全部生成 / 核对
def all_specs():
    specs = []
    for p in sorted(glob.glob(os.path.join(SPEC_DIR, "*.json"))):
        s = load_spec(p)
        if name_of(s) + ".json" != os.path.basename(p):
            raise SpecError("%s: 文件名要等于 name(%s.json)" % (p, name_of(s)))
        if not s.get("rtl_dir"):
            raise SpecError("%s: 缺 rtl_dir(生成的 RTL 放哪)" % p)
        specs.append(s)
    return specs


def outputs(specs):
    """[(绝对路径, 内容)]:全部生成物。"""
    out = []
    for s in specs:
        nm = name_of(s)
        out.append((os.path.join(ROOT, s["rtl_dir"], "%s_csr.v" % nm), gen_rtl(s)))
        out.append((os.path.join(C_DIR, "%s_csr.h" % nm), gen_header(s)))
        out.append((os.path.join(MD_DIR, "%s_csr.md" % nm), gen_md(s)))
    out.append((INDEX_MD, gen_index(specs)))
    out.append((os.path.join(C_DIR, "acc_csr_ops.h"), gen_ops_header(specs)))
    return out


def gen_ops_header(specs):
    """acc_csr_ops.h:把全部 <算子>_csr.h 一次 include 进来(acc_csr.h 末尾 include 它)。"""
    L = ["/* acc_csr_ops.h -- 全部算子的寄存器表(由 scripts/gen_csr.py 生成,不要手改)。由 acc_csr.h include。 */",
         "#ifndef ACC_CSR_OPS_H",
         "#define ACC_CSR_OPS_H"]
    L += ['#include "%s_csr.h"' % name_of(s) for s in sorted(specs, key=name_of)]
    L.append("#endif /* ACC_CSR_OPS_H */")
    return "\n".join(L) + "\n"


def main():
    try:                                               # 输出编码要先设:--help 在 parse_args 里就打印,晚了在 cp1252 的管道上会报 UnicodeEncodeError
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    except (AttributeError, ValueError):
        pass
    ap = argparse.ArgumentParser(description="从算子寄存器描述生成 RTL / C 头 / markdown")
    ap.add_argument("spec", nargs="?")
    ap.add_argument("--all", action="store_true", help="生成 scripts/csr/specs/ 下的全部描述")
    ap.add_argument("--check", action="store_true", help="只核对仓库里的生成物是否最新")
    ap.add_argument("--out", help="输出目录(只生成一份时)")
    ap.add_argument("--check-only", action="store_true")
    a = ap.parse_args()
    try:
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    except (AttributeError, ValueError):
        pass
    if a.all or a.check:
        try:
            outs = outputs(all_specs())
        except (SpecError, json.JSONDecodeError, OSError) as e:
            print("❌ %s" % e, file=sys.stderr)
            return 1
        #   公开发行版(有 docs/NOT-IN-RELEASE.txt)不带生成的中文寄存器表(各算子一份,加一份索引):
        #   --check 时这些文档不在就不算过期,单独计数;RTL 和 C 头照常比。内部仓库不受影响。
        release = os.path.isfile(os.path.join(ROOT, "docs", "NOT-IN-RELEASE.txt"))
        stale, n_docs_absent = [], 0
        for p, text in outs:
            old = open(p, encoding="utf-8").read() if os.path.exists(p) else None
            if old == text:
                continue
            if a.check and release and old is None and p.endswith(".md"):
                n_docs_absent += 1
                continue
            if a.check:
                stale.append(os.path.relpath(p, ROOT))
            else:
                os.makedirs(os.path.dirname(p), exist_ok=True)
                with open(p, "w", encoding="utf-8", newline="\n") as f:
                    f.write(text)
                print("wrote", os.path.relpath(p, ROOT))
        if a.check:
            if stale:
                print("❌ 生成物过期(重跑 python scripts/gen_csr.py --all):\n  " + "\n  ".join(stale))
                return 1
            print("OK %d 个生成物都是最新的" % (len(outs) - n_docs_absent)
                  + ("(另有 %d 份生成的寄存器表文档不在这个发行版里)" % n_docs_absent if n_docs_absent else ""))
        return 0
    if not a.spec:
        ap.error("要给描述文件,或者 --all / --check")
    try:
        s = load_spec(a.spec)
    except (SpecError, json.JSONDecodeError, OSError) as e:
        print("❌ %s: %s" % (a.spec, e), file=sys.stderr)
        return 1
    if a.check_only:
        print("OK %s" % a.spec)
        return 0
    if not a.out:
        ap.error("要给 --out 或 --check-only")
    os.makedirs(a.out, exist_ok=True)
    for ext, fn in ((".v", gen_rtl), (".h", gen_header), (".md", gen_md)):
        p = os.path.join(a.out, "%s_csr%s" % (name_of(s), ext))
        with open(p, "w", encoding="utf-8", newline="\n") as f:
            f.write(fn(s))
        print("wrote", p)
    return 0


if __name__ == "__main__":
    sys.exit(main())
