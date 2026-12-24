#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""lean_check.py —— 让 Lean 自己(内核)去算 Lean 模型在每组数据上的输出,核对 Python 转写。

为什么不用 #eval / 编译后运行:模型里的累加器是函数 `Nat → Int`,编译出来的代码每读一次累加器就把前面的循环重算一遍,
RF 稍大就是指数时间(试过,n_in = n_out = 12 的组跑不完)。Lean 内核求值带缓存,同样的定义几秒就算完,所以这里对每组数据
生成几条 `example : … := by decide +kernel`,由内核按定义展开去验证(这是仓库里跑具体数值一贯的做法):

  (1) (List.range n_out).map (leqKernel 或 rem0Kernel n_in n_out rf x W b) = Python 转写 run_kernel 的输出
  (2) (List.range n_out).map (dense n_in x W b) = Python 的 dense_ref
  (3) hlsValid n_in n_out rf = Python 转写的 hls_validate_rf;用 leq 核的组再加 cAssertLeq = Python 的 c_asserts

哪一条不成立,Lean 在那一行报错,这里按行号记到对应的组上。选核规则同 hls4ml 的 core_templates.py:RF ≤ n_in 用 leqKernel。
下标超出数组时 x、W、b 取 0(和转写"越界按 0 算"同一个约定)。hls4ml 前端会改 RF 的组,对改成的 RF 再验一遍 (1)(转写重新算)。
另外做反向对照:取若干组把期望输出改错一个数,这些 example 必须全部报错,否则说明检查是空的。

    python scripts/paper_exp/hls4ml_csim/lean_check.py --tuples ~/r2work/hls4ml1216/tuples.json --work ~/r2work/hls4ml1216 --jobs 2

