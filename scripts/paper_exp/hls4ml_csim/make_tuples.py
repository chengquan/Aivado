#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""make_tuples.py —— 取回 formal/secondgen/hls4ml_dense.py 的 sweep_rf 当时"仿真"的那 1,274 组数据。

做法:不重写扫描循环,直接调原脚本的 sweep_rf(nmax=32, simmax=12, seed=1),只把它里面的 run_kernel 换成
"先记下参数、再照原样算"的包装。这样拿到的 (n_in, n_out, rf, x, W, b) 就是原脚本用过的那一批,随机数顺序也一样。
每组另外记:hls4ml 的 Python 检查(tool)、登记表(registry)、C assert(c_assert)三个判定,原脚本算出来的输出、
越界次数和精确的 Dense 结果。最后和 formal/secondgen/sweep_results.json 里存的计数核对,不一致就退出码 1。

    python scripts/paper_exp/hls4ml_csim/make_tuples.py --out ~/r2work/hls4ml1216/tuples.json

不需要 hls4ml,普通 Python 3 就能跑(约 1 分钟)。
"""
import argparse
import json
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(os.path.dirname(os.path.dirname(HERE)))
SG = os.path.join(ROOT, "formal", "secondgen")
sys.path.insert(0, SG)
import hls4ml_dense as hd  # noqa: E402


def capture():
    seen = []
    orig = hd.run_kernel

    def wrapped(n_in, n_out, rf, x, W, b):
        out, oob = orig(n_in, n_out, rf, x, W, b)
        seen.append({"n_in": n_in, "n_out": n_out, "rf": rf, "x": list(x), "W": list(W), "b": list(b),
                     "emu_out": list(out), "emu_oob": oob})
        return out, oob

    hd.run_kernel = wrapped
    try:
        sw = hd.sweep_rf(nmax=32, simmax=12, seed=1)
    finally:
        hd.run_kernel = orig
    return seen, sw


def classify(t):
    n_in, n_out, rf = t["n_in"], t["n_out"], t["rf"]
    t["tool"] = bool(hd.hls_validate_rf(n_in, n_out, rf))
    t["registry"] = not hd.check("layer:dense_resource", hd.env_resource(n_in, n_out, rf))
    t["c_assert"] = bool(hd.c_asserts(n_in, n_out, rf))
    t["kernel"] = hd.kernel_of(n_in, rf)
    t["ref"] = hd.dense_ref(n_in, n_out, t["x"], t["W"], t["b"])
    t["emu_right"] = t["emu_out"] == t["ref"] and t["emu_oob"] == 0
    # 三个互不相交的子集:A = hls4ml 接受;B = hls4ml 拒绝、登记表接受(论文的 516);C = 登记表拒绝、C assert 放行(论文的 62)
    if t["tool"]:
        t["group"] = "A_tool_accept"
    elif t["registry"]:
        t["group"] = "B_tool_reject_registry_accept"
    else:
        t["group"] = "C_registry_reject_cassert_pass"
    valid = hd.hls_valid_rfs(n_in, n_out)
    t["rf_tool_would_use"] = hd.hls_closest_rf(valid, rf)
    return t


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", required=True)
    a = ap.parse_args()
    seen, sw = capture()
    tuples = [classify(t) for t in seen]
    for k, t in enumerate(tuples):
        t["id"] = "t%04d_%d_%d_%d" % (k, t["n_in"], t["n_out"], t["rf"])
    cnt = {"tuples": len(tuples),
           "A_tool_accept": sum(t["group"].startswith("A") for t in tuples),
           "B_tool_reject_registry_accept": sum(t["group"].startswith("B") for t in tuples),
           "C_registry_reject_cassert_pass": sum(t["group"].startswith("C") for t in tuples),
           "emu_wrong_in_C": sum((not t["emu_right"]) and t["group"].startswith("C") for t in tuples),
           "emu_right_in_B": sum(t["emu_right"] and t["group"].startswith("B") for t in tuples),
           "emu_wrong_registry_accept": sum((not t["emu_right"]) and t["registry"] for t in tuples),
           "registry_accept_cassert_fail": sum(t["registry"] and not t["c_assert"] for t in tuples),
           "tool_accept_cassert_fail": sum(t["tool"] and not t["c_assert"] for t in tuples),
           "distinct_configs": len({(t["n_in"], t["n_out"], t["rf"]) for t in tuples})}
    with open(os.path.join(SG, "sweep_results.json"), encoding="utf-8") as f:
        stored = json.load(f)["rf"]["simulation"]
    now = sw["simulation"]
    keys = ["simulated", "reg_accept_wrong", "reg_reject_cassert_pass_wrong", "reg_reject_cassert_pass_right",
            "tool_rej_reg_acc_right", "tool_rej_reg_acc_sim"]
    same = all(stored[k] == now[k] for k in keys)
    same = same and cnt["tuples"] == stored["simulated"]
    same = same and cnt["C_registry_reject_cassert_pass"] == stored["reg_reject_cassert_pass_wrong"]
    same = same and cnt["B_tool_reject_registry_accept"] == stored["tool_rej_reg_acc_sim"]
    res = {"source": "formal/secondgen/hls4ml_dense.py sweep_rf(nmax=32, simmax=12, seed=1)",
           "counts": cnt, "stored_simulation": {k: stored[k] for k in keys},
           "rerun_simulation": {k: now[k] for k in keys}, "matches_stored": same, "tuples": tuples}
    out = os.path.expanduser(a.out)
    os.makedirs(os.path.dirname(out), exist_ok=True)
    with open(out, "w", encoding="utf-8", newline="\n") as f:
        json.dump(res, f)
        f.write("\n")
    print(json.dumps({"counts": cnt, "matches_stored": same}, indent=1))
    return 0 if same else 1


if __name__ == "__main__":
    sys.exit(main())
