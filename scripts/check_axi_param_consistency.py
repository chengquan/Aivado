#!/usr/bin/env python3
# -*- coding: utf-8 -*-
r"""check_axi_param_consistency.py —— 守卫:共享模块【直接写在端口宽度里】的宏(含它间接引用的
每一个宏),各算子 defines 必须同值。

    python scripts/check_axi_param_consistency.py            # 不一致就非零退出
    python scripts/check_axi_param_consistency.py --list     # 把"一致"的那些也列出来

为什么有这个守卫(踩坑总账 §9.26):
  `common/mcif/` 下的读写客户端(mcif_rd_4r / mcif_rd_2r / mcif_rd_1r / mcif_wr_1w)把
  `log2_AXI_BURST_LEN` **直接写进端口宽度**(`[2+log2_AXI_BURST_LEN+32+AXI_DW-1:0]` 这种),
  而它们 include 的是 `common/TOP_defines.vh`;各算子的 `AXI_MCIF_*.v` 却 include **自己**的
  defines,实例化这些客户端时**不传参数**。于是只要某个算子的 `AXI_BURST_LEN` 与 TOP 不同,
  请求包就一侧 70 位、一侧 71 位 —— 而仿真/综合都带 `-Wno-WIDTH`(Vivado 只给 INFO),
  **连警告都没有**。后果是请求包 cmd 字段整体移位:例如 ops/conv 取 64、其余取 128 时,
  FP16 conv 只流 W、一个 AW 都不发,全 SoC 仿真台跑不通。

第二条判据:**CSR 窗口编号只有一份,Linux 那边也映射得到每个窗口。**
  窗口编号是"共享的硬件契约":固件按它往某个偏移写 CSR,bit 里的 AXI-Lite 解码按同一套编号答复。
  唯一来源是生成的 `acc_addr_map.h`;Linux 头 `sdk/linux/acc_operator.h` 直接 include 它和
  `acc_csr.h`。本判据防止:
    · 有人在 `sdk/linux/acc_operator.h` 里又手写回 `#define ACC_WIN_xxx`(两份重新分家);
    · 用户态 mmap 长度 `ACC_CSR_MAP_LEN` 与内核驱动 `build-os/kernel-patches/aivado_operator.c` 的上限不一致,
      或盖不住最大的窗口号 —— 映射不到的窗口在用户态写不到(只映射 4KB 时 acc_demo 全断)。

第三条判据:**交付 build 的一笔突发不得超过 AXI 的 256 拍上限。**
  AXI 的 ARLEN/AWLEN 只有 8 位,超了 axi_width_resizer 会悄悄截掉高位 ->
  上下游长度对不上 -> 算子静默饿死(不报错、只是永远跑不完)。
  详见 check_burst_envelope() 上方注释;这条是**静态**的,不跑仿真就能判死。

判据:
  1) 扫 `src/operator/common/**/*.v` 的**端口声明**,收集其中直接引用的宏;
  2) 对每个这样的宏求**传递闭包**(它的定义里引用的宏、以及那些宏再引用的……);
     —— 这一步不能省:端口里写的是 `log2_AXI_BURST_LEN`,而它在 5 个文件里的定义文本
     完全相同(`$clog2(AXI_BURST_LEN)`),真正分歧的是它引用的 `AXI_BURST_LEN`。
     只比一层的话,负对照「把 ops/conv 的 AXI_BURST_LEN 改成 64」会照样报 PASS。
  3) 闭包里任何一个宏,在多个算子 defines 里定义文本不一致 → FAIL。
  ⚠ 仍只比**定义文本**。像 `AXI_DAT_WIDTH (MAX_DAT_DW*Tout*Tb)` 这种各文件文本相同、
    但 `Tout` 各档不同的,本守卫看不出来 —— 那类宽度**本来就该按算子不同**,且共享模块是通过
    **可覆盖的 parameter**(`M_AXI_DATA_WIDTH = AXI_DAT_WIDTH`)拿到它、由算子壳层显式传下去,
    两侧天然一致。真正危险的只有"直接写死在端口里、无法覆盖"的那一类,也就是本守卫盯的。
"""
import argparse
import collections
import io
import os
import re
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SRC = os.path.join(ROOT, "src", "operator")
COMMON = os.path.join(SRC, "common")

PORT_RE = re.compile(r"^\s*(?:input|output|inout)\b[^;]*?\[([^\]]*)\]", re.M)
MACRO_RE = re.compile(r"`([A-Za-z_]\w*)")
DEF_RE = re.compile(r"^\s*`define\s+([A-Za-z_]\w*)\s+(.+?)\s*$", re.M)


def _read(p):
    return io.open(p, encoding="utf-8", errors="replace").read()


