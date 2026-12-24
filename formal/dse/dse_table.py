#!/usr/bin/env python3
"""formal/dse/dse_table.py <表> <答案> —— 把 models/dse.py 的候选表导出来,给 `lake exe dseselect`(formal/DseSelectMain.lean)
用 Lean 的选择(formal/AivadoFormal/DseRd.lean 的 tableSelect / tablePickRd)重选一遍;答案文件是 Python 自己的选择,
scripts/check_dse_select_lean.py 拿两边逐项比(改进清单第 32 条)。

表(每行空格分隔):
  B <板子>                                                     换板子(zcu102、genesys2 各一遍)
  M <名字> <精度 0=int8 1=fp16> <有 depthwise> <有 GEMM 权重流> <有 INT8 卷积> <记录条数>
  X <序号> <Tout> <Tin> <缓存> <精度方案号> <MX 档号,没有 -1> <用 MX> <MX 读口位数> <平台> <GEMM 装载> <卷积装载>
    <目标值> <C_LUTeq×4 或 -1> <预算够(含读通路面积)> <第一档放不下的那档> <MX 档标定过> <格式面积有数>
                                                               unified_best(不钉)的一条记录,读通路按 rd_key 归一化;
                                                               读通路合不合法(rd_in_tree / rd_default_ok / array.read_half)
                                                               表里不给,由 Lean 自己判
  Q <Tout> <Tin,没给 -1> <mx=False>                             dse_to_build.pick_rd(model, Tout, mx=..., tin=...) 的一次调用
答案:
  C <名字> <selectable 选中的序号> <sel_all 选中的序号>(没有 -1)
  S <名字> <每条记录两位:selectable sel_all>
  P <名字> <Tout> <Tin> <mx=False> <平台> <GEMM> <卷积>          pick_rd 的结果

M 块:每个模型一块(不钉 unified_best),再加上 build_config 里 pick_rd 实际拿到的模型(pin_conv_wt_fmt 改过层表的,
名字后加 @pin;和原模型一样的就并在原模型那一块)。Q 行 = build_config(model) 走一遍时截下来的 pick_rd 调用(都不钉)。
"""
import contextlib
import glob
import io
import json
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.normpath(os.path.join(HERE, "..", ".."))
sys.path.insert(0, os.path.join(REPO, "models"))
sys.path.insert(0, HERE)
import dse  # noqa: E402
import dse_to_build  # noqa: E402
from dse_dump import b, qn  # noqa: E402


def _ub(model):
    with contextlib.redirect_stdout(io.StringIO()):
        return dse.unified_best(model, [{"layer": l} for l in model["layers"]])


def _int(v):
    assert float(v) == int(v), v       # 目标值是整数拍数(Lean 里是 Nat)
    return int(v)


def block(name, model, queries, tab, ans):
    ub = _ub(model)
    recs = ub["recs"] if ub else []
    plan = dse.precision_plan(model)
    ops = dse.rd_ops_present(model)
    dw = any(l.get("depthwise") for l in model["layers"])
    tab.append("M %s %d %d %d %d %d" % (name, b(dse.model_precision(model) == "fp16"), b(dw), b("gemm_wt" in ops),
                                        b("conv_wt" in ops), len(recs)))
    tiers = {}
    for i, r in enumerate(recs):
        bits, gw, cw = dse.rd_key(r["rd"], r["tout"])
        t = r["tier"]
        tid = -1 if t is None else tiers.setdefault((r["tout"], json.dumps(t, sort_keys=True, default=str)), len(tiers))
        ci = next(k for k, c in enumerate(plan["cands"]) if c["assign"] == r["cand"]["assign"])
        uses = t is not None
        tab.append("X %d %d %d %d %d %d %d %d %d %d %d %d %d %d %d %d %d" % (
            i, r["tout"], r["tin"], r["buf"], ci, tid, b(uses), int(t.get("rd_dw") or 256) if uses else 256, bits, gw, cw,
            _int(r["obj"]["value"]), qn(r["luteq"]), b(r["budget"]["ok"]), b(r["over_tier"]),
            b(t is None or t.get("calibrated")), b(dse._formats_area_ok(r["cand"]["assign"]))))
    idx = lambda x: next((i for i, r in enumerate(recs) if r is x), -1)
    ans.append("C %s %d %d" % (name, idx(ub["best_rec"]) if ub else -1, idx(ub["rd_best_all"]) if ub else -1))
    ans.append("S %s %s" % (name, "".join("%d%d" % (b(r["selectable"]), b(r["sel_all"])) for r in recs)))
    for (tout, tin, mxf, res) in queries:
        tab.append("Q %d %d %d" % (tout, -1 if tin is None else tin, b(mxf)))
        ans.append("P %s %d %d %d %d %d %d" % ((name, tout, -1 if tin is None else tin, b(mxf)) + tuple(dse.rd_key(res, tout))))


def main(tab_path, ans_path):
    tab, ans = [], []
    real = dse_to_build.pick_rd
    nq = 0
    for board in ("zcu102", "genesys2"):
        dse.set_board(board)
        tab.append("B %s" % board)
        ans.append("B %s" % board)
        for f in sorted(glob.glob(os.path.join(REPO, "models", "nets", "*.json"))):
            m = json.load(open(f, encoding="utf-8"))
            if not isinstance(m.get("layers"), list):
                continue
            name = os.path.splitext(os.path.basename(f))[0]
            blocks = {json.dumps(m, sort_keys=True): (name, m, [])}
            skipped = []

            def spy(model, tout, fixed=None, mx=None, tin=None):
                res = real(model, tout, fixed, mx=mx, tin=tin)
                if fixed:
                    skipped.append(fixed)       # 钉了的不进表(build_config(model) 不钉,这里不会有)
                    return res
                k = json.dumps(model, sort_keys=True)
                if k not in blocks:
                    blocks[k] = ("%s@pin%d" % (name, len(blocks)), model, [])
                blocks[k][2].append((tout, tin, mx is False, dict(res)))
                return res

            dse_to_build.pick_rd = spy
            try:
                with contextlib.redirect_stdout(io.StringIO()):
                    dse_to_build.build_config(m)
            finally:
                dse_to_build.pick_rd = real
            assert not skipped, (name, skipped)
            for (bn, bm, qs) in blocks.values():
                block(bn, bm, qs, tab, ans)
                nq += len(qs)
    dse.set_board("zcu102")
    for p, rows in ((tab_path, tab), (ans_path, ans)):
        with open(p, "w", encoding="utf-8", newline="\n") as fh:
            fh.write("\n".join(rows) + "\n")
    nm = sum(1 for r in tab if r.startswith("M "))
    nx = sum(1 for r in tab if r.startswith("X "))
    print("dse_table: %d 块(模型 × 板子)、%d 条记录、%d 次 pick_rd -> %s" % (nm, nx, nq, tab_path))


if __name__ == "__main__":
    if len(sys.argv) != 3:
        sys.exit(__doc__)
    main(sys.argv[1], sys.argv[2])
