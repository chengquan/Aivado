#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""check_mmcm_divide.py —— MMCM/PLL 的分频档位在硬件上真的合法,且 UART 波特率跟着改了。

为什么有这个守卫(踩坑总账 §9.55):
  顶层档位表里的频率档若对应非法的分频值,综合、实现、时序会**全都正常跑完**,
  然后在最后一步 `write_bitstream` **之前**被挡死(例:`+define+SOC_90MHZ`):

    ERROR: [DRC AVAL-168] MMCM_ADV Phase shift and divide attr checks: The MMCME4_ADV cell
      u_mmcm_soc has a fractional CLKOUT0_DIVIDE_F value (13.333) which is not a multiple
      of the hardware granularity (0.125) and will be adjusted to the nearest supportable value.
    ERROR: [Vivado 12-1345] Error(s) found during DRC. Bitgen not run.

  —— `CLKOUT0_DIVIDE_F` 只能取 **0.125 的整数倍**,13.333 是**非法值**。
  代价是几小时机时换回一份没有 bit 的报告。这类错误的特点:
    ① 前面每一步都"成功",错误在流程最末端才出现;
    ② 只影响没人走过的档位 —— 靠"默认档能跑"发现不了。

另一条(顶层注释里本来就写了「否则串口全乱码」):
  换档必须同时改 `UART_BIT_DIV`。☆它是**纯综合期 RTL define,固件不读它**
  (全仓 `*.c/*.h` 零命中;交付清单 firmware_build 里那个 `-DUART_BIT_DIV=99`
   是死 define)—— 所以**换频率不必重编固件**,只要 build 脚本里这一对是配套的。
  这里把 build 脚本里成对出现的 `SOC_*MHZ` 与 `UART_BIT_DIV=` 交叉核一遍。

三条判据:
  ① 每个 `CLKOUT*_DIVIDE_F` 档位值都是 0.125 的整数倍,且落在 MMCME4 的 1.000~128.000 内;
  ② 档位名字与它算出来的频率相符(`SOC_90MHZ` 不能其实是 80MHz),容差 2%;
  ③ 每份 build 脚本里 `SOC_<N>MHZ` 配的 `UART_BIT_DIV` == round(f / 1Mbaud) − 1。
  ④ **实际落地**的时钟与波特率配套 —— 含「脚本什么都不传、靠两边默认值」那条路径。
     ③ 只看「两个 define 都写了」的脚本(`if not socs: continue`),看不见靠默认值的路径:
     改**共享的** uart_lite.v 默认 BIT_DIV 时,靠默认值的板(如 Genesys2 stage2)波特率会无声改变。
     改共享默认值 = 改所有没显式传值的调用方。
     判据 = 「clk/(BIT_DIV+1) 必须落在 **标准波特率 或 该 build 脚本同目录下的
     上位机工具声明的 --baud 默认值** 的 2% 内」。
     ⚠ 不能只认「标准波特率」:**250 kbaud 也是可用速率** —— isa28 链路就跑在它上面并上过硅
     (board_isa28_test.py 的 `--baud` 默认 250000)。只认标准档会把这条链路判成坏的。
     按目录配对则跟着仓库布局自动走,不用谁维护一张表。
  ⑤ 脚本里的 `SOC_*MHZ` 必须在**它自己 -top 的那个顶层**里有 ifdef 分支。
  ⑥ **上位机工具的默认波特率** == 板级脚本真能产出的那几个之一。
     ④⑤ 管的是板子这一侧,主机用什么速率在它们视野之外 —— 而一条链两头都要对。
     例:上位机工具 `--baud` 默认与板子实际波特率(1M)不一致时,不带 `--baud` 跑
     一个字节都对不上,症状是「收不到回应」,最像板子坏了。
     ③ 的 `tier_mhz` 是所有顶层共用的字典、按宏名索引 ⇒ Genesys2 写 `SOC_100MHZ`
     会查到 ZCU102 的频率而判「配套」,实际那宏在它顶层**不存在**、被静默忽略。
