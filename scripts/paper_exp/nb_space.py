#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""第 1 步:七个模型在 ZCU102 上的真实候选空间(dse.py 自己枚举的那张表)。

输出(docs/paper-data-2026-12-16/):
  noise-baselines-space.json       每个模型的候选数、合法数、各种不可选原因的计数、工具的选择、估的延迟和成本、
                                   最好和次好之间的间隔、枚举一遍要多久;
  noise-baselines-candidates.json  完整的候选表,一行一个候选(第 3、4 步读它)。

用法:python scripts/paper_exp/nb_space.py
"""
import collections
import hashlib
import os
import platform
import sys

import nb_common as C
import nb_io


def summarize(sp):
    cands, meta = sp["cands"], sp["meta"]
    pick = cands[sp["pick"]]
    legal = [c for c in cands if c["legal"]]
    best = min(c["value"] for c in legal)
    vals = sorted(set(c["value"] for c in legal))
    flags = collections.Counter()
    for c in cands:
        for k, v in c["flags"].items():
            if v:
                flags[k] += 1
    #   每个不合法的候选归到一个主要原因(按下面的次序取第一个成立的),合计 = 候选数 - 合法数
    order = ["premise_refused", "over_tier", "over_budget", "mx_area_unknown", "mx_tier_uncalibrated", "format_area_unknown",
             "rd_would_hang", "rd_not_in_tree", "rd_not_default"]
    first = collections.Counter()
    for c in cands:
        if not c["legal"]:
            first[next(k for k in order if c["flags"][k])] += 1
    fits = [c for c in cands if c["value"] is not None and not c["flags"]["over_budget"] and not c["flags"]["over_tier"]
            and not c["flags"]["mx_area_unknown"]]
    #   「估得出来、而且比工具选的还快」的不合法候选:不看规则只看估计的话会被排到前面的那些
    faster_illegal = [c for c in cands if (not c["legal"]) and c["value"] is not None and c["value"] < best]
    hz = meta["soc_freq_hz"]
    s = dict(meta)
    s.update({
        "n_illegal_by_flag": dict(flags), "n_illegal_by_first_reason": dict(first),
        "n_budget_fitting": len(fits) + meta["n_premise_refused"],
        "n_budget_fitting_legal": len(legal),
        "pick": {"idx": pick["idx"], "label": pick["label"], "cycles": pick["value"], "ms": pick["value"] / hz * 1e3,
                 "luteq": pick["luteq"], "lut": pick["lut"], "dsp": pick["dsp"], "bram36": pick["bram"],
                 "lut_frac_of_device": pick["lut"] / meta["budget"]["lut_total"]},
        "n_legal_distinct_latency": len(vals),
        "n_legal_tied_at_best": sum(1 for c in legal if c["value"] == best),
        "gap_to_second_distinct_pct": (vals[1] / vals[0] - 1) * 100 if len(vals) > 1 else None,
        "n_legal_within_1pct": sum(1 for c in legal if c["value"] <= best * 1.01),
        "n_legal_within_5pct": sum(1 for c in legal if c["value"] <= best * 1.05),
        "n_legal_within_10pct": sum(1 for c in legal if c["value"] <= best * 1.10),
        "legal_latency_max_over_min": max(c["value"] for c in legal) / best,
        "n_illegal_estimated_faster_than_pick": len(faster_illegal),
        "fastest_estimated_overall": min((c for c in cands if c["value"] is not None), key=lambda c: c["value"])["label"],
        "fastest_estimated_overall_legal": min((c for c in cands if c["value"] is not None), key=lambda c: c["value"])["legal"],
        "time_total_s": meta["time_explore_s"] + meta["time_unified_best_s"],
        "time_per_estimated_candidate_ms": meta["time_unified_best_s"] / meta["n_estimated"] * 1e3,
    })
    return s


def input_hashes():
    """SHA-256 of the files the result depends on (CRLF folded to LF, so Windows and Linux checkouts agree)."""
    files = ["models/dse.py", "models/premise_check.py", "models/premises.json", "models/precision_formats.json",
             "models/platform_rd.json", "gui/ops_builtin.json"]
    files += ["models/nets/%s.json" % key for key, _ in C.MODELS]
    out = {}
    for f in files:
        with open(os.path.join(nb_io.REPO, f), "rb") as fh:
            out[f] = hashlib.sha256(fh.read().replace(b"\r\n", b"\n")).hexdigest()
    return out


def main():
    out = {"_doc": "dse.py 自己枚举的候选空间(ZCU102)。value = dse 的目标值(拍);legal = dse 的 selectable;"
                   "脚本 scripts/paper_exp/nb_space.py。",
           "candidates_file": nb_io.CAND_FILE, "python": platform.python_version(),
           "inputs_sha256_lf": input_hashes(), "models": {}}
    tables = {}
    for key, name in C.MODELS:
        sp = C.enumerate_space(key, timing_repeats=7)
        s = summarize(sp)
        s["paper_name"] = name
        tables[key] = sp["cands"]
        out["models"][key] = s
        p = s["pick"]
        sys.stdout.write("%-10s cand %4d  est %4d  legal %4d  pick %-55s %12d cyc  %9.3f ms  C_LUTeq %s  enum %.3f s\n" % (
            name, s["n_candidates"], s["n_estimated"], s["n_legal"], p["label"], p["cycles"], p["ms"],
            "%.0f" % p["luteq"] if p["luteq"] else "-", s["time_total_s"]))
    path = C.write_json("noise-baselines-space.json", out)
    print("wrote", C.rel(path))
    print("wrote", C.rel(nb_io.write_candidates(tables)))


if __name__ == "__main__":
    main()
