#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""bench_flow.py —— 量论文那两个「时间」头号指标:DSE 耗时 与 工程生成耗时。

    python scripts/bench_flow.py                 # 默认 5 个模型,每项跑 1 次
    python scripts/bench_flow.py --repeat 3      # 跑 3 次取最小值(计时更稳)
    python scripts/bench_flow.py -m vgg16 deit_small
    python scripts/bench_flow.py --no-generate   # 只量 DSE(快)

为什么要有这个:论文的两个头号指标里,**误差**那两个已经有脚本可复算
  (`models/verify_calib.py` / `models/verify_hwcost.py`),而**时间**那两个
  ——「DSE 23–3065 ms」「工程生成 3.01–4.43 s」—— 由这个脚本重跑出来(否则别人要核只能自己拿秒表)。

**它不在 `scripts/check_all.py` 里**,故意的:耗时是**机器相关**的量,把它写成"必须落在某区间"
  的守卫,换台机器就红,那种红是噪声不是信号。所以这里只**测量并打印**,与论文区间并排给你看,
  退出码只反映"跑通了没有",不对快慢下判断。
  (同理:`scripts/check_claimed_numbers.py` 只盯误差那几个数字,不盯这里的耗时。)

口径:
  - 量的是 `python aivado.py <子命令>` 的**墙钟**(子进程),和 docs 里那两组数字同一口径;
  - `--repeat N` 取 **最小值**(最小值最抗噪:调度抖动只会让它变大);
  - generate 写到临时目录,跑完删;首次跑会有文件系统缓存冷启动,所以想要可比数字请 `--repeat 3`。
"""
import argparse
import os
import shutil
import subprocess
import sys
import tempfile
import time

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
PY = sys.executable

#   论文头号指标(见 docs/Aivado-论文对齐.md):只用来并排对照,不作为判据
PAPER_DSE = (0.023, 3.065)      # 秒
PAPER_GEN = (3.01, 4.43)        # 秒

DEFAULT_MODELS = ["vgg16", "resnet20", "mobilenetv2", "deit_small", "qwen05b"]


def timed(cmd, repeat):
    """跑 repeat 次,返回 (最小墙钟秒, 是否都成功, 最后一次的错误尾巴)。"""
    best, ok, err = None, True, ""
    for _ in range(repeat):
        t0 = time.perf_counter()
        r = subprocess.run(cmd, cwd=ROOT, capture_output=True, text=True,
                           encoding="utf-8", errors="replace")
        dt = time.perf_counter() - t0
        if r.returncode != 0:
            ok = False
            err = ((r.stderr or "") + (r.stdout or ""))[-300:]
            break
        best = dt if best is None else min(best, dt)
    return best, ok, err


def main():
    try:                                               # 输出编码要先设:--help 在 parse_args 里就打印,晚了在 cp1252 的管道上会报 UnicodeEncodeError
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    except (AttributeError, ValueError):
        pass
    ap = argparse.ArgumentParser(description="量 DSE / 工程生成 的耗时")
    ap.add_argument("-m", "--models", nargs="+", default=DEFAULT_MODELS)
    ap.add_argument("--repeat", type=int, default=1, help="每项跑几次取最小值(默认 1)")
    ap.add_argument("--no-generate", action="store_true", help="只量 DSE")
    a = ap.parse_args()
    try:
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    except (AttributeError, ValueError):
        pass

    print("量的是 `python aivado.py …` 的墙钟,取 %d 次里的最小值。" % a.repeat)
    print("★耗时是机器相关量,所以本脚本**不在** scripts/check_all.py 里,也不判定快慢。")
    print("  本机:%s,Python %s\n" % (sys.platform, sys.version.split()[0]))
    print("%-14s %12s %12s   %s" % ("模型", "DSE", "generate", "说明"))
    print("-" * 66)

    tmp = tempfile.mkdtemp(prefix="aivado_bench_")
    rc = 0
    dse_all, gen_all = [], []
    try:
        for m in a.models:
            spec = os.path.join("models", "nets", m + ".json")
            if not os.path.exists(os.path.join(ROOT, spec)):
                print("%-14s %12s %12s   (没有 %s)" % (m, "-", "-", spec))
                continue
            t_dse, ok, err = timed([PY, "aivado.py", "dse", spec], a.repeat)
            note = ""
            if not ok:
                rc = 1
                note = "★dse 失败:" + err.replace("\n", " ")[:60]
            else:
                dse_all.append(t_dse)
            t_gen = None
            if ok and not a.no_generate:
                dest = os.path.join(tmp, m)
                t_gen, ok2, err2 = timed([PY, "aivado.py", "generate", spec, dest, "--force"], a.repeat)   # 重复计时导到同一目录
                if not ok2:
                    rc = 1
                    note = "★generate 失败:" + err2.replace("\n", " ")[:56]
                else:
                    gen_all.append(t_gen)
                shutil.rmtree(dest, ignore_errors=True)
            print("%-14s %12s %12s   %s"
                  % (m,
                     "%.0f ms" % (t_dse * 1000) if t_dse else "-",
                     "%.2f s" % t_gen if t_gen else ("-" if a.no_generate else "-"),
                     note))
    finally:
        shutil.rmtree(tmp, ignore_errors=True)

    print("-" * 66)
    if dse_all:
        print("DSE       本机 %.0f–%.0f ms   | 论文 %.0f–%.0f ms"
              % (min(dse_all) * 1000, max(dse_all) * 1000,
                 PAPER_DSE[0] * 1000, PAPER_DSE[1] * 1000))
    if gen_all:
        print("generate  本机 %.2f–%.2f s   | 论文 %.2f–%.2f s"
              % (min(gen_all), max(gen_all), PAPER_GEN[0], PAPER_GEN[1]))
    print("\n★别把这两行当「通过/不通过」读 —— 它只说「在这台机器上是这么快」。"
          "论文区间并排放着,是为了让你自己判断量级对不对。")
    return rc


if __name__ == "__main__":
    sys.exit(main())