def collect():
    in_ports = collections.Counter()
    for dp, _, fs in os.walk(COMMON):
        if os.sep + "tb" in dp:
            continue
        for fn in fs:
            if fn.endswith((".v", ".sv")):
                for w in PORT_RE.findall(_read(os.path.join(dp, fn))):
                    for m in MACRO_RE.findall(w):
                        in_ports[m] += 1

    defs = collections.defaultdict(dict)
    for dp, _, fs in os.walk(SRC):
        if os.sep + "tb" in dp:
            continue
        for fn in fs:
            if not fn.endswith(".vh"):
                continue
            p = os.path.join(dp, fn)
            rel = os.path.relpath(p, SRC).replace(os.sep, "/")
            for name, val in DEF_RE.findall(_read(p)):
                defs[name][rel] = val.split("//")[0].strip()
    return in_ports, defs


def closure(seed, defs):
    """seed 宏 + 它(在任何文件里的定义)所引用的宏,递归。"""
    seen, stack = set(), [seed]
    while stack:
        n = stack.pop()
        if n in seen:
            continue
        seen.add(n)
        for txt in defs.get(n, {}).values():
            for m in MACRO_RE.findall(txt):
                if m not in seen:
                    stack.append(m)
    return seen


# ============================ 第三条判据 ============================
#   第三条判据(踩坑总账 §9.43):AXI 的 ARLEN/AWLEN 只有 8 位 —— **一笔突发最多 256 拍**。
#   算子按自己的总线宽发一笔 AXI_BURST_LEN 拍的突发,axi_width_resizer 再把它折到 DRAM 位宽上:
#       窄侧拍数 = 一笔字节数 / (DRAM_DW/8)
#   超过 256 时 resizer 的 `narrow_arlen = ((s_arlen+1)*RATIO)-1` 会**悄悄截掉高位**:
#   上游按原长度等 beat、下游按截断后的长度回 RLAST → 上游永远等不到最后一拍 → 算子静默饿死。
#   仿真里的表现(tb_soc_convint8,TOUT_DW=16 配默认 32-bit DRAM):跑到 MAX_CYCLES,没有任何
#   报错指向原因。所以这条判据是**静态**的:不跑仿真就能判死。
#
#   每笔字节数:
#     · INT8 算子(convint8):对外总线 8*Tout 位 → 128 * Tout 字节 → 需 DRAM_DW >= 4*Tout
#     · FP16 算子(conv/elem/matrix):对外 16*Tout 位 → 128 * 2*Tout 字节 → 需 DRAM_DW >= 8*Tout
#   (两者的 AXI_BURST_LEN 都是 128;pool 是 16,永远宽松,不判。)
AXI_MAX_BEATS = 256
_TOUT_FROM_FLAG = {"TOUT_T4": 4, "TOUT_T8": 8, "TOUT_T16": 16, "TOUT_T32": 32}
_CI8_TOUT_FLAG = {"CI8_TOUT_T4": 4, "CI8_TOUT_T8": 8, "CI8_TOUT_T16": 16, "CI8_TOUT_T32": 32}


def _tcl_defines(txt):
    """一份 tcl 里所有 -verilog_define NAME[=VAL]。"""
    import re
    out = {}
    for m in re.finditer(r"-verilog_define\s+([A-Za-z_]\w*)(?:=(\S+))?", txt):
        out[m.group(1)] = m.group(2)
    return out


