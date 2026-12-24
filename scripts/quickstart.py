#!/usr/bin/env python3
# -*- coding: utf-8 -*-
r"""quickstart.py —— 一条命令走完整条链路,并且**看到结果**。

    python aivado.py quickstart                      # 默认 resnet20(最小、最快)
    python aivado.py quickstart --model models/nets/vgg16.json
    python aivado.py quickstart --keep               # 保留导出目录(默认用临时目录)
    python aivado.py quickstart --no-sim             # 只到"生成工程"为止,不跑仿真

为什么有这个:三条能力(算子→SoC 组装 / 解析式 DSE / 工程自动生成)各自都能跑,
  但第一次用的人要先读 README、再挑命令、再进导出目录找脚本 —— 而**最有说服力的那一步**
  (生成的 SoC 在 RTL 仿真里跑出 golden 位级比对)藏在导出树的 `run_sim.sh` 里。
  这个脚本把「模型规格 → 选硬件 → 生成完整工程 → 仿真出位级比对」串成一条命令,
  每步打耗时,末尾明确写出**证明了什么、以及不证明什么**。

它不新增任何能力,只是把现成的三步按顺序跑一遍并把关键行摘出来 ——
  所以它坏了就说明链路真的坏了(与 scripts/check_flow_smoke.py 互补:
  那个不跑仿真、只保证前三步在干净 clone 里不断)。
"""
import argparse
import io
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from aivado_i18n import T  # noqa: E402  中英输出(默认中文;AIVADO_LANG=en 出英文)
from prepare_model import BIT_TIME  # noqa: E402  出 bit 的时长:全仓库只留这一种说法
PY = sys.executable


def sh(cmd, **kw):
    return subprocess.run(cmd, cwd=ROOT, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                          text=True, encoding="utf-8", errors="replace", **kw)


def step(n, title):
    print("\n" + "─" * 72)
    print("[%d/%d] %s" % (n, 3, title))
    print("─" * 72)


def wsl_path(p):
    """Windows 路径 -> WSL 路径(仿真必须在 WSL 里跑:Verilator 在那边)。
       ⚠别调 `wsl wslpath`:反斜杠在传参时会被吃掉,路径变成 `C:Users<name>…`。
       自己换算,零依赖。"""
    p = os.path.abspath(p)
    drive, rest = os.path.splitdrive(p)
    if not drive:
        return p.replace("\\", "/")
    return "/mnt/" + drive[0].lower() + rest.replace("\\", "/")


