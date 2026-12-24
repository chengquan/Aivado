#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""check_export_hp_ports.py —— 导出工程的板级脚本和读通路宏要的 HP 口对得上;仓库里的 Tcl 脚本都完整(静态检查,不跑 Vivado)。

    python scripts/check_export_hp_ports.py

为什么要有这个:读通路 512 位(两条 256 位链走 HP2 / HP3)和「矩阵权重单走 HP3」靠两样东西一起成立 ——
  板级顶层 zcu102_top_psonly.v 按宏(ACC_MX_RD512 / ACC_WT_HP3)把链接到 ps_sys_wrapper 的 S_AXI_HP2 / HP3_FPD_0,
  块设计里也要真开这几个口(主仓库 fpga/zcu102_psddr/build_ps_common.tcl 认入口设的 MX_HP23 / WT_HP3)。
  导出工程自带的纯 PS 脚本原来只开 HP0:宏写进去了、口没开,这颗 bit 建不出来(wrapper 上没有那几个端口)。2026-12-09 补上;这里守住它。
  (同一天 PL DDR4 平台删了:fpga/zcu102/scripts/build_stage2.tcl 本身就是纯 PS 版,导出器把「# @HP_PORTS@」那一行
  换成宏集要开的 HP 口 —— gui/export_project.py 的 _finish_stage2_ps_zcu102;以前的 MEM=pl / build_stage2_ps.tcl 派生都没了。)

查什么:
  ① 几种宏集(256 / ACC_MX_RD512 / ACC_WT_HP3 / ACC_RD512 / 两个都要 HP3)走一遍真的导出代码
     (把仓库里的 fpga/zcu102/scripts/build_stage2.tcl 和纯 PS 顶层拷到临时目录,_patch_stage2_defines 打宏,
     _finish_stage2_ps_zcu102 换掉 HP 口占位行):宏进了 synth_design,块设计开的 HP 口不多不少,
     设置和主仓库 build_ps_common.tcl 的那几行逐字一样;两个都要 HP3 → 拒绝;ACC_RD512 而顶层还不认它 → 生成的脚本停下。
  ② 顶层里每个宏的 `ifdef 段确实把那几个口接到 ps_sys_wrapper 上(S_AXI_HP<n>_FPD_0_*);要 HP2 / HP3 的宏先经 acc_rd512.vh 推成
     平台总开关 ACC_RD512,接线在 `ifdef ACC_RD512 段(tracker 39);两项反向对照。
  ③ DSE 导出 Qwen MXINT8 的宏集(dse_to_build.build_config)要的就是 HP2 / HP3;2026-12-09 起 GPT-2 FP16(GEMM 512)、ResNet-20(卷积 512)
     也要 HP2 / HP3,DeiT FP16 只用 HP0。
  ④ 只有纯 PS 平台(PL DDR4 平台 2026-12-09 删了):仓库里的 build_stage2.tcl 顶层是 zcu102_top_psonly、正好一行 HP 口占位;
     导出器不再认 mem / MEM_CHOICES / pl_refusal;导出的 run_stage2.sh 没有 MEM、读 build_stage2.tcl、出 zcu102_ps.bit;
     图形界面 DRAM 节点没有 mem_board,老工程文件里的 mem_board 打开时丢掉(不然 NodeGraphQt 报 No property、整个工程打不开);
     反向对照:占位行没了 → 导出器说明、不开口。
  ⑤ 仓库里跟踪的每一份 .tcl(fpga/ 下的全在内)和导出器打好宏的板级脚本都是完整的 Tcl 脚本(tclsh 的 `info complete`):
     2026-12-08 加 WT_HP3 那一段时删掉了 build_ps_common.tcl 里 MX_HP23 段的右括号,整份 source 不进来,所有纯 PS 的 bit 都建不了。
     没有 tclsh 时这一节 SKIP(不拿数大括号顶替:注释和字符串里的大括号会误报)。
  ⑥ 窄平台 64 位(tracker 27):顶层 g_hp64 用 axi_width_resizer 64 → 128 再接 HP0;DW 宏 TS_WIDE / TS_DW64 / 缺省;
     DSE 导出 ResNet-20 8×8 带 TS_DW64;run_stage2.sh 按 TS_DW64 打 64 位启动 ROM;build_ps_common.tcl 的 ROM_DW 和
     repack_loader_hex(在 tclsh 里真跑一遍 64 / 128,和 hex32wide.py 的规矩逐条目比);研究入口 build_cnn_pso_p8w64.tcl 在。
