#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""check_dead_defines.py —— build 脚本传的每个 `-verilog_define`,RTL 里得真有人读。

为什么有这个守卫:
  build 脚本里可能带着 **RTL 里一次都不出现**的宏,例如(两者都被 20 份 build 脚本带着):

    · `ACC_MAXI_DW=256` —— 全仓 `*.v/*.vh` 零命中。仓库自己的注释其实已经写了
      「ACC_MAXI_DW=256【不是解药】:只改对外口,ACC_DW 还是 128。保留它只是让内外都=256
      更一致(冗余)」(以前 PL DDR4 的 TinyStories 构建脚本 build_stage2_ts.tcl 里的注释,2026-12-09 随 PL DDR4 平台删了)。
    · `XBAR_INORDER_ID` —— 同样零命中。而它被 `models/dse_to_build.py`、
      `scripts/check_recipe_vs_deploy.py` 和踩坑总账一起称作「**三修缺一不可**」之一。
      而那个修在 `axi_xbar_Nto1.v` 里是**无条件形态**,不是门控的 ——
      `docs/archive/单一源性能收口-七模型板级实测-2026-09-06.md` 自己记着
      「crossbar(axi_xbar_Nto1.v)采用无条件形态而非门控:其 in-order id 队列
       在单笔在途时退化为原行为」。

  ⚠ 危害不是"多传一个宏"(那无害),而是**文档与代码对不上**:
  照「三修缺一不可」去理解的人,会以为少传 `XBAR_INORDER_ID` 就丢了那个修,
  于是不敢动它、也可能在别处照抄一个没有任何作用的宏当成关键开关。
  规则:**「命令行里有这个 -D」不等于「代码用了它」**
  (`UART_BIT_DIV` 在交付清单 `firmware_build` 里那个 `-D` 也是死的)。

判据:每个在 build 脚本 `-verilog_define` 里出现的宏名,必须在入库的 `*.v/*.vh`
  里至少被引用一次(`ifdef/ifndef/elsif/defined()/反引号取值` 都算),
  否则必须在下面 `KNOWN_DEAD` 里登记并写明"为什么留着"。
  **不要求删掉**:删宏要同步改 `check_recipe_vs_deploy` 两侧的 define 集合,
  风险大于收益,而且「有意保留的冗余」是合法选择 —— 本守卫只要求**说清楚**。