def main():
    try:                                               # 输出编码要先设:--help 在 parse_args 里就打印,晚了在 cp1252 的管道上会报 UnicodeEncodeError
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    except (AttributeError, ValueError):
        pass
    ap = argparse.ArgumentParser(prog="python aivado.py quickstart", description=T("一条命令走完 模型→DSE→工程→仿真",
                                               "one command: model → DSE → project → simulation"))
    ap.add_argument("--model", default=os.path.join("models", "nets", "resnet20.json"),
                    help=T("模型层表(默认 models/nets/resnet20.json)", "model layer table (default models/nets/resnet20.json)"))
    ap.add_argument("--dest", help=T("导出目录(默认临时目录;给了就用它)",
                                     "export directory (default: a temporary one; used as given)"))
    ap.add_argument("--keep", action="store_true", help=T("保留导出目录并打印路径", "keep the export directory and print its path"))
    ap.add_argument("--no-sim", action="store_true", help=T("只到生成工程为止,不跑仿真",
                                                            "stop after generating the project, no simulation"))
    a = ap.parse_args()
    a.model = a.model.replace(chr(92), "/")      # 提示里印的路径统一用正斜杠,能直接贴进 bash
    try:
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    except (AttributeError, ValueError):
        pass

    if not os.path.exists(os.path.join(ROOT, a.model)) and not os.path.exists(a.model):
        print(T("找不到模型层表: %r", "model layer table not found: %r") % a.model, file=sys.stderr)
        print(T("  现成可用的在 models/nets/ 下;`python aivado.py dse <不存在的路径>` 会列出来。",
                "  ready-made ones are under models/nets/; `python aivado.py dse <a path that does not exist>` lists them."),
              file=sys.stderr)
        return 1

    dest = a.dest or tempfile.mkdtemp(prefix="aivado_quickstart_")
    tmp_made = not a.dest
    t_all = time.time()
    print(T("Aivado quickstart —— 模型: %s", "Aivado quickstart -- model: %s") % a.model)
    print(T("  这条命令会依次跑:① 解析式 DSE 选硬件 ② 生成完整 SoC 工程 ③ 在 RTL 仿真里对 golden",
            "  this command runs, in order: ① analytical DSE picks the hardware ② generate the full SoC project "
            "③ compare against the golden reference in RTL simulation"))

    # ---------------- ① DSE ----------------
    step(1, T("解析式 DSE —— 在资源预算内选硬件配置(不综合、不跑仿真)",
              "analytical DSE -- pick a hardware configuration within the resource budget (no synthesis, no simulation)"))
    t = time.time()
    r = sh([PY, os.path.join("models", "dse.py"), a.model, "--brief"])
    if r.returncode != 0:
        print(r.stdout)
        print(T("★DSE 失败(见上)。", "★DSE failed (see above)."), file=sys.stderr)
        return 1
    #   下面按 dse.py 报告里的固定字样取行;子进程继承同一个 AIVADO_LANG,所以字样跟着语言走(两种原文都在 dse.py)。
    pick = [l for l in r.stdout.splitlines() if T("ZCU102 最优", "ZCU102 best") in l]
    lower = [l for l in r.stdout.splitlines() if T("逐层各选自己最优硬件的总和", "Sum over layers, each on its own best hardware") in l]
    #   dse 报告开头那段「结论」(硬件 / 一次推理 / 时间花在哪 / 最慢的层)原样转达;
    #     「逐层各选自己最优硬件的总和」是做不到的下界,不摘到这里。
    out_lines = r.stdout.splitlines()
    concl = []
    _ck = T("结论", "Conclusion")
    if any(l.startswith(_ck) for l in out_lines):
        i0 = next(i for i, l in enumerate(out_lines) if l.startswith(_ck))
        for l in out_lines[i0 + 1:]:
            if l.startswith("="):
                break
            concl.append(l)
    for l in (concl or (lower + pick)):
        print("  " + l.strip())
    #   有多少层是「未建模」兜底的,是导入自己模型的人最需要先知道的:dse 的那段汇总原样转达。
    un = [l for l in r.stdout.splitlines()
          if T("★★未建模层", "★★Unmodeled layers") in l
          or (l.strip().startswith(T(("它们套的是", "下面那些总拍数"), ("They use the generic", "The totals below"))))]
    for l in un:
        print("  " + l.strip())
    if un:
        print(T("  (完整清单在 `python aivado.py dse %s --brief` 里)", "  (full list in `python aivado.py dse %s --brief`)") % a.model)
    print(T("  (%.1f 秒。每层一行的报告:python aivado.py dse %s —— 去掉 --brief;再加 --full 看每层各自的最优配置)",
            "  (%.1f s. One line per layer: python aivado.py dse %s -- without --brief; add --full for each layer's own best configurations)")
          % (time.time() - t, a.model))

    # ---------------- ② 生成工程 ----------------
    step(2, T("工程自动生成 —— RTL + 测试台 + 内存映射 + 驱动 + 上板脚本",
              "project generation -- RTL + testbenches + memory map + driver + board scripts"))
    t = time.time()
    r = sh([PY, os.path.join("models", "dse_to_build.py"), a.model, "--generate", dest])
    if r.returncode != 0:
        print(r.stdout[-3000:])
        print(T("★生成失败(见上)。", "★generation failed (see above)."), file=sys.stderr)
        return 1
    #   这两句来自 gui/export_project.py 的统计行和 models/dse_to_build.py,同样跟着语言走
    for key in T(("rtl.f 收录 RTL", "DSE 选:"), ("RTL files listed in rtl.f", "DSE picked:")):
        for l in r.stdout.splitlines():
            if key in l:
                print("  " + l.strip())
    runs = sorted(f for f in os.listdir(dest) if f.startswith("run_") and f.endswith(".sh"))
    print(T("  导出目录: %s", "  export directory: %s") % dest)
    print(T("  一键脚本: %s", "  one-step scripts: %s") % "  ".join(runs))
    print(T("  (%.1f 秒)", "  (%.1f s)") % (time.time() - t))

    # ---------------- ③ 仿真 ----------------
    rc = 0
    sim_state = "skipped"          # 末尾的结论必须按**实际发生**的写,不能默认「跑过了」
    sim_hint = ""
    if a.no_sim:
        step(3, T("RTL 仿真 —— 已按 --no-sim 跳过", "RTL simulation -- skipped (--no-sim)"))
        sim_hint = "cd %s && bash run_sim.sh" % dest
        if a.keep or a.dest:
            print(T("  想看这一步:%s", "  to run this step: %s") % sim_hint)
        else:
            #   不带 --keep 时导出目录跑完就删,不能让人 cd 进去(复验 round2b 的 C20)
            print(T("  想看这一步:去掉 --no-sim 重跑;或者加 --keep 留下导出目录,进去跑 bash run_sim.sh",
                    "  to run this step: re-run without --no-sim; or add --keep to keep the export directory and run bash run_sim.sh there"))
    else:
        step(3, T("RTL 仿真 —— 生成的 SoC 跑一遍,输出与 golden 逐位比对",
                  "RTL simulation -- run the generated SoC, compare the output bit by bit with the golden reference"))
        op = "convint8" if "run_convint8.sh" in runs else ""
        t = time.time()
        if os.name == "nt":
            wp = wsl_path(dest)
            sim_hint = T("在 WSL 里:cd %s && bash run_sim.sh %s", "in WSL: cd %s && bash run_sim.sh %s") % (wp, op)
            sim = subprocess.run(["wsl", "--", "bash", "-lc",
                                  "cd '%s' && bash run_sim.sh %s" % (wp, op)],
                                 stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                                 text=True, encoding="utf-8", errors="replace")
        else:
            sim_hint = "cd %s && bash run_sim.sh %s" % (dest, op)
            sim = subprocess.run(["bash", "run_sim.sh"] + ([op] if op else []), cwd=dest,
                                 stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                                 text=True, encoding="utf-8", errors="replace")
        out = sim.stdout.splitlines()
        #   先分清「没跑成」是哪一种,再谈判定行。下面这些字样是导出的脚本自己印的(gui/export_project.py 的 run_sim.sh /
        #     run_<算子>.sh 模板、src/operator/tb_common/verilator_env.sh),中英两种都认:
        #       编译没过      ★编译没过 / ★the build failed       —— Verilator 在、但 RTL 或 C++ 编不过;后面跟着它摘出来的 %Error 行
        #       驱动没编过    ★驱动没编过 / ★the driver did not compile —— 裸机固件没编出来(多半是 RISC-V 工具链)
        #       没有 Verilator  ✗ 找不到 Verilator / ✗ Verilator 版本 … 太低(英文:Verilator not found / is too old)
        #       不适用        退出码 3:这个台验不了本工程的配置(导出时判定,没编没跑,脚本说了原因)
        #     以前只要没抓到判定行就一律说「常见原因:没装 Verilator」—— 编译报错(例如顶层少端口)时这句话把人引到错的方向。
        def _after(marks, n):
            """第一条含 marks 之一的行和它后面最多 n 行(到空行 / 分隔线为止);没有返回 []。"""
            for i, l in enumerate(out):
                if any(m in l for m in marks):
                    tail = []
                    for x in out[i + 1:i + 1 + n]:
                        if not x.strip() or x.strip().startswith("==="):
                            break
                        tail.append(x)
                    return [l] + tail
            return []
        build_fail = _after(("★编译没过", "★the build failed"), 12)
        drv_fail = _after(("★驱动没编过", "★the driver did not compile"), 20)
        no_vl = _after(("找不到 Verilator", "Verilator not found", "太低(需 >=5.0", "is too old (need >= 5.0"), 8)
        #   只取真的判定行。导出的 run_sim.sh 在结论后面还印几行以括号开头的说明,不摘它们;
        #     以 ⚠ 开头的是「这个台没覆盖什么」的提示(里面有 PASS 这个词),单独印,不算判定。
        verdict = [l for l in out
                   if re.search(r"PASS|FAIL|全对|mismatch|result small error", l)
                   and not l.strip().startswith(("(", "(", "#", "⚠"))]
        if sim.returncode == 3 and not (build_fail or drv_fail or no_vl):
            sim_state = "na"
            rc = 3
            for l in (_after(("★不适用", "★NOT APPLICABLE"), 6) or out[-8:]):
                print("  " + l.strip())
        elif build_fail:
            sim_state = "build_fail"
            rc = 1
            print(T("  ★RTL 编译没过 —— Verilator 装着、也跑了,是它(或 C++ 编译器)报了错;不是没装 Verilator。头几条:",
                    "  ★the RTL build failed -- Verilator is installed and ran; it (or the C++ compiler) reported errors. "
                    "This is not a missing Verilator. The first ones:"))
            for l in build_fail:
                print("    " + l.strip())
        elif drv_fail:
            sim_state = "build_fail"
            rc = 1
            print(T("  ★裸机驱动没编过(仿真还没开始;多半是 RISC-V 工具链,`python aivado.py doctor` 会探):",
                    "  ★the bare-metal driver did not compile (the simulation never started; usually the RISC-V toolchain, "
                    "`python aivado.py doctor` probes it):"))
            for l in drv_fail:
                print("    " + l.strip())
        elif no_vl:
            sim_state = "no_tool"
            rc = 1
            print(T("  ★没有可用的 Verilator(要 ≥5.0),仿真没跑:", "  ★no usable Verilator (need ≥5.0); the simulation did not run:"))
            for l in no_vl:
                print("    " + l.strip())
            #   指向 doctor:它几秒就能确认缺的是不是这个(连 WSL 那边的 Verilator 一起探)。
            print(T("     (想一秒确认装没装:`python aivado.py doctor` —— "
                    "它连 WSL 那边的 Verilator / 裸机工具链一起探)",
                    "     (to check in a second: `python aivado.py doctor` -- "
                    "it also probes Verilator / the bare-metal toolchain inside WSL)"))
        else:
            for l in verdict[-4:]:
                print("  " + l.strip())
                #   「★FAIL …… 前几条:」后面那几行(tb 报的头几条不符)不含 PASS / FAIL 字样,以前摘不到,这句话后面是空的
                if l.rstrip().rstrip(":\uff1a").endswith(("前几条", "The first ones")):
                    i = out.index(l)
                    for x in out[i + 1:i + 9]:
                        if not x.strip() or x.strip().startswith("==="):
                            break
                        print("      " + x.strip())
            if sim.returncode == 0 and verdict and not any("FAIL" in l or "mismatch" in l
                                                           for l in verdict):
                sim_state = "pass"
            elif sim.returncode != 0 or any("FAIL" in l or "mismatch" in l for l in verdict):
                sim_state = "fail"
                rc = 1
            if not verdict:
                print(T("  ★没抓到判定行,也不是编译报错 / 缺 Verilator 那几种 —— 把最后 20 行原样贴出来:",
                        "  ★no verdict line found, and it is none of the known cases (build error / missing Verilator) -- "
                        "here are the last 20 lines as-is:"))
                print(T("     (环境有没有问题:`python aivado.py doctor` 几秒能查完,它连 WSL 那边的 Verilator / 裸机工具链一起探)",
                        "     (to rule out the environment: `python aivado.py doctor` takes seconds and also probes Verilator / "
                        "the bare-metal toolchain inside WSL)"))
                for l in out[-20:]:
                    print("    " + l)
        #   这个台没有覆盖本工程配置里的哪些部分(导出时写进脚本的;每次跑印两遍,这里转达一遍)
        unc = _after(("⚠ 这个算子级的台没有覆盖", "⚠ this operator-level testbench does not cover"), 6)
        for l in unc:
            print("  " + l.strip())
        if sim.returncode != 0:
            print(T("  ★仿真退出码 %d —— 原因在上面那几行。", "  ★simulation exit code %d -- the reason is in the lines above.") % sim.returncode)
        print(T("  (%.1f 秒)", "  (%.1f s)") % (time.time() - t))

    # ---------------- 收尾 ----------------
    print("\n" + "=" * 72)
    print(T("总耗时 %.1f 秒", "total time %.1f s") % (time.time() - t_all))
    #   这一段必须按**实际发生**的写:仿真没跑成就不能说「跑出了逐位比对」。
    if sim_state == "pass":
        print(T("证明了什么:模型层表 → DSE 选出的硬件 → 生成的完整 SoC 工程 →",
                "What this proved: model layer table → hardware chosen by DSE → generated full SoC project →"))
        print(T("  在 RTL 仿真里跑出与 golden 的逐位比对(上面那行判定就是结果)。这条链路是通的。",
                "  a bit-by-bit comparison with the golden reference in RTL simulation (the verdict line above). The chain works."))
        #   说清第三步跑的是什么:导出工程的 run_sim.sh,生成的 SoC 上这个模型用到的算子的一个小用例
        #     (比如 INT8 卷积一层、1152 个输出),不是把整个网络从头跑到尾。
        print(T("  ⚠ 第三步跑的是算子级的用例(生成的 SoC + 驱动,跑这个模型用到的算子的一个小形状),",
                "  ⚠ step 3 runs an operator-level test case (generated SoC + driver, one small shape of an operator this model uses),"))
        print(T("    不是把整个网络的每一层跑一遍;整网的金标准在板上(见下)。",
                "    not every layer of the whole network; the whole-network golden check is on the board (see below)."))
    elif sim_state == "fail":
        print(T("结果:前两步(DSE / 生成工程)通了,但第三步仿真没过 —— 见上面的判定行。",
                "Result: the first two steps (DSE / project generation) worked, but step 3, simulation, failed -- see the verdict lines above."))
        print(T("  这条链路现在是断的,别把它当成「跑通了」。", "  The chain is broken right now; do not treat it as working."))
    elif sim_state == "build_fail":
        print(T("结果:前两步(DSE / 生成工程)通了,但生成出来的工程第三步编译没过(仿真没有开始)—— 报的错在上面。",
                "Result: the first two steps (DSE / project generation) worked, but the generated project did not build in step 3 "
                "(the simulation never started) -- the errors are above."))
        print(T("  这是生成的工程或环境的问题,不是「仿真结果不对」;这条链路现在是断的。",
                "  This is a problem of the generated project or the environment, not a wrong simulation result; the chain is broken right now."))
    elif sim_state == "no_tool":
        print(T("结果:前两步(DSE / 生成工程)通了;第三步没跑 —— 这台机器上没有可用的 Verilator(≥5.0)。还没有位级证据。",
                "Result: the first two steps (DSE / project generation) worked; step 3 did not run -- no usable Verilator (≥5.0) "
                "on this machine. There is no bit-level evidence yet."))
    elif sim_state == "na":
        print(T("结果:前两步(DSE / 生成工程)通了;第三步不适用 —— 导出工程里的算子级台验不了这套配置(原因在上面),没有编也没有跑。",
                "Result: the first two steps (DSE / project generation) worked; step 3 is not applicable -- the operator-level "
                "testbench in the exported project cannot exercise this configuration (reason above); nothing was built or run."))
        print(T("  这不是 FAIL,也不是 PASS:这套配置还没有位级证据(退出码 3)。",
                "  This is neither FAIL nor PASS: there is no bit-level evidence for this configuration yet (exit code 3)."))
    else:
        print(T("证明了什么:前两步通了 —— 模型层表 → DSE 选出的硬件 → 生成出完整 SoC 工程。",
                "What this proved: the first two steps work -- model layer table → hardware chosen by DSE → full SoC project generated."))
        print(T("  ⚠第三步(RTL 仿真对 golden)这次没跑,所以还没有位级证据。补跑:",
                "  ⚠step 3 (RTL simulation vs. golden) did not run this time, so there is no bit-level evidence yet. To run it:"))
        if a.keep or a.dest:
            print("    %s" % (sim_hint or ("cd %s && bash run_sim.sh" % dest)))
        else:
            #   没带 --keep:导出目录是临时的,末尾就删,所以不印「cd <那个目录>」,改说怎么留下它。
            print(T("    python aivado.py quickstart%s            # 不带 --no-sim 重跑,连仿真一起做",
                    "    python aivado.py quickstart%s            # re-run without --no-sim to include the simulation")
                  % ((" --model " + a.model) if a.model else ""))
            print(T("    python aivado.py quickstart%s --keep --no-sim   # 或者留下导出目录(会印出路径),进去自己跑 bash run_sim.sh",
                    "    python aivado.py quickstart%s --keep --no-sim   # or keep the export directory (its path is printed) and run bash run_sim.sh there")
                  % ((" --model " + a.model) if a.model else ""))
    print(T("不证明什么(别当成这些都验过了):", "What this does NOT prove (do not take these as verified):"))
    print(T("  · 不证明估算准 —— 那要板级实测,见 `python models/verify_calib.py`",
            "  · that the estimates are accurate -- that needs board measurements, see `python models/verify_calib.py`"))
    print(T("    (现状:44 个算子×模型点,|误差| 最大 19.8% / 平均 3.6%,细节 docs/DSE-逐算子标定.md)",
            "    (today: 40 operator×model points, per-operator |error| max 19.8% / mean 3.6%, details in docs/DSE-逐算子标定.md (Chinese, English summary at the top))"))
    print(T("  · 不证明生成的 RTL 能综合到时序收敛 —— 那要 Vivado:导出工程里 `bash fpga/zcu102/scripts/run_stage2.sh` 建的是这个导出工程自己的 bit;",
            "  · that the generated RTL synthesizes and meets timing -- that needs Vivado: `bash fpga/zcu102/scripts/run_stage2.sh` inside the "
            "exported project builds that project's own bit;"))
    print(T("    仓库里现成模型的 bit(部署清单认的那一颗)用 `python aivado.py build <模型>`。%s",
            "    for the bit of a model that ships in this repo (the one the manifests expect) use `python aivado.py build <model>`. %s") % (BIT_TIME + T("。", ".")))
    #   清单份数直接数文件,不写死:清单份数和去重后的模型数不是一回事(vgg16 和 vgg16_t32 是同一个网络的两档)。
    _nman = len([f for f in os.listdir(os.path.join(ROOT, "models", "deploy"))
                 if f.endswith(".json") and not f.startswith("check")]) \
        if os.path.isdir(os.path.join(ROOT, "models", "deploy")) else 0
    print(T("  · 不证明能上板出正确结果 —— 那要板子,见 `python aivado.py deploy`"
            "(%s)", "  · that it gives correct results on the board -- that needs the board, see `python aivado.py deploy`"
            " (%s)") % (T("%d 份部署清单", "%d deployment manifests") % _nman if _nman
                         else T("models/deploy/ 下的部署清单", "the deployment manifests under models/deploy/")))
    print(T("下一步:", "Next:"))
    print(T("  python aivado.py dse %s        # 每层一行的报告(--full 更细)", "  python aivado.py dse %s        # one line per layer (--full for more)") % a.model)
    print(T("  python aivado.py prepare --all                  # 上板:每个模型的 bit / 固件 / 权重还差什么",
            "  python aivado.py prepare --all                  # for the board: what each model lacks (bit / firmware / weights)"))
    print(T("  python aivado.py import-hf <HF目录|config.json> -o work/我的模型.json   # work/ 不进仓库;层表的格式见 docs/层表与固件规格-格式.md",
            "  python aivado.py import-hf <HF dir|config.json> -o work/my_model.json   # work/ is git-ignored; layer-table format: docs/层表与固件规格-格式.md (bilingual)"))
    print(T("  自己的模型要上板:docs/从自己的模型到板上.md", "  bringing your own model to the board: docs/从自己的模型到板上.md (English first)"))
    print(T("  python aivado.py gui                            # 算子画布(自己连)",
            "  python aivado.py gui                            # operator canvas (wire it yourself)"))
    if a.keep or a.dest:
        print(T("导出目录保留在: %s", "export directory kept at: %s") % dest)
    elif sim_state in ("fail", "build_fail", "na"):
        #   没过的时候把现场留下:日志、编译输出都在里面,删了就只能重跑一遍才能查(没带 --keep 也留)
        print(T("导出目录保留在: %s(第三步没过,留着查;日志在它的 sim/ 下。查完自己删)",
                "export directory kept at: %s (step 3 did not pass, so it is kept for inspection; the logs are under its sim/. "
                "Delete it when done)") % dest)
        if sim_hint:
            print(T("  重跑这一步:%s", "  to re-run this step: %s") % sim_hint)
    elif tmp_made:
        shutil.rmtree(dest, ignore_errors=True)
        print(T("(导出目录是临时的,已删;想留下用 --keep)", "(the export directory was temporary and has been deleted; use --keep to keep it)"))
    print("=" * 72)
    return rc


if __name__ == "__main__":
    sys.exit(main())