Hls4mlDense.lean(没有 import)原样编译成 .olean 放在工作目录的 lean/ 下,不碰仓库里的 formal/.lake。
命令在 formal/ 目录下执行,elan 用的就是 formal/lean-toolchain 指定的版本(4.36.0)。
"""
import argparse
import json
import os
import re
import subprocess
import sys
import time
from concurrent.futures import ThreadPoolExecutor

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(os.path.dirname(os.path.dirname(HERE)))
FORMAL = os.path.join(ROOT, "formal")
SRC = os.path.join(FORMAL, "AivadoFormal", "SecondGen", "Hls4mlDense.lean")
sys.path.insert(0, os.path.join(FORMAL, "secondgen"))
HEAD = "import AivadoFormal.SecondGen.Hls4mlDense\nopen Aivado.SecondGen.Hls4ml\n"
CHUNK = 40


def L(v):
    return "[" + ", ".join(str(int(k)) for k in v) + "]"


def fn(v):
    return "(fun i => (%s : List Int).getD i 0)" % L(v)


def kernel_stmt(t, rf, expect):
    k = "leqKernel" if rf <= t["n_in"] else "rem0Kernel"
    return "example : (List.range %d).map (%s %d %d %d %s %s %s) = %s := by decide +kernel" % (
        t["n_out"], k, t["n_in"], t["n_out"], rf, fn(t["x"]), fn(t["W"]), fn(t["b"]), L(expect))


def statements(t, hd):
    """这一组的全部语句:[(kind, lean 语句)]。"""
    out = [("kernel", kernel_stmt(t, t["rf"], t["emu_out"]))]
    out.append(("dense", "example : (List.range %d).map (dense %d %s %s %s) = %s := by decide +kernel" % (
        t["n_out"], t["n_in"], fn(t["x"]), fn(t["W"]), fn(t["b"]), L(t["ref"]))))
    b = lambda v: "true" if v else "false"  # noqa: E731
    out.append(("hlsValid", "example : hlsValid %d %d %d = %s := by decide +kernel" % (
        t["n_in"], t["n_out"], t["rf"], b(t["tool"]))))
    if t["rf"] <= t["n_in"]:
        out.append(("cAssertLeq", "example : cAssertLeq %d %d %d = %s := by decide +kernel" % (
            t["n_in"], t["n_out"], t["rf"], b(t["c_assert"]))))
    if t["rf_tool_would_use"] != t["rf"]:
        mv, _ = hd.run_kernel(t["n_in"], t["n_out"], t["rf_tool_would_use"], t["x"], t["W"], t["b"])
        out.append(("kernel_moved", kernel_stmt(t, t["rf_tool_would_use"], mv)))
    return out


def run_file(path, env):
    t0 = time.time()
    r = subprocess.run(["lean", path], cwd=FORMAL, env=env, capture_output=True, text=True)
    bad = sorted({int(m.group(1)) for m in re.finditer(r":(\d+):\d+: error", r.stdout + r.stderr)})
    return bad, r.returncode, time.time() - t0, (r.stdout + r.stderr)[-600:]


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--tuples", required=True)
    ap.add_argument("--work", required=True)
    ap.add_argument("--jobs", type=int, default=2)
    ap.add_argument("--controls", type=int, default=40, help="反向对照的组数")
    a = ap.parse_args()
    import hls4ml_dense as hd
    work = os.path.expanduser(a.work)
    tuples = json.load(open(os.path.expanduser(a.tuples)))["tuples"]
    libdir = os.path.join(work, "lean")
    os.makedirs(os.path.join(libdir, "AivadoFormal", "SecondGen"), exist_ok=True)
    gen = os.path.join(work, "lean_gen")
    os.makedirs(gen, exist_ok=True)
    env = dict(os.environ)
    env["PATH"] = os.path.expanduser("~/.elan/bin") + os.pathsep + env.get("PATH", "")
    ver = subprocess.run(["lean", "--version"], cwd=FORMAL, env=env, capture_output=True, text=True).stdout.strip()
    t_all = time.time()
    r = subprocess.run(["lean", "-o", os.path.join(libdir, "AivadoFormal", "SecondGen", "Hls4mlDense.olean"), SRC],
                       cwd=FORMAL, env=env, capture_output=True, text=True)
    if r.returncode != 0:
        sys.stderr.write(r.stdout + r.stderr)
        return 1
    env["LEAN_PATH"] = libdir
    files = []   # (path, {行号: (id, kind)})
    for c in range(0, len(tuples), CHUNK):
        lines, where = HEAD.splitlines(), {}
        for t in tuples[c:c + CHUNK]:
            for kind, stmt in statements(t, hd):
                lines.append(stmt)
                where[len(lines)] = (t["id"], kind)
        p = os.path.join(gen, "chk_%03d.lean" % (c // CHUNK))
        with open(p, "w", newline="\n") as f:
            f.write("\n".join(lines) + "\n")
        files.append((p, where))
    # 反向对照:每隔若干组取一组,把期望输出的第一个数加 1,必须报错
    step = max(1, len(tuples) // a.controls)
    ctl = tuples[::step][:a.controls]
    lines, cwhere = HEAD.splitlines(), {}
    for t in ctl:
        bad = list(t["emu_out"])
        bad[0] += 1
        lines.append(kernel_stmt(t, t["rf"], bad))
        cwhere[len(lines)] = t["id"]
    cpath = os.path.join(gen, "control_neg.lean")
    with open(cpath, "w", newline="\n") as f:
        f.write("\n".join(lines) + "\n")
    with ThreadPoolExecutor(max_workers=max(1, min(a.jobs, 8))) as ex:
        res = list(ex.map(lambda fw: run_file(fw[0], env), files + [(cpath, cwhere)]))
    per = {t["id"]: {} for t in tuples}
    trouble = []
    for (p, where), (bad, rc, dt, tail) in zip(files, res[:-1]):
        unknown = [b for b in bad if b not in where]
        if unknown or (rc != 0 and not bad):
            trouble.append({"file": os.path.basename(p), "rc": rc, "lines": unknown, "tail": tail})
        for ln, (tid, kind) in where.items():
            per[tid][kind] = ln not in bad
    cbad, crc, _, ctail = res[-1]
    control = {"cases": len(cwhere), "rejected": sum(ln in cbad for ln in cwhere)}
    n_stmt = sum(len(w) for _, w in files)
    kinds = {}
    for tid, d in per.items():
        for k, v in d.items():
            kinds.setdefault(k, [0, 0])[0 if v else 1] += 1
    summary = {"lean_version": ver, "source": "formal/AivadoFormal/SecondGen/Hls4mlDense.lean",
               "method": "decide +kernel", "tuples": len(tuples), "statements": n_stmt,
               "by_kind_ok_fail": kinds, "negative_control": control, "trouble": trouble,
               "wall_s": round(time.time() - t_all, 1), "jobs": a.jobs}
    with open(os.path.join(work, "lean_check.json"), "w") as f:
        json.dump({"summary": summary, "per_tuple": per}, f)
    print(json.dumps(summary, indent=1))
    ok = not trouble and control["rejected"] == control["cases"] and all(v[1] == 0 for v in kinds.values())
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
