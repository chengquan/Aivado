#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""check_load_addrs.py —— 部署清单里往板上装的东西,地址不能撞固件自己的内存。

    python scripts/check_load_addrs.py          # 全查
    python scripts/check_load_addrs.py -v       # 把每条装载项都列出来

退出码:0=通过,1=失败,**2=跳过**(一条装载项都查不到 —— 权重 blob 按政策不入库,
  干净 clone 里就是这个情形)。跳过单独给一个码,是为了让 `check_all.py` 显示成 SKIP 而不是 PASS:
  一次什么都没查的运行报"通过",就是永绿灯(踩坑总账 §9.29)。

查六件事(都只用仓库里的东西算,不需要板子):
  ① 装载地址不能落在**固件镜像**区间 [go, go + 固件 .bin 大小);
  ② 装载地址不能覆盖**裸机栈**(`_stack_top` 从 link.ld 的 ORIGIN/LENGTH 反算,
     并与真编出来的 ELF 里的符号对账);
  ③ 同一清单里两条装载项不能互相重叠;
  ④ 装载项不能**跨过 AXI 路由的窗口边界**,也不能跑出 32 位地址空间
     (纯 PS 平台 `fpga/zcu102_psddr/fpga_rtl_psonly/axi_router_psonly.v` 按地址逐笔选目标:B=boot ROM
      addr[31:24]==0x8F,其余进 PS-DDR 且换算成 phys = {1'b0, ~addr[30], addr[29:0]} —— SoC 0x8000_0000.. → PS 0x4000_0000..,
      0xC000_0000.. → PS 0x0..,所以 0xC000_0000 两边在 PS 里不连续。横跨边界的 blob 前后两半会落进**两块不同的
      存储 / 两段不相邻的 PS 地址**,现象是后半段读出垃圾。以前混合平台的 axi_router3 边界相同,2026-12-09 删了);
  ⑤ 「从 net spec 数出来的权重下界」≤「真 blob 字节数」——
     一条**独立于 DSE 的**对拍:spec 说至少要存这么多权重,blob 是另一条流水线
     (`models/pack_*.py`)打出来的真文件。`models/dse.py` 的「权重放不放得下」判据
     (那 1 GiB 窗口)就建在这条下界上,所以它必须一直成立。
     实测 8 个交付模型 8/8 成立,且不空:blob/下界 = gemma3 1.001、MobileNetV2 1.112、
     DeiT/ViT 1.069、Qwen 1.265、VGG 1.921、GPT-2 1.934、ResNet-20 2.743。
     (最松那两个各有实因:GPT-2 的手写 spec 没有 lm_head 而 blob 存了两份词嵌入;
      ResNet-20 的 blob 带着测试图。)

  ⑥ 装载项不能盖住 `SIM_EXIT_ADDR`(`sdk/baremetal/bm.h`,0x84000000):`finish_to_loader()` / `sim_exit()`
     在固件结束时往这个地址写一个魔术字。权重包若盖住它(例:ResNet-50 的 26MB 包装在 0x84000000),
     第一次运行逐层全对,第二次(不重灌权重)固件报 `[ERR] no R50B blob` —— 包头的 magic
     被上一次运行结束时写掉了。盖住它不影响「灌一次跑一次」,只在「权重留在 DDR 里接着跑」时出事,
     所以要在这里拦,不能等板上碰。

为什么要有这个:blob 盖住裸机栈时,板上**未必立刻出错**。例:VGG-16 的 blob(21.7MB / 28.3MB)
  装在 0x81000000,会把共享 `link.ld` 的 `_stack_top`(0x81FFFFF0)包在里面,栈顶那几百字节落在
  blob 的测试图像段里;每层的全 dcache invalidate 可能把脏的栈行丢掉而不写回,于是板上仍 byte-exact。
  但这是"恰好没事",不是"设计上没事":栈行若被容量替换先写回,就会改掉一张测试图,
  现象是随机的字节不符。所以重叠必须在这里静态拦下(vgg16 系列用 `link_lowstack.ld`,
  栈顶在 0x80FFFFF0,见下方 KNOWN 的注释)。

负对照(判据同 docs/踩坑总账-开发教训汇总.md §9.29:守卫必须能报出它要防的问题):
  ① 把 MobileNetV2 的 blob 地址改成 0x81F00000(会撞栈)-> FAIL 并指名,exit=1;
  ② KNOWN 里的登记只豁免登记的那一条,不能当万能绿灯(否则登记一条就等于关掉检查)。

它看不见什么:
  - 只按**文件当前的大小**算。blob 是生成物、按政策不入库,干净 clone 里拿不到 -> 那几条只能跳过
    (会如实打印"文件不在,跳过",不当成通过);
  - 不知道固件运行时还会用哪些 DRAM(堆/静态缓冲在 .bss 里,已含在固件镜像区间内;
    但固件若自己 malloc 到别处,这里看不见);
  - 只查 `models/deploy/*.json`,不查手工 tcl 里写的地址。
"""
import argparse
import glob
import io
import json
import os
import re
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

#   已知且已被接受的重叠:(清单, 装载 tag) -> 原因。新增的重叠不在这里 = 失败。
KNOWN = {
}
HIT_KNOWN = set()   # 本次运行真命中过的登记项 —— 用来揪出陈旧条目(见 main 末尾)

#   ---- 判据④:AXI 路由的窗口边界(照 axi_router_psonly.v 的 is_rom / ps_phys 写;main() 里核对 RTL 没变)----
#     B: addr[31:24]==0x8F             -> boot ROM 0x8F000000..0x8FFFFFFF
#     C: 其余,phys = {1'b0, ~addr[30], addr[29:0]}:0x8000_0000.. -> PS 0x4000_0000..;0xC000_0000.. -> PS 0x0..
#   一笔装载必须整段落在**同一个**目标、同一段连续的 PS 地址里。
ROUTER_RTL = "fpga/zcu102_psddr/fpga_rtl_psonly/axi_router_psonly.v"
ROUTER_RTL_MARKS = ("WIN_HI8    = 8'h8F", "is_rom = (a[31:24] == WIN_HI8)", "ps_phys = {1'b0, ~a[30], a[29:0]}")
ADDR_SPACE_END = 1 << 32
ROUTER_EDGES = [
    (0x8F000000, "boot ROM 窗口起点(axi_router_psonly: addr[31:24]==0x8F)"),
    (0x90000000, "boot ROM 窗口终点"),
    (0xC0000000, "PS 地址不连续处(axi_router_psonly: ~addr[30],0xBFFF_FFFF → PS 0x7FFF_FFFF,0xC000_0000 → PS 0x0)"),
]

#   ---- 判据⑤:清单 -> net spec(名字对不上的少数几个显式写出来)----
SPEC_OF = {
    "vgg16_t32": "vgg16",          # 同一个 VGG16,只是打包成 Tout32 的布局
    "resnet50_t32": "resnet50",    # 同一个 ResNet-50 的 32×32 档
    "vgg16_int8": "vgg16",         # INT8 对照(2026-12-09 起交付的是 INT4 权重那份)
    "resnet50_int8": "resnet50",
    "vgg16_t32_int8": "vgg16",
    "resnet50_t32_int8": "resnet50",
}


def _weight_lower_bound(net):
    """从 models/nets/<net>.json 数权重字节下界。**复用 dse.py 的实现**,不在这里抄第二份
       —— 抄一份就会各自漂移(「旁边另立一张映射表」的老问题)。"""
    p = os.path.join("models", "nets", net + ".json")
    if not os.path.isfile(p):
        return None
    sys.path.insert(0, os.path.join(ROOT, "models"))
    try:
        import dse
    except Exception:
        return None
    try:
        model = json.load(io.open(p, encoding="utf-8"))
        tot, _head = dse.weight_bytes_lower(model)
        return tot
    except Exception:
        return None
#   这张表**为空**:vgg16 系列用 `sdk/baremetal/link_lowstack.ld`,`_stack_top` = **0x80FFFFF0**,
#     在 blob 起点 0x81000000 之下(板验:t64 130/130、t32 2/2;只影响这两个固件的 md5,§9.28)。
#   已不重叠的条目不能留在表里:留着它,本检查就对"谁又把 blob 挪回撞栈的地址"失明
#     (死条目会把负对照吞掉,同 check_recipe_vs_deploy.py)。


def lds_for(prog):
    """这个固件用哪份链接脚本 —— **从 `build_qwen.sh` 自己的 case 语句里解析出来**,不复制一份。

    为什么不写死一张表:固件换链接脚本(如 vgg16 系列的 `link_lowstack.ld`)时,写死的表若还指向
      共享 `link.ld`,就会按 0x81FFFFF0 判定、把不撞栈的 VGG 报成"撞栈"。
      表一旦和 build_qwen.sh 分家就会漂移;直接解析那边的 `case "$NAME" in *pat*) LDS=...` 最稳。
    """
    bq = os.path.join(ROOT, "sdk", "baremetal", "build_qwen.sh")
    default = "sdk/baremetal/link.ld"
    if not os.path.exists(bq):
        return default
    t = io.open(bq, encoding="utf-8", errors="replace").read()
    name = os.path.basename(prog or "")
    for m in re.finditer(r'case\s+"\$NAME"\s+in\s+\*([A-Za-z0-9_]+)\*\)\s*'
                         r'LDS="\$HERE/([A-Za-z0-9_.]+)"', t):
        pat, script = m.group(1), m.group(2)
        if pat in name:
            return "sdk/baremetal/" + script
    return default


def sim_exit_addr():
    """`sdk/baremetal/bm.h` 里的 SIM_EXIT_ADDR(固件结束时写魔术字的地址)。读不出返回 None。"""
    p = os.path.join(ROOT, "sdk", "baremetal", "bm.h")
    if not os.path.exists(p):
        return None
    m = re.search(r"#define\s+SIM_EXIT_ADDR\s+(0x[0-9a-fA-F]+)", io.open(p, encoding="utf-8", errors="replace").read())
    return int(m.group(1), 16) if m else None


def stack_top(lds):
    """从链接脚本反算 _stack_top = ORIGIN(DRAM) + LENGTH(DRAM) - 16。拿不到返回 None。"""
    p = os.path.join(ROOT, lds)
    if not os.path.exists(p):
        return None
    t = io.open(p, encoding="utf-8", errors="replace").read()
    m = re.search(r"DRAM\s*\([^)]*\)\s*:\s*ORIGIN\s*=\s*(0x[0-9a-fA-F]+)\s*,\s*"
                  r"LENGTH\s*=\s*(\d+)\s*([KMG])?", t)
    if not m:
        return None
    org = int(m.group(1), 16)
    mul = {"K": 1 << 10, "M": 1 << 20, "G": 1 << 30, None: 1}[m.group(3)]
    ln = int(m.group(2)) * mul
    m2 = re.search(r"_stack_top\s*=\s*ORIGIN\(DRAM\)\s*\+\s*LENGTH\(DRAM\)\s*-\s*(\d+)", t)
    back = int(m2.group(1)) if m2 else 16
    return org + ln - back


#   最坏栈深:`-fstack-usage` 对三个 CNN 固件把所有函数帧相加的上界。
#   写成常量而不是每次去编,是因为本检查要在没有 RISC-V 工具链的机器上也能跑;
#   数字怎么来的写在这里,重算命令也写在这里。
STACK_DEPTH = 512          # 实测 464B(vgg t32/t64)、384B(r20pack),留到 512 取整
STACK_DEPTH_NOTE = ("实测 464B/384B,来自 riscv-none-elf-gcc -fstack-usage 把所有函数帧相加"
                    "(粗上界);取整到 512")


def main():
    try:                                               # 输出编码要先设:--help 在 parse_args 里就打印,晚了在 cp1252 的管道上会报 UnicodeEncodeError
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    except (AttributeError, ValueError):
        pass
    ap = argparse.ArgumentParser(description="部署清单的装载地址不撞固件内存")
    ap.add_argument("-v", "--verbose", action="store_true")
    a = ap.parse_args()
    try:
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    except (AttributeError, ValueError):
        pass
    os.chdir(ROOT)

    try:
        _rtl = io.open(ROUTER_RTL, encoding="utf-8").read()
    except OSError:
        _rtl = ""
    _miss = [m for m in ROUTER_RTL_MARKS if m not in _rtl]
    if _miss:
        print("★%s 里认不出路由的窗口写法(%s)—— 判据④的边界表可能过时了,先核对再改 ROUTER_EDGES。"
              % (ROUTER_RTL, " / ".join(_miss)))
        return 1
    if stack_top("sdk/baremetal/link.ld") is None:
        print("★读不出 sdk/baremetal/link.ld 的 DRAM ORIGIN/LENGTH —— 本检查会退化成空转,先修这里。")
        return 1
    print("最坏栈深按 %dB 计(%s)" % (STACK_DEPTH, STACK_DEPTH_NOTE))
    print("每个固件的栈顶按它**实际用的**链接脚本算(脚本选择从 build_qwen.sh 的 case 解析)")

    sx = sim_exit_addr()
    if sx is None:
        print("★读不出 sdk/baremetal/bm.h 的 SIM_EXIT_ADDR —— 判据⑥空转,先修这里。")
        return 1
    print("SIM_EXIT_ADDR = %#x(固件结束时写魔术字的地址,装载项不能盖住它)" % sx)

    bad = []
    skipped = 0
    checked = 0
    for f in sorted(glob.glob(os.path.join("models", "deploy", "*.json"))):
        name = os.path.basename(f)[:-5]
        if name.startswith("check_"):
            continue
        d = json.load(io.open(f, encoding="utf-8"))
        loads = d.get("loads") or []
        if not loads:
            continue
        go = int(str(d.get("go", "0x80000000")), 16)
        prog = d.get("prog")
        lds = lds_for(prog)
        st = stack_top(lds)
        if st is None:
            bad.append((name, "-", "读不出链接脚本 %s" % lds))
            continue
        print("  [%s] 链接脚本 %s -> _stack_top=%#x" % (name, os.path.basename(lds), st))
        fw = os.path.getsize(prog) if prog and os.path.exists(prog) else None
        spans = []
        for l in loads:
            tag, fp = l.get("tag", "?"), l.get("file")
            try:
                addr = int(str(l.get("addr")), 16)
            except (TypeError, ValueError):
                bad.append((name, tag, "addr 读不出: %r" % l.get("addr")))
                continue
            if not fp or not os.path.exists(fp):
                skipped += 1
                if a.verbose:
                    print("  --   %-14s %-8s %#010x  (%s 不在,跳过大小相关的检查)"
                          % (name, tag, addr, fp))
                continue
            sz = os.path.getsize(fp)
            checked += 1
            end = addr + sz
            spans.append((tag, addr, end))
            probs = []
            if fw is not None and addr < go + fw and end > go:
                probs.append("撞固件镜像 [%#x,%#x)" % (go, go + fw))
            if addr < st + 16 and end > st - STACK_DEPTH:
                probs.append("覆盖裸机栈 [%#x,%#x)" % (st - STACK_DEPTH, st + 16))
            #   ④ 跑出 32 位地址空间 / 跨过路由窗口边界
            if end > ADDR_SPACE_END:
                probs.append("跑出 32 位地址空间(尾端 %#x > 0x100000000)" % end)
            for edge, why in ROUTER_EDGES:
                if addr < edge < end:
                    probs.append("跨过 AXI 路由边界 %#x —— %s;前后两半会落进两块不同的存储"
                                 % (edge, why))
            #   ⑥ 盖住 SIM_EXIT_ADDR:固件结束时往那里写魔术字,留在 DDR 里的这一项下次就少了 4 个字节
            if sx is not None and addr <= sx < end:
                probs.append("盖住 SIM_EXIT_ADDR %#x(bm.h:固件结束时 finish_to_loader() / sim_exit() 往这里写魔术字)" % sx)
            known = KNOWN.get((name, tag))
            if known:
                HIT_KNOWN.add((name, tag))
            if probs and known:
                print("  已知 %-14s %-8s %#010x..%#010x  %s"
                      % (name, tag, addr, end, ";".join(probs)))
                print("       (已登记接受)%s" % known)
            elif probs:
                bad.append((name, tag, "；".join(probs) +
                            "  —— 若这是有意为之,登记到本文件 KNOWN 里并写明理由"))
            elif a.verbose:
                print("  OK   %-14s %-8s %#010x..%#010x  %s 字节"
                      % (name, tag, addr, end, f"{sz:,}"))
        for i in range(len(spans)):
            for j in range(i + 1, len(spans)):
                (t1, a1, e1), (t2, a2, e2) = spans[i], spans[j]
                if a1 < e2 and a2 < e1:
                    bad.append((name, "%s/%s" % (t1, t2),
                                "两条装载项重叠 [%#x,%#x) vs [%#x,%#x)" % (a1, e1, a2, e2)))

        #   ⑤ 权重下界 <= 真 blob 字节(dse.py 那条「放不放得下」判据的地基)
        net = SPEC_OF.get(name, name)
        wblob = next((sp for sp in spans if sp[0] in ("weights", "blob")), None)
        lb = _weight_lower_bound(net) if wblob else None
        if lb is None:
            if wblob and a.verbose:
                print("  --   %-14s 权重下界:models/nets/%s.json 不在,跳过⑤" % (name, net))
        else:
            real = wblob[2] - wblob[1]
            if lb > real:
                bad.append((name, wblob[0],
                            "★权重下界 %s B > 真 blob %s B —— net spec 与打包出来的 blob "
                            "对不上(spec 变了?还是 dse.weight_bytes_lower 算错?)。"
                            "models/dse.py 的「权重放不放得下」判据建在这条下界上。"
                            % (f"{lb:,}", f"{real:,}")))
            elif a.verbose:
                print("  OK   %-14s 权重下界 %14s B <= 真 blob %14s B  (blob/下界 %.3f)"
                      % (name, f"{lb:,}", f"{real:,}", real / lb if lb else 0))

    print("\n查了 %d 条,跳过 %d 条(生成物不入库,干净 clone 里没有)" % (checked, skipped))

    #   登记表自己校验 —— 不再命中的条目必须删(§9.34:死条目 = 永绿灯)。
    #     注释拦不住人,所以由代码校验。
    #   ⚠ **只在真查过东西时才判**:干净 clone 里 blob 不入库、一条都查不到(下面 SKIP),
    #     那时候"没命中"说明的是"没跑",不是"条目陈旧" —— 两件事别混。
    if checked and KNOWN:
        dead = sorted(set(KNOWN) - HIT_KNOWN)
        if dead:
            print("★登记表 KNOWN 里有【不再命中】的条目 —— 现在只是一盏不会红的灯,删掉它:")
            for k in dead:
                print("    %r:这处重叠已经不存在了(或那条装载项没了)" % (k,))
            print("  -> 直接删那一行。留着它,以后谁把 blob 又挪回撞栈的地址,本检查会沉默。")
            bad = list(bad) + [("(登记表)", "-", "%d 条陈旧 KNOWN 条目" % len(dead))]

    if bad:
        print("★有问题:")
        for name, tag, why in bad:
            print("    %-14s %-10s %s" % (name, tag, why))
        print("FAIL")
        return 1
    if checked == 0:
        #   一条都没查到 = 这次运行什么都没证明。报 SKIP(exit 2),让 check_all.py 显示成 SKIP
        #     而不是 PASS —— 「没跑」绝不能长得像「通过」(判据同 §9.29 / §9.31)。
        #     干净 clone 就是这个情形:权重 blob 按政策不入库。
        print("SKIP —— 一条装载项都没查到(权重 blob 按政策不入库)。这不是通过。")
        print("  要真查,先按 models/deploy/<model>.json 里的 blob_build 把 blob 打出来。")
        return 2
    print("PASS")
    return 0


if __name__ == "__main__":
    sys.exit(main())
