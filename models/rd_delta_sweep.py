#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""rd_delta_sweep.py [δ …] —— 读通路选法里 δ(models/platform_rd.json 的 min_gain)的敏感性:对 models/nets/*.json 的每张层表
(DSE 跑的全部模型),δ 取 0 / 1% / 2% / 3% / 5% / 10%(或命令行给的值)时 DSE(unified_best,缺省 = 只选本树能建的)选哪个读通路、
估多少拍,哪些模型在哪个 δ 换了选择。

选法(dse._rd_pick,Lean DseRd.pick):每种平台位宽各取最好的一条,按位宽从窄到宽取第一个 T_b ≤ (1 + δ)·T_min 的。
所以每个模型的选择只在 δ 跨过 T_b / T_min − 1(b 比全体最好的那一档窄)时变 —— 表后面列出这些临界点,不只是六个采样点。

    python models/rd_delta_sweep.py            # 印 markdown(docs/rtl-cleanup/2026-12-10-lean-dse-stage2.md §7 的表就是它的输出)
    python models/rd_delta_sweep.py 0 0.04     # 自己给 δ
只读,不改任何文件;δ 在进程内临时改,跑完恢复。"""
import contextlib
import glob
import io
import json
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import dse  # noqa: E402

DELTAS = (0.0, 0.01, 0.02, 0.03, 0.05, 0.10)


def nets():
    out = []
    for f in sorted(glob.glob(os.path.join(HERE, "nets", "*.json"))):
        m = json.load(open(f, encoding="utf-8"))
        if isinstance(m.get("layers"), list):
            out.append((os.path.splitext(os.path.basename(f))[0], m))
    return out


def label(ub):
    bits, gw, cw = dse.rd_key(ub["rd"], ub["tout"])
    s = "%d" % bits
    if gw:
        s += " + GEMM 两行"
    if cw > 256:
        s += " + 卷积 512"
    if ub.get("mx_tier") is not None and int(ub["mx_tier"].get("rd_dw") or 256) == 512:
        s += "(MX 读口 512)"
    return s


def run(m, delta):
    reg = dse.platform_registry()
    old = reg["min_gain"]["value"]
    reg["min_gain"]["value"] = delta
    try:
        with contextlib.redirect_stdout(io.StringIO()):
            return dse.unified_best(m, [{"layer": L} for L in m["layers"]])
    finally:
        reg["min_gain"]["value"] = old


def thresholds(ub):
    """每种位宽最好的一条(能选的)对全体最好的比值 − 1:δ 跨过它时这个位宽才进门。"""
    best = {}
    for r in ub["recs"]:
        if not r["selectable"]:
            continue
        b = dse.rd_key(r["rd"])[0]
        if b not in best or r["obj"]["value"] < best[b]:
            best[b] = r["obj"]["value"]
    top = min(best.values())
    return {b: v / top - 1 for b, v in sorted(best.items())}


def main(argv):
    deltas = tuple(float(a) for a in argv) or DELTAS
    rows, flips = [], []
    for name, m in nets():
        ubs = [run(m, d) for d in deltas]
        cells = ["%s / %s" % (label(u), "{:,}".format(int(u["obj"]["value"]))) for u in ubs]
        rows.append("| %s | %s |" % (name, " | ".join(cells)))
        th = thresholds(run(m, 0.0))
        chosen = [dse.rd_key(u["rd"])[0] for u in ubs]
        changes = ["δ %g%% → %d 位" % (100 * d, c) for i, (d, c) in enumerate(zip(deltas, chosen)) if i and c != chosen[i - 1]]
        crit = "、".join("%d 位 %.2f%%" % (b, 100 * g) for b, g in th.items() if g > 0)
        flips.append("| %s | %s | %s |" % (name, ";".join(changes) or "不变", crit or "-"))
    out = ["| 模型 | " + " | ".join("δ = %g%%" % (100 * d) for d in deltas) + " |",
           "|---|" + "---|" * len(deltas)] + rows
    out += ["", "格子 = 选的平台读通路(位)/ 估的目标值(拍;层表走一遍,Qwen 两份是一次请求)。", "",
            "| 模型 | 在采样点之间换选择 | 每种位宽进门的 δ(T_b / T_min − 1;比它大就选这一档或更窄的) |", "|---|---|---|"] + flips
    print("\n".join(out))


if __name__ == "__main__":
    sys.stdout.reconfigure(encoding="utf-8")
    main(sys.argv[1:])
