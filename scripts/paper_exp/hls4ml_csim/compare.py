#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""compare.py —— 把真的 hls4ml C 仿真结果和 Lean 模型(Python 转写 + Lean 内核核对)、原来的"仿真"结果逐组对比,出汇总。

输入(都在工作目录里):tuples.json、results_public_w*.jsonl、results_bypass_w*.jsonl、lean_check.json、meta_*.json。
输出:--json 汇总 + 每组一条的记录;--csv 每组每种运行方式一行。

    python scripts/paper_exp/hls4ml_csim/compare.py --work ~/r2work/hls4ml1216 \
        --json docs/paper-data-2026-12-16/hls4ml-csim-results.json --csv docs/paper-data-2026-12-16/hls4ml-csim-tuples.csv

判定(每组、每种运行方式):
  rejected_by_frontend —— public 方式下 hls4ml 最后用的 RF 不是请求的 RF(它印了 WARNING 并换成最近的合法值)。
  ran / abort          —— 生成的 C++ 编译后跑出了结果 / 进程被 assert、信号或超时打断。
  agree                —— C 仿真的每个输出 = 模型在"实际用的 RF"上的输出(模型 = formal/secondgen/hls4ml_dense.py 的 run_kernel,
                          即原来那 1,274 次"仿真"用的同一个函数;它和 Lean 定义的一致性由 lean_check.py 让 Lean 内核核对)。
  equals_dense         —— C 仿真的每个输出 = 精确的 Dense 结果(b + W·x)。