"""
import io
import os
import re
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

GRANULARITY = 0.125          # MMCME4 CLKOUTn_DIVIDE_F 的硬件粒度
DIV_F_MIN, DIV_F_MAX = 1.0, 128.0
NAME_TOL = 0.02              # 档位名 vs 实际频率的容差
BAUD = 1.0e6                 # 板上串口固定 1M baud(host 侧 send_image.py --baud 1000000)

#   档位表所在的顶层(每个都带 `ifdef SOC_*MHZ` -> `define SOC_CLK_DIV`)
RE_TIER = re.compile(r"`ifdef\s+(SOC_\w+)\s*\n\s*`define\s+SOC_CLK_DIV\s+([\d.]+)"
                     r"|`elsif\s+(SOC_\w+)\s*\n\s*`define\s+SOC_CLK_DIV\s+([\d.]+)")
RE_MULT = re.compile(r"\.CLKFBOUT_MULT_F\s*\(\s*([\d.]+)")
RE_PERIOD = re.compile(r"\.CLKIN1_PERIOD\s*\(\s*([\d.]+)")
RE_DIVCLK = re.compile(r"\.DIVCLK_DIVIDE\s*\(\s*(\d+)")
#   直接写成字面量的 *_DIVIDE_F(不经宏)
RE_LITERAL_F = re.compile(r"\.(CLKOUT\d_DIVIDE_F)\s*\(\s*([\d.]+)\s*\)")
#   build 脚本里的成对 define
RE_SOC_DEF = re.compile(r"-verilog_define\s+(SOC_\w+MHZ)")
RE_UART_DEF = re.compile(r"-verilog_define\s+UART_BIT_DIV=(\d+)")
#   判据⑥用:哪些 tcl 真会出 bit
RE_BIT_STREAM = re.compile(r"^\s*write_bitstream", re.M)


def is_multiple(v, step):
    """v 是不是 step 的整数倍(按 1e-9 容差,避开二进制浮点的毛刺)。"""
    return abs(v / step - round(v / step)) < 1e-9


def tier_name_mhz(name):
    """从档位名里抠出它自称的频率;抠不出来返回 None(如 SOC_CLK_DIV 直设)。"""
    m = re.search(r"SOC_(\d+)MHZ", name)
    return float(m.group(1)) if m else None


def find_tops():
    out = []
    for base in ("fpga", "src"):
        d = os.path.join(ROOT, base)
        for dp, _dn, fn in os.walk(d):
            for f in fn:
                if not f.endswith(".v"):
                    continue
                p = os.path.join(dp, f)
                s = io.open(p, encoding="utf-8", errors="replace").read()
                if "SOC_CLK_DIV" in s or "_DIVIDE_F" in s:
                    out.append((os.path.relpath(p, ROOT).replace("\\", "/"), s))
    return out


#   ---- ④⑤ 实际落地的时钟/波特率(含"靠默认值"的路径)----
#   ④⑤ 补的是判据③ 的两个盲区:
#     盲区一:③ 开头 `if not socs: continue` —— **一个档位宏都不传**的脚本被整份跳过。
#       Genesys2 的 stage2 正是如此(靠顶层默认 25MHz + uart_lite 默认 BIT_DIV,
#       fpga/genesys2/README.md:18 记的是 25MHz/1M baud)。**共享**默认 BIT_DIV 一改,
#       它的波特率就无声改变,③ 看不见。**改共享默认值 = 改所有没显式传值的调用方**。
#     盲区二:`tier_mhz` 是所有顶层**共用**的字典、按宏名索引 ⇒ Genesys2 的脚本写
#       `SOC_100MHZ`(它顶层没有这一档)会查到 ZCU102 那份频率而判"配套",
#       实际是被静默忽略、时钟留在 25MHz、波特率差 4 倍。
STD_BAUDS = (9600, 19200, 38400, 57600, 115200, 230400, 460800,
             921600, 1000000, 1500000, 2000000, 3000000)
BAUD_TOL = 0.02          # 落在标准档 2% 内才算"host 打得开"


def _tracked(pathspec):
    """只看**入库**的文件,同 check_axi_param_consistency._tracked_tcls:
    开发机的 fpga/ 下有大量 Vivado 生成物和旧导出残留(gitignore 或未入库),
    用 glob / os.walk 扫磁盘会让判据**随机器而变**,还会被本地残留(如未入库的旧导出树)假报。"""
    import subprocess
    out = subprocess.run(["git", "-c", "core.quotepath=false", "ls-files", "--", pathspec],
                         cwd=ROOT, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
    if out.returncode != 0:
        return []
    return sorted(l for l in out.stdout.decode("utf-8", "replace").splitlines() if l.strip())


def _top_sources():
    """模块名 -> 源码路径(只收**入库**的板级顶层;文件名即模块名是本仓库的约定)。
    ⚠ 必须只取入库的:同名顶层在旧导出残留里还有副本,os.walk 的顺序一变
      就可能把"那块板的顶层"解析成一份过时拷贝 —— 判据会悄悄算错频率。"""
    out = {}
    for rel in _tracked("fpga/*.v"):
        b = os.path.basename(rel)
        out.setdefault(b[:-2], os.path.join(ROOT, rel))
    return out


def _uart_default_bitdiv():
    """uart_lite.v 里 `ifdef UART_BIT_DIV 的 `else 分支默认值 —— 从 RTL 读,别写死。"""
    p = os.path.join(ROOT, "src", "soc", "uart_lite.v")
    try:
        s = io.open(p, encoding="utf-8", errors="replace").read()
    except OSError:
        return None
    m = re.search(r"`ifdef\s+UART_BIT_DIV.*?`else\s*\n\s*localparam\s+BIT_DIV\s*=\s*"
                  r"(?:32'd)?(\d+)", s, re.S)
    return int(m.group(1)) if m else None


def _tiers_of(src):
    """顶层源码 -> ({档位宏: MHz}, 默认档 MHz)。没有档位链时用字面量 CLKOUT0_DIVIDE_F。"""
    mult, period = RE_MULT.search(src), RE_PERIOD.search(src)
    if not (mult and period):
        return {}, None
    dv = RE_DIVCLK.search(src)
    vco = 1000.0 / float(period.group(1)) * float(mult.group(1)) / (int(dv.group(1)) if dv else 1)
    tiers = {}
    for m in re.finditer(r"`(?:ifdef|elsif)\s+(SOC_\w+)\s*\n\s*`define\s+SOC_CLK_DIV\s+([\d.]+)",
                         src):
        tiers[m.group(1)] = vco / float(m.group(2))
    m_else = re.search(r"`else\s*\n\s*`define\s+SOC_CLK_DIV\s+([\d.]+)", src)
    dflt = vco / float(m_else.group(1)) if m_else else None
    if not tiers and dflt is None:        # 固定分频(如 stage1 顶层直接写 20.000)
        m_lit = re.search(r"\.CLKOUT0_DIVIDE_F\s*\(\s*([\d.]+)\s*\)", src)
        if m_lit and not m_lit.group(1).startswith("`"):
            dflt = vco / float(m_lit.group(1))
    return tiers, dflt


def _sibling_host_bauds(rel):
    """build 脚本**同目录**下的 .py 声明了哪些 --baud 默认值。

    ★为什么按目录配对、而不是手写一张配对表:一条流程的 build 脚本和它的上位机工具
      本来就放在一起(`scripts/build_stage2.tcl` ↔ `scripts/send_image.py`;
      `scripts/isa28/build_stage2_isa28.tcl` ↔ `scripts/isa28/board_isa28_test.py`),
      按目录取就自动跟着仓库布局走,不用谁去维护。
    ★为什么需要它:判据④ 若只认「标准波特率」,而 **250 kbaud 是可用速率**,
      isa28 那条链路真的跑在它上面并上过硅 —— 原判据会把它判成坏的(前提错了)。
    """
    import re as _re
    d = os.path.dirname(rel)
    out = set()
    for q in _tracked(d + "/*.py") if d else []:
        if os.path.dirname(q) != d:
            continue
        try:
            src = io.open(os.path.join(ROOT, q), encoding="utf-8", errors="replace").read()
        except OSError:
            continue
        for m in _re.finditer(r'add_argument\(\s*"--baud"[^)]*?default\s*=\s*(\d+)',
                              src, _re.S):
            out.add(int(m.group(1)))
    return out


def check_effective_baud():
    """返回 (问题列表, 核过的脚本数)。"""
    probs, n = [], 0
    tops = _top_sources()
    dflt_bd = _uart_default_bitdiv()
    if dflt_bd is None:
        return ["判据④本身失效:读不出 src/soc/uart_lite.v 的 BIT_DIV 默认值"], 0
    for rel in _tracked("fpga/*.tcl"):
            p = os.path.join(ROOT, rel)
            src = io.open(p, encoding="utf-8", errors="replace").read()
            m = re.search(r"^synth_design\b[^\n]*?-top\s+(\S+)", src, re.M)
            if not m:
                continue
            topname = m.group(1).lstrip("$")
            if topname not in tops:
                continue                      # OOC 算子综合等,没有板级顶层
            tsrc = io.open(tops[topname], encoding="utf-8", errors="replace").read()
            tiers, dflt = _tiers_of(tsrc)
            if not tiers and dflt is None:
                continue                      # 顶层没有可解析的 MMCM
            socs = RE_SOC_DEF.findall(src)
            #   ⑤ 档位宏必须在**这个顶层**里存在,否则会被静默忽略
            for sc in sorted(set(socs)):
                if tiers and sc not in tiers:
                    probs.append(
                        "%s: 传了 %s,但它的顶层 %s **没有这一档**(只有 %s)—— "
                        "宏会被**静默忽略**、时钟留在默认 %.2fMHz,而 UART_BIT_DIV 却生效 ⇒ 波特率错配。"
                        "别把另一块板的档位抄过来。"
                        % (rel, sc, topname, "/".join(sorted(tiers)), dflt or 0))
            f_mhz = tiers.get(socs[0]) if (socs and socs[0] in tiers) else dflt
            if not f_mhz:
                continue
            uarts = RE_UART_DEF.findall(src)
            bd = int(uarts[0]) if uarts else dflt_bd
            baud = f_mhz * 1e6 / (bd + 1)
            #   可接受集合 = 标准档 + **同目录宿主工具声明的**(见 _sibling_host_bauds)
            cand = set(STD_BAUDS) | _sibling_host_bauds(rel)
            near = min(cand, key=lambda b: abs(baud - b))
            n += 1
            if abs(baud - near) / near > BAUD_TOL:
                probs.append(
                    "%s: 落地时钟 %.2fMHz %s,BIT_DIV=%d %s ⇒ 波特率 %.0f —— "
                    "**既不在标准档、也不是同目录宿主工具声明的那个**"
                    "(容差 %.0f%%;最近的候选是 %d,差 %.0f%%)。"
                    "时钟与波特率是成对的量:要么两条都显式传,要么确认两边默认值是配套的。"
                    % (rel, f_mhz,
                       ("(脚本传 %s)" % socs[0]) if socs else "(**脚本没传档位宏,用顶层默认**)",
                       bd, "(脚本传的)" if uarts else "(**脚本没传,用 uart_lite.v 默认**)",
                       baud, 100 * BAUD_TOL, near, 100.0 * abs(baud - near) / near))
    return probs, n


def check_host_baud():
    """判据⑥:上位机工具的**默认**波特率,必须是板级 build 脚本真能产出的那几个之一。

    防的问题:上位机工具(如 `fpga/genesys2/scripts/send_image.py`)的 `--baud` 默认值与
      板子实际波特率(**1M baud**)不一致时,照着「python send_image.py --port COMx --test ...」
      不带 `--baud` 跑,一个字节都对不上,而症状是「收不到回应」—— 最像板子坏了,实际是主机速率错。
    为什么判据④⑤ 抓不到它:那两条管的是**板子这一侧**(时钟档 vs BIT_DIV),
      主机用什么速率完全在它们视野之外。**一条链两头都要对,守卫就得两头都查。**
    判据取"必须落在板级脚本真能产出的波特率集合里",而不是写死 1000000 ——
      这样换时钟档时它跟着动,不会变成又一个要人手维护的常数。
    """
    import re as _re
    probs = []
    #   板子那边能产出的波特率集合(复用判据④的算法)
    tops = _top_sources()
    dflt_bd = _uart_default_bitdiv()
    bauds = set()
    for rel in _tracked("fpga/*.tcl"):
        try:
            src = io.open(os.path.join(ROOT, rel), encoding="utf-8", errors="replace").read()
        except OSError:
            continue
        if not RE_BIT_STREAM.search(src):
            continue
        m = _re.search(r"^synth_design\b[^\n]*?-top\s+(\S+)", src, _re.M)
        if not m:
            continue
        top = m.group(1).lstrip("$")
        if top not in tops:
            continue
        tsrc = io.open(tops[top], encoding="utf-8", errors="replace").read()
        tiers, dflt = _tiers_of(tsrc)
        socs = RE_SOC_DEF.findall(src)
        f = tiers.get(socs[0]) if (socs and socs[0] in tiers) else dflt
        if not f:
            continue
        uarts = RE_UART_DEF.findall(src)
        bd = int(uarts[0]) if uarts else dflt_bd
        bauds.add(int(round(f * 1e6 / (bd + 1))))
    if not bauds:
        return ["判据⑥本身失效:一个板级波特率都算不出来"], 0
    #   主机那边的默认值
    n = 0
    for rel in _tracked("fpga/*.py") + _tracked("scripts/*.py"):
        try:
            src = io.open(os.path.join(ROOT, rel), encoding="utf-8", errors="replace").read()
        except OSError:
            continue
        for m in _re.finditer(r'add_argument\(\s*"--baud"[^)]*?default\s*=\s*(\d+)', src, _re.S):
            n += 1
            host = int(m.group(1))
            ok = any(abs(host - b) / float(b) <= 0.02 for b in bauds)
            if not ok:
                probs.append(
                    "%s 的 --baud 默认 %d,而板级脚本能产出的只有 %s —— "
                    "不带 --baud 跑就对不上,而症状是「收不到回应」,最像板子坏了"
                    % (rel, host, sorted(bauds)))
    return probs, n


def main():
    try:                    # Windows 控制台默认 cp1252,不转 utf-8 会在打印中文时炸
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    except (AttributeError, ValueError):
        pass
    bad, notes = [], []
    tops = find_tops()
    if not tops:
        print("[ERR] 一个带 MMCM 档位表的顶层都没找到 —— 判据本身失效了")
        return 1

    #   档位 -> 频率,用于第 ③ 条交叉核对
    tier_mhz = {}

    for rel, s in tops:
        mult = RE_MULT.search(s)
        period = RE_PERIOD.search(s)
        divclk = RE_DIVCLK.search(s)
        vco = None
        if mult and period:
            dv = int(divclk.group(1)) if divclk else 1
            vco = 1000.0 / float(period.group(1)) * float(mult.group(1)) / dv

        tiers = []
        for m in RE_TIER.finditer(s):
            name = m.group(1) or m.group(3)
            val = float(m.group(2) or m.group(4))
            tiers.append((name, val))
        for m in RE_LITERAL_F.finditer(s):
            if not m.group(2).startswith("`"):
                tiers.append(("<%s 字面量>" % m.group(1), float(m.group(2))))

        if not tiers:
            continue
        notes.append("%s: VCO=%s MHz,%d 个档位" %
                     (rel, ("%.2f" % vco) if vco else "?", len(tiers)))

        for name, val in tiers:
            #   ① 硬件粒度
            if not is_multiple(val, GRANULARITY):
                bad.append("%s: %s 的分频值 %s **不是 %s 的整数倍** —— "
                           "会在 write_bitstream 前被 DRC AVAL-168 挡死(合法邻值 %.3f / %.3f)"
                           % (rel, name, val, GRANULARITY,
                              (val // GRANULARITY) * GRANULARITY,
                              (val // GRANULARITY + 1) * GRANULARITY))
            if not (DIV_F_MIN <= val <= DIV_F_MAX):
                bad.append("%s: %s 的分频值 %s 超出 MMCME4 的 %.3f~%.3f"
                           % (rel, name, val, DIV_F_MIN, DIV_F_MAX))
            #   ② 档位名 vs 实际频率
            if vco:
                f = vco / val
                want = tier_name_mhz(name)
                if want is not None:
                    tier_mhz[name] = f
                    if abs(f - want) / want > NAME_TOL:
                        bad.append("%s: %s 算出来是 %.2f MHz,与名字差 %.1f%%(>%.0f%%)—— "
                                   "名字会骗人" % (rel, name, f,
                                                  100.0 * abs(f - want) / want, 100 * NAME_TOL))

    #   ③ build 脚本里 SOC 档与 UART_BIT_DIV 配套
    scanned = 0
    for dp, _dn, fn in os.walk(os.path.join(ROOT, "fpga")):
        for f in fn:
            if not f.endswith(".tcl"):
                continue
            p = os.path.join(dp, f)
            s = io.open(p, encoding="utf-8", errors="replace").read()
            socs = RE_SOC_DEF.findall(s)
            uarts = RE_UART_DEF.findall(s)
            if not socs:
                continue
            rel = os.path.relpath(p, ROOT).replace("\\", "/")
            soc = socs[0]
            if len(set(socs)) > 1:
                bad.append("%s: 同一份脚本里出现多个 SOC 时钟档 %s" % (rel, sorted(set(socs))))
                continue
            f_mhz = tier_mhz.get(soc)
            if f_mhz is None:
                bad.append("%s: 用了 %s,但顶层档位表里没有这一档(或它的频率算不出来)"
                           % (rel, soc))
                continue
            scanned += 1
            want = int(round(f_mhz * 1e6 / BAUD)) - 1
            if not uarts:
                bad.append("%s: 用了 %s(%.2f MHz)却**没有** UART_BIT_DIV —— "
                           "顶层注释明写「否则串口全乱码」,应为 %d" % (rel, soc, f_mhz, want))
            elif int(uarts[0]) != want:
                bad.append("%s: %s 是 %.2f MHz ⇒ UART_BIT_DIV 应为 %d,脚本里写的是 %s "
                           "(误差 %.1f%%,串口会乱码)"
                           % (rel, soc, f_mhz, want, uarts[0],
                              100.0 * abs(int(uarts[0]) + 1 - f_mhz) / f_mhz))

    #   ④⑤ 实际落地的时钟/波特率(含靠默认值的路径)+ 档位宏跨板串台
    probs4, n4 = check_effective_baud()
    bad.extend(probs4)
    notes.append("判据④:核过 %d 份板级 synth 脚本的**落地**时钟/波特率配套" % n4)
    #   ⑥ 主机那头的默认波特率(判据④⑤ 只管板子这头)
    probs6, n6 = check_host_baud()
    bad.extend(probs6)
    notes.append("判据⑥:核过 %d 处上位机 --baud 默认值 vs 板子能产出的波特率" % n6)

    for n in notes:
        print("  " + n)
    print("  build 脚本里核了 %d 份 SOC 档 <-> UART_BIT_DIV 配对" % scanned)
    if scanned == 0:
        print("[ERR] 一份都没核到 —— 正则与脚本写法脱节了,判据失效")
        return 1
    if bad:
        print("\n[FAIL] %d 个问题:" % len(bad))
        for b in bad:
            print("  - " + b)
        return 1
    print("\n[PASS] 所有 MMCM 分频档位都是 %s 的整数倍、名字与频率相符,"
          "且 UART_BIT_DIV 都配套" % GRANULARITY)
    return 0


if __name__ == "__main__":
    import aivado_io
    aivado_io.usage_if_help(__doc__, __file__)   # -h / --help:只印用法,不开跑
    sys.exit(main())
