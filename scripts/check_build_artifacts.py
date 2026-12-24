#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""check_build_artifacts.py —— 每次 FPGA build 都要留下 post-route dcp + util/timing/power 报告。

为什么有这个守卫:
  这是**用户定的硬性要求**(memory `fpga-keep-all-projects`):只出 bit 不出 dcp 的构建,
  事后没法换时序角重分析、也没法对照资源。新写或拷来的 build 脚本不会自动带上这几行,
  所以由本守卫机械地查。

  ⚠ 代价不是"少几个文件":dcp 丢了,**事后换角重分析时序就做不到**。
  「拿 post-route dcp 换 Fast 角重分析(只读几分钟,不用重综合)」是定位
  「时序不收敛却能跑」这类问题的手段(踩坑总账 §9.52),没有 dcp 这条路就断了。

判据:对每份**入库**且自己跑 `route_design`(即自己做实现)的 build 脚本,
  要求它四件齐全:
    ① post-route `report_utilization`(文件名里带 post_route)
    ② `report_timing_summary`
    ③ `write_checkpoint`(post-route dcp)
    ④ `report_power`

  范围只取"自己布线"的:`write_bit_*.tcl` / `opt_*.tcl` 那种 `open_checkpoint`
  已有 dcp 再出 bit 的助手**不在范围内** —— 它手里本来就有 dcp,
  要求它再写一份只是把判据搞得比规则更严(§9.63:更严不等于更对)。

负对照:从 `fpga/zcu102/scripts/build_stage2.tcl` 删掉 `write_checkpoint`
  那一行 → 立刻 FAIL 并点名那份脚本缺 dcp。
"""
import io
import os
import re
import subprocess
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

#   四件要齐的东西:(人话名, 判它在不在的正则)
NEED = (
    ("post-route util", re.compile(r"report_utilization[^\n]*post_route")),
    ("timing summary",  re.compile(r"report_timing_summary")),
    ("post-route dcp",  re.compile(r"write_checkpoint")),
    ("power 报告",      re.compile(r"report_power")),
)
RE_ROUTE = re.compile(r"^\s*route_design", re.M)
RE_BIT = re.compile(r"^\s*write_bitstream", re.M)


def tracked_tcls():
    """只看**入库**的脚本:开发机 fpga/ 下躺着大量 Vivado 生成的 tcl(都没入库),
    用 glob 扫磁盘会让判据数字随机器而变(§9.43)。"""
    out = subprocess.run(["git", "-c", "core.quotepath=false", "ls-files", "--", "fpga/*.tcl"],
                         cwd=ROOT, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
    if out.returncode != 0:
        return None
    return sorted(l for l in out.stdout.decode("utf-8", "replace").splitlines() if l.strip())


def main():
    try:
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    except (AttributeError, ValueError):
        pass
    rels = tracked_tcls()
    if rels is None:
        print("[ERR] git ls-files 拿不到文件清单 —— 判据失效")
        return 1
    bad, n_impl, n_skip = [], 0, 0
    print("---- 会出 bit 的 build 脚本:四件套齐不齐 ----")
    for rel in rels:
        try:
            s = io.open(os.path.join(ROOT, rel), encoding="utf-8", errors="replace").read()
        except OSError:
            continue
        if not RE_BIT.search(s):
            continue
        if not RE_ROUTE.search(s):
            n_skip += 1          # 从已有 dcp 出 bit 的助手,不在范围内(理由见头注)
            continue
        n_impl += 1
        miss = [name for name, rx in NEED if not rx.search(s)]
        if miss:
            bad.append((rel, miss))
        print("  %-6s %-56s %s" % ("OK" if not miss else "★缺", rel, " / ".join(miss) or "-"))
    print("  自己布线的 %d 份,从 dcp 出 bit 的助手 %d 份(不在范围内)" % (n_impl, n_skip))

    if not n_impl:
        print("\n[ERR] 一份自己布线的 build 脚本都没找到 —— 判据本身失效了")
        return 1
    if bad:
        print("\n[FAIL] %d 份 build 脚本没留全构建产物:" % len(bad))
        for rel, miss in bad:
            print("  - %s 缺 %s" % (rel, " / ".join(miss)))
        print("  ⇒ 这是用户的硬性要求(memory fpga-keep-all-projects)。")
        print("     代价不是少几个文件:**dcp 丢了,事后换时序角重分析就做不到** ——")
        print("     §9.52 结掉「时序不收敛却能跑」那个悬案,靠的正是拿 post-route dcp")
        print("     换 Fast 角重分析(只读几分钟,不用重综合)。")
        print("  ⇒ 照 fpga/zcu102_psddr/build_ps_common.tcl 的尾部补上即可。")
        return 1
    print("\n[PASS] %d 份自己布线的 build 脚本都留了 post-route dcp + util/timing/power" % n_impl)
    return 0


if __name__ == "__main__":
    import aivado_io
    aivado_io.usage_if_help(__doc__, __file__)   # -h / --help:只印用法,不开跑
    sys.exit(main())