"""
import argparse
import csv
import glob
import json
import os
import re
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(os.path.dirname(os.path.dirname(HERE)))
sys.path.insert(0, os.path.join(ROOT, "formal", "secondgen"))
import hls4ml_dense as hd  # noqa: E402


def scrub(s):
    """结果文件里不留主机路径 / 用户名。"""
    return re.sub("/" + "home" + r"/[^/\s\"']+", "~", s) if isinstance(s, str) else s


def load_results(work, mode):
    out = {}
    for p in sorted(glob.glob(os.path.join(work, "results_%s_w*.jsonl" % mode))):
        for line in open(p):
            if line.strip():
                r = json.loads(line)
                out[r["id"]] = r
    return out


def as_ints(v):
    if v is None:
        return None
    if all(float(k).is_integer() for k in v):
        return [int(k) for k in v]
    return list(v)


def judge(t, r, mode, lean):
    rec = {"id": t["id"], "n_in": t["n_in"], "n_out": t["n_out"], "rf": t["rf"], "group": t["group"], "mode": mode,
           "dense": t["ref"], "emu_out": t["emu_out"], "emu_oob": t["emu_oob"], "emu_right": t["emu_right"]}
    lc = lean.get(t["id"], {})
    rec["lean_kernel_eq_translit"] = lc.get("kernel")
    if r is None:
        rec["status"] = "missing"
        return rec
    rec["status"] = r["status"]
    rec["wall"] = r.get("wall")
    rf_used = (r.get("rf_used") or [None])[0]
    rec["rf_used"] = rf_used
    rec["kernel"] = (r.get("kernel") or [""])[0].replace("nnet::DenseResource_", "")
    rec["frontend_rejected"] = bool(mode == "public" and rf_used is not None and rf_used != t["rf"])
    rec["frontend_warning"] = bool(r.get("frontend_warning"))
    if r.get("message"):
        rec["message"] = scrub(r["message"])
    if rf_used is not None:
        if rf_used == t["rf"]:
            model, oob = t["emu_out"], t["emu_oob"]
        else:
            model, oob = hd.run_kernel(t["n_in"], t["n_out"], rf_used, t["x"], t["W"], t["b"])
            rec["lean_kernel_eq_translit"] = lc.get("kernel_moved")
        rec["model"] = model
        rec["model_oob"] = oob
        want = hd.kernel_of(t["n_in"], rf_used)
        rec["kernel_as_modelled"] = rec["kernel"] == {"leq": "rf_leq_nin", "rem0": "rf_gt_nin_rem0"}[want]
    if r["status"] == "ran":
        y = as_ints(r["csim"])
        rec["csim"] = y
        rec["agree"] = y == rec["model"]
        rec["equals_dense"] = y == t["ref"]
    return rec


def leq_with_tail(t, tail):
    """rf_leq_nin 核照抄一遍,但权重数组后面接上 tail(用来检验"越界读到的是内存里紧挨着的东西"这个解释)。"""
    n_in, n_out, rf = t["n_in"], t["n_out"], t["rf"]
    nm = n_in * n_out
    W = list(t["W"]) + list(tail)
    acc = list(t["b"]) + [0] * (nm + 8)
    ml = hd._cdiv(nm, min(n_in, rf))
    bf = hd._cdiv(nm, rf)
    ms = ml // n_out
    for ir in range(rf):
        w, inn, out, step = ir, ir, 0, 0
        for _ in range(bf):
            acc[out] += t["x"][inn] * W[w]
            w += rf
            inn += rf
            if inn >= n_in:
                inn = ir
            if step + 1 >= ms:
                step = 0
                out += 1
            else:
                step += 1
    return acc[:n_out]


def summarize(recs):
    s = {"tuples": len(recs)}
    s["status"] = {}
    for r in recs:
        s["status"][r["status"]] = s["status"].get(r["status"], 0) + 1
    ran = [r for r in recs if r["status"] == "ran"]
    s["ran"] = len(ran)
    s["agree_with_model"] = sum(r["agree"] for r in ran)
    s["disagree_with_model"] = sum(not r["agree"] for r in ran)
    s["equals_dense"] = sum(r["equals_dense"] for r in ran)
    s["not_equal_dense"] = sum(not r["equals_dense"] for r in ran)
    s["kernel_not_as_modelled"] = sum(not r.get("kernel_as_modelled", True) for r in recs)
    return s


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--work", required=True)
    ap.add_argument("--json", required=True)
    ap.add_argument("--csv", required=True)
    a = ap.parse_args()
    work = os.path.expanduser(a.work)
    tj = json.load(open(os.path.join(work, "tuples.json")))
    tuples = tj["tuples"]
    lean_all = {}
    lean_summary = None
    lp = os.path.join(work, "lean_check.json")
    if os.path.exists(lp):
        lj = json.load(open(lp))
        lean_all, lean_summary = lj["per_tuple"], lj["summary"]
    pub = load_results(work, "public")
    byp = load_results(work, "bypass")
    recs_pub = [judge(t, pub.get(t["id"]), "public", lean_all) for t in tuples]
    recs_byp = [judge(t, byp.get(t["id"]), "bypass", lean_all) for t in tuples if not t["tool"]]

    acc = [r for r in recs_pub if r["status"] != "missing" and not r["frontend_rejected"]]
    rej = [r for r in recs_pub if r["status"] != "missing" and r["frontend_rejected"]]
    summary = {
        "tuple_set": {"source": tj["source"], "counts": tj["counts"], "matches_stored_sweep": tj["matches_stored"]},
        "public": {
            "all": summarize(recs_pub),
            "accepted_by_frontend": summarize(acc),
            "rejected_by_frontend": dict(summarize(rej), by_group={
                g: sum(r["group"] == g for r in rej) for g in sorted({r["group"] for r in rej})},
                warning_printed=sum(r["frontend_warning"] for r in rej)),
        },
        "bypass": {
            "all": summarize(recs_byp),
            "B_tool_reject_registry_accept": summarize([r for r in recs_byp if r["group"].startswith("B")]),
            "C_registry_reject_cassert_pass": summarize([r for r in recs_byp if r["group"].startswith("C")]),
        },
        "lean_check": lean_summary,
    }
    cgrp = [r for r in recs_byp if r["group"].startswith("C") and r["status"] == "ran"]
    summary["bypass"]["C_detail"] = {
        "model_has_out_of_range_access": sum(r["model_oob"] > 0 for r in cgrp),
        "model_no_out_of_range_access": sum(r["model_oob"] == 0 for r in cgrp),
        "agree_when_no_out_of_range": sum(r["agree"] for r in cgrp if r["model_oob"] == 0),
        "agree_when_out_of_range": sum(r["agree"] for r in cgrp if r["model_oob"] > 0),
        "wrong_vs_dense": sum(not r["equals_dense"] for r in cgrp),
        "right_vs_dense": sum(r["equals_dense"] for r in cgrp),
        "emulation_said_wrong": sum(not r["emu_right"] for r in cgrp),
    }
    # C 组的进一步分析:原来的"仿真"里数值本身就错的有多少、只是因为越界才判错的有多少;
    # 真的 C 仿真的数值能不能用"权重数组后面第一个字节是 1、再后面是 0"解释(这次编译出来的 .so 里,权重数组后面紧挨着的是
    # myproject() 里的静态标志 loaded_weights,装完权重后等于 1;再后面是空对象、对齐填充和空指针,都是 0)
    tb = {t["id"]: t for t in tuples}
    lay = 0
    for r in cgrp:
        t = tb[r["id"]]
        assert t["kernel"] == "leq"
        r["layout_model"] = leq_with_tail(t, [1] + [0] * 64)
        lay += r["layout_model"] == r["csim"]
    summary["bypass"]["C_detail"].update({
        "emulation_value_wrong": sum(r["emu_out"] != r["dense"] for r in cgrp),
        "emulation_value_right_but_out_of_range": sum(r["emu_out"] == r["dense"] for r in cgrp),
        "csim_explained_by_flag_byte_after_weights": lay,
    })
    # 判定(对 / 错)层面:真的 C 仿真和原来的"仿真"结论是否一样
    both = [r for r in acc + recs_byp if r["status"] == "ran"]
    summary["verdict_vs_emulation"] = {
        "runs_at_requested_rf": len(both),
        "same_verdict": sum(r["equals_dense"] == r["emu_right"] for r in both),
        "different_verdict": sum(r["equals_dense"] != r["emu_right"] for r in both),
        "same_values": sum(r["csim"] == r["emu_out"] for r in both),
        "different_values": sum(r["csim"] != r["emu_out"] for r in both),
    }
    for mode in ("public", "bypass"):
        mp = os.path.join(work, "meta_%s.json" % mode)
        if os.path.exists(mp):
            summary[mode]["runs_meta"] = json.load(open(mp))
    dis = [r for r in recs_pub + recs_byp if r["status"] == "ran" and not r["agree"]]
    notran = [r for r in recs_pub + recs_byp if r["status"] != "ran"]
    keep = ("id", "n_in", "n_out", "rf", "group", "mode", "status", "rf_used", "kernel", "frontend_rejected",
            "csim", "model", "model_oob", "dense", "agree", "equals_dense", "lean_kernel_eq_translit", "layout_model", "message")
    slim = lambda r: {k: r[k] for k in keep if k in r}  # noqa: E731
    out = {"summary": summary, "disagreements": [slim(r) for r in dis], "not_run": [slim(r) for r in notran],
           "records": [slim(r) for r in recs_pub + recs_byp]}
    jp = os.path.join(ROOT, a.json) if not os.path.isabs(a.json) else a.json
    cp = os.path.join(ROOT, a.csv) if not os.path.isabs(a.csv) else a.csv
    os.makedirs(os.path.dirname(jp), exist_ok=True)
    with open(jp, "w", encoding="utf-8", newline="\n") as f:
        f.write("{\n \"summary\": " + json.dumps(summary, indent=1, ensure_ascii=False).replace("\n", "\n ") + ",\n")
        f.write(" \"disagreements\": [\n" + ",\n".join("  " + json.dumps(r) for r in out["disagreements"]) + "\n ],\n")
        f.write(" \"not_run\": [\n" + ",\n".join("  " + json.dumps(r) for r in out["not_run"]) + "\n ],\n")
        f.write(" \"records\": [\n" + ",\n".join("  " + json.dumps(r) for r in out["records"]) + "\n ]\n}\n")
    sp = lambda v: "" if v is None else " ".join(str(k) for k in v)  # noqa: E731
    with open(cp, "w", encoding="utf-8", newline="") as f:
        w = csv.writer(f, lineterminator="\n")
        w.writerow(["id", "n_in", "n_out", "rf_requested", "group", "mode", "status", "rf_used", "kernel",
                    "frontend_rejected", "csim", "model_at_rf_used", "model_out_of_range_accesses", "dense_exact",
                    "csim_eq_model", "csim_eq_dense", "lean_kernel_eq_model", "x", "W", "b"])
        tb = {t["id"]: t for t in tuples}
        for r in recs_pub + recs_byp:
            t = tb[r["id"]]
            w.writerow([r["id"], r["n_in"], r["n_out"], r["rf"], r["group"], r["mode"], r["status"],
                        r.get("rf_used", ""), r.get("kernel", ""), int(r.get("frontend_rejected", False)),
                        sp(r.get("csim")), sp(r.get("model")), r.get("model_oob", ""), sp(r["dense"]),
                        "" if "agree" not in r else int(r["agree"]),
                        "" if "equals_dense" not in r else int(r["equals_dense"]),
                        "" if r.get("lean_kernel_eq_translit") is None else int(r["lean_kernel_eq_translit"]),
                        sp(t["x"]), sp(t["W"]), sp(t["b"])])
    print(json.dumps(summary, indent=1, ensure_ascii=False))
    print("disagreements:", len(dis), " not run:", len(notran))
    return 0


if __name__ == "__main__":
    sys.exit(main())