负对照:把 `ACC_MAXI_DW` 从 KNOWN_DEAD 里摘掉 -> 立刻 FAIL 并点名 20 份脚本。
"""
import io
import os
import re
import subprocess
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

#   已登记的死 define:每条都要写「为什么留着」+「谁会被它误导」。
KNOWN_DEAD = {
    "ACC_MAXI_DW":
        "有意保留的冗余。仓库以前的注释(PL DDR4 的 TinyStories 构建脚本,2026-12-09 删了)"
        "写着「★ACC_MAXI_DW=256【不是解药】:只改对外口,ACC_DW 还是 128。"
        "保留它只是让内外都=256 更一致(冗余)」——  真正的解药是全局 TOUT_T16。"
        "删它要同步改 check_recipe_vs_deploy 两侧的 define 集合,风险大于收益。",
    "DRAM_WIDE":
        "**传得最广的一个(47 份脚本)**,而入库 RTL 里零命中。原因有据:它当年门控的那条"
        "窄路已经被删掉了 —— gui/export_project.py 的注释写着「★2026-07 架构统一:加速器恒走宽路,"
        "+define+DRAM_WIDE【恒开】(关掉引用已删 u_dma_downsizer 的旧探针)」、"
        "「删 DRAM_DW==32 老路,不再有 u_dma_downsizer」。宏的消费者没了,宏留下了。"
        "☆它唯一还出现的地方是**未入库**的 fpga/zcu102_mbv2/ 旧导出残留里的一个 tb ——"
        "所以别被 grep 骗:扫磁盘会看到 1 处命中,扫入库文件才是 0。"
        "留着是为了与交付那几颗 bit 的 define 集合逐字一致;删它要同步改 47 份脚本 +"
        "check_recipe_vs_deploy 两侧,风险远大于收益。",
    "XBAR_INORDER_ID":
        "**最容易误导人的一个**。它被 dse_to_build.py / check_recipe_vs_deploy.py / 踩坑总账"
        "一起称作「三修缺一不可」之一,但 RTL 里零命中 —— 那个修在 axi_xbar_Nto1.v 里是"
        "**无条件形态**(docs/archive/单一源性能收口-七模型板级实测-2026-09-06.md 自己记着:"
        "「采用无条件形态而非门控:其 in-order id 队列在单笔在途时退化为原行为」)。"
        "⇒ 少传这个宏**不会**丢掉那个修;照「三修」字面理解的人会以为会丢。"
        "留着是为了与交付那几颗 bit 的 define 集合逐字一致(check_recipe_vs_deploy 在比这个)。",
}

RE_DEF = re.compile(r"-verilog_define\s+([A-Za-z_]\w*)")


def tracked(pathspec):
    out = subprocess.run(["git", "-c", "core.quotepath=false", "ls-files", "--", pathspec],
                         cwd=ROOT, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
    if out.returncode != 0:
        return None
    return sorted(l for l in out.stdout.decode("utf-8", "replace").splitlines() if l.strip())


def main():
    try:
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    except (AttributeError, ValueError):
        pass
    tcls = tracked("fpga/*.tcl")
    if tcls is None:
        print("[ERR] git ls-files 拿不到清单 —— 判据失效")
        return 1
    rtls = (tracked("src/*.v") or []) + (tracked("src/*.vh") or []) \
        + (tracked("fpga/*.v") or []) + (tracked("fpga/*.vh") or [])
    if not rtls:
        print("[ERR] 一个 RTL 文件都没找到 —— 判据失效")
        return 1
    rtl_text = []
    for r in rtls:
        try:
            rtl_text.append(io.open(os.path.join(ROOT, r), encoding="utf-8",
                                    errors="replace").read())
        except OSError:
            pass
    blob = "\n".join(rtl_text)

    used = {}
    for rel in tcls:
        try:
            s = io.open(os.path.join(ROOT, rel), encoding="utf-8", errors="replace").read()
        except OSError:
            continue
        for m in RE_DEF.finditer(s):
            used.setdefault(m.group(1), []).append(rel)

    print("---- build 脚本传过的 define:RTL 里有没有人读 ----")
    dead, ok_n = [], 0
    for mac in sorted(used):
        hit = re.search(r"\b" + re.escape(mac) + r"\b", blob) is not None
        if hit:
            ok_n += 1
        else:
            dead.append(mac)
    print("  共 %d 个宏,%d 个 RTL 里有人读,%d 个零命中" % (len(used), ok_n, len(dead)))

    bad = [m for m in dead if m not in KNOWN_DEAD]
    if dead:
        print("\n---- 零命中的 ----")
        for m in dead:
            why = KNOWN_DEAD.get(m)
            print("  %s %-18s 被 %d 份脚本传着" %
                  ("OK  " if why else "★未登记", m, len(set(used[m]))))
            if why:
                print("        理由:%s" % why[:260])
    if bad:
        print("\n[FAIL] %d 个宏在 RTL 里**一次都不出现**,而且没有登记理由:" % len(bad))
        for m in bad:
            print("  - %-18s 传它的脚本:%s" % (m, ", ".join(sorted(set(used[m]))[:4])))
        print("  ⇒ 危害不是「多传一个宏」,而是**文档与代码对不上**:")
        print("     照着宏名去理解行为的人会以为它是个开关,而它什么都不控制。")
        print("     (本仓库记过同一条:「命令行里有这个 -D」不等于「代码用了它」。)")
        print("  ⇒ 要么删掉它(注意同步 check_recipe_vs_deploy 两侧的 define 集合),")
        print("     要么在 KNOWN_DEAD 里写明为什么留着、以及它会误导谁。")
        return 1
    print("\n[PASS] 所有 -verilog_define 的宏 RTL 里都有人读,或已登记并写明理由")
    return 0


if __name__ == "__main__":
    import aivado_io
    aivado_io.usage_if_help(__doc__, __file__)   # -h / --help:只印用法,不开跑
    sys.exit(main())