看不见什么:Vivado 真的综合 / 布线 / 上板(coordinator 的统一重建那一轮建一颗导出的 512 工程验)。
退出码:0 = 通过,1 = 有不对的。
"""
import io
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(ROOT, "gui"))
sys.path.insert(0, os.path.join(ROOT, "models"))
import export_project as ep  # noqa: E402

BAD = []


def check(cond, msg):
    print(("  ok   " if cond else "  ★错 ") + msg)
    if not cond:
        BAD.append(msg)


def derive(defines, top_text=None, stage2_text=None, log=None):
    """临时目录里走一遍真的导出代码,返回打好宏、开好 HP 口的 build_stage2.tcl 正文(出错返回异常)。"""
    tmp = tempfile.mkdtemp(prefix="hp_ports_")
    try:
        sd = os.path.join(tmp, "fpga", "zcu102", "scripts")
        os.makedirs(sd)
        if stage2_text is None:
            shutil.copyfile(os.path.join(ROOT, "fpga", "zcu102", "scripts", "build_stage2.tcl"), os.path.join(sd, "build_stage2.tcl"))
        else:
            io.open(os.path.join(sd, "build_stage2.tcl"), "w", encoding="utf-8").write(stage2_text)
        pd = os.path.join(tmp, "fpga", "zcu102", "psonly")
        os.makedirs(pd)
        src_top = os.path.join(ROOT, "fpga", "zcu102_psddr", "fpga_rtl_psonly", "zcu102_top_psonly.v")
        if top_text is None:
            shutil.copyfile(src_top, os.path.join(pd, "zcu102_top_psonly.v"))
        else:
            io.open(os.path.join(pd, "zcu102_top_psonly.v"), "w", encoding="utf-8").write(top_text)
        log = [] if log is None else log
        ep._patch_stage2_defines(tmp, list(defines), log.append)
        ep._finish_stage2_ps_zcu102(tmp, log.append)
        return io.open(os.path.join(sd, "build_stage2.tcl"), encoding="utf-8").read()
    except Exception as e:      # 拒绝(两个都要 HP3)走这条
        return e
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


def opened_ports(tcl):
    """块设计里开了哪些 HP 口(除 HP0):看 S_AXI_HP<n>_FPD 做成外部口的那几行。"""
    return sorted({int(n) for n in re.findall(r"make_bd_intf_pins_external \[get_bd_intf_pins zynq_ps/S_AXI_HP(\d)_FPD\]", tcl)} - {0})


def find_tclsh():
    """tclsh:PATH 里的,或 Git for Windows 自带的(mingw64/bin;check_all 从 PowerShell 跑时 PATH 里通常没有它)。"""
    for n in ("tclsh", "tclsh86", "tclsh8.6"):
        p = shutil.which(n)
        if p:
            return p
    git = shutil.which("git")
    if git:
        base = os.path.dirname(os.path.dirname(os.path.realpath(git)))
        for d in (os.path.join(base, "mingw64", "bin"), os.path.join(base, "usr", "bin")):
            for n in ("tclsh.exe", "tclsh86.exe", "tclsh8.6.exe"):
                if os.path.exists(os.path.join(d, n)):
                    return os.path.join(d, n)
    return None


def tcl_incomplete(tclsh, paths):
    """这些 Tcl 文件里 `info complete` 不认的(返回列表);tclsh 跑不起来抛 RuntimeError。"""
    lst = tempfile.NamedTemporaryFile("w", suffix=".txt", delete=False, encoding="utf-8")
    lst.write("\n".join(p.replace("\\", "/") for p in paths))
    lst.close()
    prog = ("set l [open {%s}]; fconfigure $l -encoding utf-8\n"
            "foreach p [split [string trim [read $l]] \"\\n\"] {\n"
            "  set f [open $p]; fconfigure $f -encoding utf-8; set s [read $f]; close $f\n"
            "  if {![info complete $s]} { puts \"INCOMPLETE $p\" }\n"
            "}\nputs DONE\n") % lst.name.replace("\\", "/")
    try:
        r = subprocess.run([tclsh], input=prog, capture_output=True, text=True, encoding="utf-8")
    finally:
        os.unlink(lst.name)
    if "DONE" not in r.stdout:
        raise RuntimeError(r.stderr.strip() or r.stdout.strip())
    return [ln[len("INCOMPLETE "):] for ln in r.stdout.splitlines() if ln.startswith("INCOMPLETE ")]


def main():
    base = ["DRAM_WIDE", "TS_WIDE", "TOUT_T16", "ACC_MAXI_DW=256", "SOC_100MHZ", "UART_BIT_DIV=99"]
    common = io.open(os.path.join(ROOT, "fpga", "zcu102_psddr", "build_ps_common.tcl"), encoding="utf-8").read()
    top = io.open(os.path.join(ROOT, "fpga", "zcu102_psddr", "fpga_rtl_psonly", "zcu102_top_psonly.v"), encoding="utf-8").read()
    derived = {}      # 名字 -> 打好宏的 build_stage2.tcl 正文,⑤ 再查它们完不完整

    print("--- ① 导出代码打好宏的纯 PS 脚本:宏 → HP 口")
    for name, extra, want in (("256 位(交付的 CNN / LLM)", [], []),
                              ("MX 读口 512(ACC_MX_RD512)", ["ACC_MX_OP", "MX_RD_DW=512", "ACC_MX_RD512"], [2, 3]),
                              ("矩阵权重单走 HP3(ACC_WT_HP3)", ["ACC_WT_HP3"], [3])):
        t = derive(base + extra)
        if isinstance(t, Exception) or not t:
            check(False, "%s:没写出 build_stage2.tcl(%s)" % (name, t))
            continue
        derived[name] = t
        syn = ep.stage2_synth_defines(t)
        check(all(d in syn for d in extra), "%s:宏都进了 synth_design(%s)" % (name, " ".join(extra) or "-"))
        check(opened_ports(t) == want, "%s:块设计另开 %s(得 %s)" % (name, want or "无", opened_ports(t)))
        if want:
            gp = {2: 4, 3: 5}
            for p in want:
                key = "CONFIG.PSU__USE__S_AXI_GP%d {1} CONFIG.PSU__SAXIGP%d__DATA_WIDTH {128}" % (gp[p], gp[p])
                check(key in t and key in common, "%s:HP%d 的设置「%s」和主仓库 build_ps_common.tcl 一样" % (name, p, key))
                check("make_bd_pins_external      [get_bd_pins zynq_ps/saxihp%d_fpd_aclk]" % p in t, "%s:HP%d 的时钟脚做成外部口" % (name, p))
            check("assign_bd_address" in t, "%s:开了口之后 assign_bd_address" % name)
            #   开口那几行在 validate / 生成 wrapper 之前,psu_init.tcl 从同一个块设计导出(上板时 program_ps.tcl 用它)
            i_open = t.find("S_AXI_HP%d_FPD]" % want[0])
            check(0 <= i_open < t.find("\nvalidate_bd_design") < t.find("\nmake_wrapper ") < t.find("./psu_init.tcl; puts"),
                  "%s:开口在 validate_bd_design / make_wrapper 之前,psu_init.tcl 跟着这个块设计导出" % name)
            check("u_cdc256_mx" in t and "u_cdc256_hp3" in t, "%s:Pblock 连同 HP2 / HP3 那几条链一起圈(同主仓库)" % name)
    t = derive(base + ["ACC_MX_RD512", "ACC_WT_HP3"])
    check(isinstance(t, ValueError), "ACC_MX_RD512 + ACC_WT_HP3:两个都要 HP3,导出时拒绝(得 %r)" % (type(t).__name__,))
    t = derive(base + ["ACC_RD512", "GEMM_WT_RD_DW=512"], top_text=top)
    if "ACC_RD512" in top:
        check(not isinstance(t, Exception) and opened_ports(t) == [2, 3] and "ERROR: 宏集里有 ACC_RD512" not in t,
              "ACC_RD512:顶层已经认它,块设计开 HP2 / HP3")
    else:
        check(not isinstance(t, Exception) and opened_ports(t) == [2, 3] and "ERROR: 宏集里有 ACC_RD512" in t,
              "ACC_RD512:块设计开 HP2 / HP3;顶层还没有那段接线(RTL 在 gemm-rd512 / conv-rd512),生成的脚本先停下说明,不建悬空的 bit")
    if not isinstance(t, Exception):
        derived["ACC_RD512"] = t
    t2 = derive(base + ["ACC_RD512"], top_text=top + "\n// `ifdef ACC_RD512 (stand-in)\n")
    check(not isinstance(t2, Exception) and "ERROR: 宏集里有 ACC_RD512" not in t2, "ACC_RD512:顶层认它以后,脚本不再停")

    print("--- ② 板级顶层:每个宏的 `ifdef 段把那几个口接到 ps_sys_wrapper 上")
    #   512 位读口的接线在顶层只认平台总开关 ACC_RD512(gemm-rd512 起;以前是 ACC_MX_RD512 段)。各算子自己的宏
    #     (ACC_MX_RD512 / ACC_GEMM_WT_RD512 / ACC_CONV_WT_RD512)在 src/operator/common/acc_rd512.vh 里推出 ACC_RD512,
    #     顶层要先 include 它。所以对每个要 HP2 / HP3 的宏:它自己就是 ACC_RD512,或 acc_rd512.vh 里有它 → ACC_RD512 的推导,
    #     再到 ACC_RD512 的段里找接线(tracker 39:改名之后这里还在找 `ifdef ACC_MX_RD512 段,误报)。
    vh = io.open(os.path.join(ROOT, "src", "operator", "common", "acc_rd512.vh"), encoding="utf-8").read()

    def derives_rd512(m, vh_text):
        return m == "ACC_RD512" or re.search(r"`ifdef %s\b\s*`ifndef ACC_RD512\s*`define ACC_RD512\b" % m, vh_text) is not None

    def wired(macro, p, top_text):
        segs = re.findall(r"`ifdef %s\b(.*?)`endif" % macro, top_text, re.S)
        return any(".S_AXI_HP%d_FPD_0_araddr" % p in s for s in segs) and any(".S_AXI_HP%d_FPD_0_rdata" % p in s for s in segs)

    i_inc = top.find('`include "acc_rd512.vh"')
    i_use = top.find("`ifdef ACC_RD512")
    check(0 <= i_inc < i_use, "顶层先 include acc_rd512.vh,再用 ACC_RD512(否则只开 ACC_MX_RD512 时 ACC_RD512 的段不进来)")
    for macro, ports in sorted(ep.HP_PORTS_OF_MACRO.items()):
        seg = macro
        if ports == (2, 3):
            check(derives_rd512(macro, vh), "%s:acc_rd512.vh 把它推成平台总开关 ACC_RD512" % macro)
            seg = "ACC_RD512"
        for p in ports:
            check(wired(seg, p, top), "%s:顶层(`ifdef %s 段)把 S_AXI_HP%d_FPD_0 的读通道接到 ps_sys_wrapper" % (macro, seg, p))
    #   反向对照:推导删掉 / 段里的 HP2 接线删掉,上面两条都要报
    check(not derives_rd512("ACC_MX_RD512", vh.replace("`ifdef ACC_MX_RD512", "`ifdef ACC_MX_RD512_GONE")),
          "反向对照:acc_rd512.vh 里没有 ACC_MX_RD512 的推导 → 报")
    check(not wired("ACC_RD512", 2, top.replace(".S_AXI_HP2_FPD_0_araddr", ".S_AXI_HPX_FPD_0_araddr")),
          "反向对照:ACC_RD512 段里没有 HP2 的 araddr → 报")

    print("--- ③ DSE 导出 Qwen MXINT8 的宏集")
    try:
        import dse_to_build
        q = dict(json.load(io.open(os.path.join(ROOT, "models", "nets", "qwen05b.json"), encoding="utf-8")), weight_format="mxint8")
        ds = dse_to_build.build_config(q)["defines"]
        check(ep.ps_hp_ports(ds) == (2, 3), "Qwen MX 的导出宏集(%s)要 HP2 / HP3" % " ".join(d for d in ds if "RD" in d))
        #   2026-12-09 DSE 定稿起两个加宽装载 default_pick = true:GPT-2 FP16 选 GEMM 512、ResNet-20 选卷积 512,
        #     都要 HP2 / HP3;DeiT FP16 仍是 256(只用 HP0)
        for name, want in (("gpt2_small", (2, 3)), ("resnet20", (2, 3)), ("deit_small", ())):
            ds = dse_to_build.build_config(json.load(io.open(os.path.join(ROOT, "models", "nets", name + ".json"), encoding="utf-8")))["defines"]
            check(ep.ps_hp_ports(ds) == want, "%s 的导出宏集用 %s" % (name, " / ".join("HP%d" % p for p in want) if want else "只用 HP0"))
    except Exception as e:
        check(False, "调 dse_to_build.build_config 出错:%r" % e)

    print("--- ④ 只有纯 PS 平台:没有 MEM=pl 那条路")
    s2 = io.open(os.path.join(ROOT, "fpga", "zcu102", "scripts", "build_stage2.tcl"), encoding="utf-8").read()
    n_ph = sum(1 for ln in s2.splitlines() if ln.startswith(ep.HP_PORTS_PLACEHOLDER))
    check("synth_design -top zcu102_top_psonly" in s2 and "read_xdc zcu102_psonly.xdc" in s2 and n_ph == 1
          and "write_bitstream -force zcu102_ps.bit" in s2 and "create_bd_design ps_sys" in s2,
          "仓库里的 build_stage2.tcl:顶层 zcu102_top_psonly、约束 zcu102_psonly.xdc、PS 块、正好一行 HP 口占位(%d)、出 zcu102_ps.bit" % n_ph)
    plain = derived.get("256 位(交付的 CNN / LLM)") or ""
    check(plain and ep.HP_PORTS_PLACEHOLDER not in plain and "# 读通路 256(只用 HP0):不另开 HP 口" in plain and not opened_ports(plain),
          "256 位的宏集:占位行换成一行注释,不另开口")
    for nm in ("MEM_CHOICES", "pl_refusal", "ps_only_macros", "PS_ONLY_MARKER", "_guard_pl_stage2", "_write_stage2_ps_zcu102"):
        check(not hasattr(ep, nm), "导出器里没有 %s 了" % nm)
    import inspect
    check("mem" not in inspect.signature(ep.export).parameters, "export() 不再收 mem")
    try:
        ep.export(["matrix"], os.path.join(tempfile.gettempdir(), "hp_bogus_never"), mem="pl")
        check(False, "export(mem=\"pl\") 应当报错(没有这个参数了)")
    except TypeError:
        check(True, "export(mem=\"pl\"):TypeError,没有这个参数了")
    log = []
    t = derive(base + ["ACC_MX_OP", "MX_RD_DW=512", "ACC_MX_RD512"],
               stage2_text=s2.replace(ep.HP_PORTS_PLACEHOLDER, "# HP_PORTS_GONE"), log=log)
    check(not isinstance(t, Exception) and opened_ports(t) == [] and any("@HP_PORTS@" in x for x in log),
          "反向对照:build_stage2.tcl 里没有占位行 → 导出器说明、不开口(得 %s)" % (opened_ports(t) if isinstance(t, str) else t))
    tmp = tempfile.mkdtemp(prefix="hp_sh_")
    try:
        ep._write_run_stage2_zcu102(tmp)
        sh = io.open(os.path.join(tmp, "fpga", "zcu102", "scripts", "run_stage2.sh"), encoding="utf-8").read()
        check("MEM=" not in sh.replace("(以前还有 MEM=pl", "") and "BUILD_TCL=build_stage2.tcl" in sh and "BIT=zcu102_ps.bit" in sh
              and "zcu102_top_psonly.v" in sh and "ddr4_0" not in sh,
              "导出的 run_stage2.sh:没有 MEM,读 build_stage2.tcl、纯 PS 顶层、出 zcu102_ps.bit,不找 ddr4_0")
    finally:
        shutil.rmtree(tmp, ignore_errors=True)
    nodes = io.open(os.path.join(ROOT, "gui", "acc_nodes.py"), encoding="utf-8").read()
    check('"mem_board"' not in nodes, "图形界面 DRAM 节点没有 mem_board 属性了")
    try:
        import acc_win_project
        sess = {"nodes": {"n1": {"type_": "x.DramNode", "custom": {"dram_dw": "256", "mem_board": "pl"}},
                          "n2": {"type_": "x.Other", "custom": {}}}}
        n = acc_win_project.drop_retired_props(sess)
        check(n == 1 and "mem_board" not in sess["nodes"]["n1"]["custom"] and sess["nodes"]["n1"]["custom"]["dram_dw"] == "256",
              "老工程文件里的 mem_board 打开时丢掉,别的属性不动")
    except ImportError as e:
        print("  SKIP 图形界面那一条:%s" % e)

    print("--- ⑤ 仓库里每一份 .tcl 和派生出来的板级脚本都是完整的 Tcl 脚本")
    m = re.search(r"if \{\[info exists MX_HP23\] && \$MX_HP23\} \{(.*?)\n\}", common, re.S)
    check(bool(m) and "WT_HP3" not in m.group(1), "build_ps_common.tcl:MX_HP23 那一段自己收口,WT_HP3 的检查不在它里面")
    tclsh = find_tclsh()
    if not tclsh:
        print("  SKIP 找不到 tclsh(PATH 里没有,Git for Windows 的 mingw64/bin 里也没有)")
    else:
        files = subprocess.run(["git", "ls-files", "*.tcl"], cwd=ROOT, capture_output=True, text=True).stdout.split()
        n_fpga = sum(1 for f in files if f.startswith("fpga/"))
        try:
            bad = tcl_incomplete(tclsh, [os.path.join(ROOT, f) for f in files])
            check(len(files) > 50 and not bad, "跟踪的 %d 份 .tcl(fpga/ 下 %d 份)都完整%s"
                  % (len(files), n_fpga, ("" if not bad else ";不完整:" + ", ".join(os.path.relpath(b, ROOT) for b in bad))))
            tmpd = tempfile.mkdtemp(prefix="hp_tcl_")
            try:
                paths = []
                for k, txt in derived.items():
                    p = os.path.join(tmpd, "%d.tcl" % len(paths))
                    io.open(p, "w", encoding="utf-8").write(txt)
                    paths.append(p)
                bad2 = tcl_incomplete(tclsh, paths)
                check(paths and not bad2, "导出器打好宏的 %d 份板级脚本(各种宏集)都完整" % len(paths))
            finally:
                shutil.rmtree(tmpd, ignore_errors=True)
        except RuntimeError as e:
            check(False, "tclsh(%s)跑不起来:%s" % (tclsh, e))

    print("--- ⑥ 窄平台 64 位(tracker 27):板级顶层 64 → 128 升宽进 HP0,宏、导出、启动 ROM 打包一路对上")
    m = re.search(r"if \(DW == 64\) begin : g_hp64(.*?)end else if", top, re.S)
    body = m.group(1) if m else ""
    check(re.search(r"axi_width_resizer\s*#\(.*?\.S_DW\(64\).*?\.M_DW\(128\)", body, re.S) is not None
          and "axi_cdc" in body and ".m_axi_araddr(hp_araddr)" in body and ".m_axi_awaddr(hp_awaddr)" in body
          and re.search(r"\.S_AXI_HP0_FPD_0_araddr\s*\(\{[^}]*\bhp_araddr\[", top) is not None,
          "顶层 g_hp64:axi_width_resizer S_DW 64 → M_DW 128,再过 axi_cdc 接 hp_* = S_AXI_HP0_FPD_0(块设计不动)")
    check(re.search(r"`ifdef TS_WIDE.*?`elsif TS_DW64.*?DW\s*=\s*64", top, re.S) is not None,
          "顶层 DW:TS_WIDE → 256,TS_DW64 → 64,都不带 → 128")
    try:
        import dse_to_build
        r20 = json.load(io.open(os.path.join(ROOT, "models", "nets", "resnet20.json"), encoding="utf-8"))
        kw = dse_to_build.export_kwargs(r20, {"Tout": 8, "Tin": 8})
        check(kw["dram_dw"] == 64 and "TS_DW64" in kw["defines"] and "TS_WIDE" not in kw["defines"]
              and ep.ps_hp_ports(kw["defines"]) == (),
              "DSE 导出 ResNet-20 8×8:dram_dw = 64,宏集带 TS_DW64、不带 TS_WIDE,只用 HP0")
    except Exception as e:
        check(False, "调 dse_to_build.export_kwargs 出错:%r" % e)
    tmp = tempfile.mkdtemp(prefix="hp_sh64_")
    try:
        ep._write_run_stage2_zcu102(tmp)
        sh = io.open(os.path.join(tmp, "fpga", "zcu102", "scripts", "run_stage2.sh"), encoding="utf-8").read()
        check(re.search(r"-verilog_define TS_DW64\".*?\n\s*BOOTW=64", sh, re.S) is not None,
              "run_stage2.sh:build 脚本带 TS_DW64 → 启动 ROM 按 64 位打包")
    finally:
        shutil.rmtree(tmp, ignore_errors=True)
    check("lsearch -exact $DEFS TS_DW64" in common and "repack_loader_hex loader_init.hex $ROM_DW" in common
          and "file normalize $HERE" in common,
          "build_ps_common.tcl:ROM_DW 按 TS_WIDE / TS_DW64 定;DW ≠ 256 在工作目录里重新打包 loader_init.hex,在本目录里建就拒绝")
    p64 = os.path.join(ROOT, "fpga", "zcu102_psddr", "build_cnn_pso_p8w64.tcl")
    check(os.path.exists(p64) and "TS_DW64" in io.open(p64, encoding="utf-8").read(),
          "研究入口 build_cnn_pso_p8w64.tcl 在,带 TS_DW64(完整性在 ⑤ 里查)")
    if tclsh:
        pm = re.search(r"(proc repack_loader_hex \{path dw\} \{.*?\n\})", common, re.S)
        src = os.path.join(ROOT, "fpga", "zcu102_psddr", "loader_init.hex")
        words, idx = {}, 0       # 参考:256 位条目拆回 32 位字(word0 在最低位),再按 hex32wide.py 的规矩拼成 DW 位
        for ln in io.open(src, encoding="utf-8"):
            t = ln.strip()
            if not t or t.startswith("//"):
                continue
            if t.startswith("@"):
                idx = int(t[1:], 16) * 8
                continue
            v = int(t, 16)
            for k in range(8):
                words[idx + k] = (v >> (32 * k)) & 0xFFFFFFFF
            idx += 8
        tmpd = tempfile.mkdtemp(prefix="hp_rom_")
        try:
            for dw in (64, 128):
                lanes = dw // 32
                ref = {}
                for w, v in words.items():
                    g, lane = divmod(w, lanes)
                    ref[g] = ref.get(g, 0) | (v << (32 * lane))
                p = os.path.join(tmpd, "rom%d.hex" % dw)
                shutil.copyfile(src, p)
                prog = (pm.group(1) if pm else "") + "\nrepack_loader_hex {%s} %d\n" % (p.replace("\\", "/"), dw)
                r = subprocess.run([tclsh], input=prog.encode("utf-8"), capture_output=True)   # proc 里有中文提示:按字节喂
                got, i = {}, 0
                for ln in io.open(p, encoding="utf-8"):
                    t = ln.strip()
                    if not t or t.startswith("//"):
                        continue
                    if t.startswith("@"):
                        i = int(t[1:], 16)
                        continue
                    got[i] = int(t, 16)
                    i += 1
                check(bool(pm) and r.returncode == 0 and got == ref and len(got) > 100,
                      "repack_loader_hex 在 tclsh 里跑 DW = %d:和 hex32wide.py 的规矩逐条目一样(%d 条)" % (dw, len(got)))
        finally:
            shutil.rmtree(tmpd, ignore_errors=True)

    print("")
    print("FAIL:%d 条不对" % len(BAD) if BAD else "PASS")
    return 1 if BAD else 0


if __name__ == "__main__":
    import aivado_io
    aivado_io.usage_if_help(__doc__, __file__)   # -h / --help:只印用法,不开跑
    sys.stdout.reconfigure(encoding="utf-8")
    sys.exit(main())