def _tracked_tcls():
    """只扫**入库**的 tcl。开发机 fpga/ 下有大量 Vivado 工程生成的 tcl(被 .gitignore 掉),
    用 glob 扫磁盘会让份数**随机器而变**,别人机器上的生成 tcl 还可能让判据假报。
    判据只看仓库里的东西。"""
    import subprocess
    #   范围 = fpga/ 下的**活**构建脚本。docs/ 下那几份是过去 build 的历史快照(存档),
    #   不是给人跑的;它们越界也不是待修缺陷,判据把它们算进来只会制造改不动的假报。
    out = subprocess.run(["git", "-c", "core.quotepath=false", "ls-files", "--", "fpga/*.tcl"],
                         cwd=ROOT, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
    if out.returncode != 0:
        return []
    rels = [l for l in out.stdout.decode("utf-8", "replace").splitlines() if l.strip()]
    return sorted(os.path.join(ROOT, r) for r in rels)


def check_burst_envelope():
    import re
    tcls = [p for p in _tracked_tcls()
            if os.path.exists(p)
            and "-verilog_define" in io.open(p, encoding="utf-8", errors="replace").read()]
    if not tcls:
        print("\nAXI 突发上限:跳过(fpga/ 下没有带 -verilog_define 的 tcl)")
        return 0
    bad = []
    rows = []
    for p in tcls:
        txt = io.open(p, encoding="utf-8", errors="replace").read()
        d = _tcl_defines(txt)
        # DRAM 位宽:显式 DRAM_DW= 优先;否则 TS_WIDE -> 256;否则 DRAM_WIDE 默认 128。
        if d.get("DRAM_DW"):
            try:
                dram = int(d["DRAM_DW"], 0)
            except ValueError:
                continue
        elif "TS_WIDE" in d:
            dram = 256
        elif "DRAM_WIDE" in d:
            dram = 128
        else:
            continue                      # 位宽判不出来就不猜(宁可不报,也别假报)
        g_tout = next((v for k, v in _TOUT_FROM_FLAG.items() if k in d), 8)
        i8_tout = next((v for k, v in _CI8_TOUT_FLAG.items() if k in d), g_tout)
        rel = os.path.relpath(p, ROOT).replace("\\", "/")
        for fam, tout, need in (("convint8", i8_tout, 4 * i8_tout),
                                ("conv/elem/matrix(FP16)", g_tout, 8 * g_tout)):
            #   被裁掉的算子族不判(它在这颗 bit 里根本不存在)
            if fam == "convint8" and "DISABLE_CONVINT8" in d:
                continue
            if fam.startswith("conv/") and all(("DISABLE_" + x.upper()) in d
                                               for x in ("conv", "elem", "matrix")):
                continue
            beats = (128 * (tout if fam == "convint8" else 2 * tout)) // (dram // 8)
            rows.append((rel, fam, tout, dram, beats, need))
            if beats > AXI_MAX_BEATS:
                bad.append((rel, fam, tout, dram, beats, need))
    print("\nAXI 突发上限(<=%d 拍):查了 %d 份 build tcl / %d 个(算子族,位宽)组合,越界 %d 处"
          % (AXI_MAX_BEATS, len(tcls), len(rows), len(bad)))
    for rel, fam, tout, dram, beats, need in bad:
        print("  \u2605%s  %s:Tout=%d 配 DRAM_DW=%d → 一笔要 %d 拍 > %d 拍上限"
              % (rel, fam, tout, dram, beats, AXI_MAX_BEATS))
        print("     -> resizer 会静默截断长度 → 算子饿死(不报错、只是永远跑不完)。"
              "改法:DRAM_DW >= %d。" % need)
    if not bad:
        worst = max(rows, key=lambda r: r[4]) if rows else None
        if worst:
            print("  全部在上限内(最紧的是 %s 的 %s:%d/%d 拍)"
                  % (worst[0], worst[1], worst[4], AXI_MAX_BEATS))
    return len(bad)


def check_dse_envelope():
    """判据(d):**DSE 自己选出来的**配置也要在这条包络内 —— 不只是入库的 build tcl。

    防的问题:`dse.explore` 逐层挑最优时,对 DRAM_DW 不影响延迟的层(多数 transformer 层),
    稳定排序会留下 `DRAM_DW_CHOICES` 里的第一个(=32),报告就把 `Tout32 + DRAM_DW=32`
    当「最优」印给用户 —— 而那个组合建出来会被 ARLEN 静默截断(不加约束时 10 个模型里 9 个中招)。
    ⚠ 约束与上面那条包络相同,但那条扫的是**落盘的 tcl**,推荐值来自**搜索空间**;
      凡是会产出配置的地方(搜索空间 / 默认值 / 推荐卡片)都要单独过这条约束。
    """
    import glob
    import json
    sys.path.insert(0, os.path.join(ROOT, "models"))
    try:
        import dse
    except Exception as e:
        print("\nDSE 包络:SKIP —— 导入 models/dse.py 失败(%s)" % e)
        return 0
    nets = sorted(glob.glob(os.path.join(ROOT, "models", "nets", "*.json")))
    if not nets:
        print("\n★models/nets/ 下一个模型都没有 —— 这项会变成空转,先修这里。")
        return 1
    bad = 0
    print("\nDSE 逐层最优的 DRAM_DW:查了 %d 个模型规格" % len(nets))
    for p in nets:
        name = os.path.basename(p)[:-5]
        m = json.load(open(p, encoding="utf-8"))
        prec = dse.model_precision(m)
        over = [(pl["layer"].get("name", pl["layer"]["type"]), pl["best"]["Tout"],
                 pl["best"]["DRAM_DW"], dse.min_dram_dw(prec, pl["best"]["Tout"]))
                for pl in dse.explore(m, topn=1)
                if pl["best"]["DRAM_DW"] < dse.min_dram_dw(prec, pl["best"]["Tout"])]
        if over:
            bad += 1
            ln, to, dw, need = over[0]
            print("  ★%-16s %d 层越界,例:%s Tout=%d 配 DRAM_DW=%d(需 >=%d)"
                  % (name, len(over), ln, to, dw, need))
            print("     -> 报告把一个建出来会饿死的组合当「最优」印给用户了。")
    if not bad:
        print("  全部在包络内")
    return bad


def main():
    try:                                               # 输出编码要先设:--help 在 parse_args 里就打印,晚了在 cp1252 的管道上会报 UnicodeEncodeError
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    except (AttributeError, ValueError):
        pass
    ap = argparse.ArgumentParser(description="共享端口宏一致性守卫(含传递闭包)")
    ap.add_argument("--list", action="store_true", help="把一致的那些也列出来")
    a = ap.parse_args()
    try:
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    except (AttributeError, ValueError):
        pass

    in_ports, defs = collect()
    seeds = sorted(n for n in in_ports if n in defs)
    watched = sorted(set().union(*[closure(s, defs) for s in seeds]) if seeds else set())
    watched = [n for n in watched if len(defs.get(n, {})) >= 2]

    print("共享模块端口直接引用的宏:%s" % ", ".join(seeds))
    print("连同它们引用到的宏,需要各算子同值的共 %d 个" % len(watched))
    bad = 0
    for n in watched:
        d = defs[n]
        vals = set(d.values())
        if len(vals) > 1:
            bad += 1
            print("  ★不一致  %-22s" % n)
            for f, v in sorted(d.items()):
                print("        %-34s = %s" % (f, v))
            print("        -> 共享端口两侧位宽对不齐,而 -Wno-WIDTH 会把警告吞掉。见踩坑总账 §9.26。")
        elif a.list:
            print("  一致    %-22s = %-28s (%d 处定义)" % (n, next(iter(vals)), len(d)))
    if not a.list and not bad:
        print("  全部一致(--list 可逐个列出)")
    bad += check_csr_window_maps()
    bad += check_burst_envelope()
    bad += check_dse_envelope()
    print("PASS" if not bad else "FAIL")
    return 0 if not bad else 1


def check_csr_window_maps():
    """第二条判据:Linux 用户态不手写窗口号,且 mmap 长度 = 驱动上限 >= (最大窗口号 + 1) × 窗口跨度。"""
    import importlib.util
    import re
    gm = os.path.join(ROOT, "models", "gen_addr_map.py")
    lh = os.path.join(ROOT, "sdk", "linux", "acc_operator.h")
    kd = os.path.join(ROOT, "build-os", "kernel-patches", "aivado_operator.c")
    if not all(os.path.exists(p) for p in (gm, lh, kd)):
        print("\nCSR 窗口编号:跳过(找不到 gen_addr_map.py / acc_operator.h / aivado_operator.c)")
        return 0
    spec = importlib.util.spec_from_file_location("_gam", gm)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    wins = mod.csr_windows(mod.DEFAULT_MAP["windows"])
    span = int(mod.DEFAULT_MAP["win_span"])
    need = (max(wins.values()) + 1) * span
    txt = io.open(lh, encoding="utf-8", errors="replace").read()
    bad = 0
    hand = re.findall(r"#define\s+ACC_WIN_(\w+)\s", txt)
    if hand:
        print("  ★sdk/linux/acc_operator.h 又手写了窗口号:%s -> 删掉,用 acc_addr_map.h 那份" % ", ".join(hand))
        bad += 1
    if "acc_csr.h" not in txt:
        print("  ★sdk/linux/acc_operator.h 没 include acc_csr.h —— 窗口号 / 寄存器偏移不是同一份了")
        bad += 1
    m = re.search(r"#define\s+ACC_CSR_MAP_LEN\s+(0x[0-9a-fA-F]+|\d+)", txt)
    k = re.search(r"case OFF_CSR:.*?len\s*>\s*(0x[0-9a-fA-F]+|\d+)", io.open(kd, encoding="utf-8", errors="replace").read())
    ulen = int(m.group(1), 0) if m else None
    klen = int(k.group(1), 0) if k else None
    print("\nCSR 窗口编号:%d 张寄存器表,最大窗口 %d,需要映射 0x%X;用户态 ACC_CSR_MAP_LEN = %s,驱动上限 = %s"
          % (len(wins), max(wins.values()), need, hex(ulen) if ulen else "?", hex(klen) if klen else "?"))
    if ulen is None or klen is None:
        print("  ★认不出 ACC_CSR_MAP_LEN 或驱动的 OFF_CSR 长度上限 —— 本检查空转,先修正则")
        return bad + 1
    if ulen != klen:
        print("  ★用户态映射 0x%X 与驱动上限 0x%X 不一致(大于上限 mmap 直接失败)" % (ulen, klen))
        bad += 1
    if ulen < need:
        print("  ★映射 0x%X 盖不住窗口 %d(需要 0x%X)—— 那个窗口的算子用户态写不到" % (ulen, max(wins.values()), need))
        bad += 1
    if not bad:
        print("  一致")
    return bad

if __name__ == "__main__":
    sys.exit(main())
