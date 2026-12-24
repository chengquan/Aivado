#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""第 2 步:估计器噪声实验(在真实候选空间上)。

问题:如果延迟 / 资源估计差到 ±x%,工具选的那一个还是不是真正最好的?不是的话慢多少(遗憾)?

口径(全部是仿真,没有板上数):
  - 参考真值 = dse.py 的估计本身(延迟 = 目标值,资源 = 预算检查用的 LUT / DSP / BRAM 估值);
  - 「有噪声的估计」= 参考值 × 每个候选一个乘性因子 f;
  - 选型用 dse 自己的 _rd_pick(nb_common.tool_pick),合法集合用 dse 自己的 selectable;
  - 遗憾 = 选中候选的参考延迟 / 合法集合里最小的参考延迟 - 1。

延迟噪声三种分布(x = 噪声幅度):
  uniform_iid    f ~ U(1 - x, 1 + x),每个候选独立;
  lognormal_iid  ln f ~ N(0, s),s = ln(1 + x) / 1.96(约 95% 的因子落在 [1 / (1 + x), 1 + x]),每个候选独立;
  uniform_group  f ~ U(1 - x, 1 + x),「数值格式 × 读通路」相同的候选共用一个因子(阵列 / 缓存 / MX 行数不同的
                 候选一起偏)。板上量到的误差是这个样子:同一种格式、同一种读通路的设计偏在一边。
资源噪声(另一组):f 乘在候选的 LUT / DSP / BRAM 估值上(三项同一个因子),工具按带噪声的估值判装不装得下,
  再在它认为装得下的里面按参考延迟选。看三件事:选到参考值其实超预算的候选的比例;把真正最好的误判成超预算造成的遗憾;
  工具选的那一个自己的估值乘上因子后越过预算线的比例(pick_crosses_cap_pct;反过来读就是「估低了 x%,它实际超预算线」)。

每个 (模型, 分布, x) 2000 次试验,随机数种子固定(numpy default_rng([SEED, 模型号, 分布号, 档号]))。

用法:python scripts/paper_exp/nb_noise.py [--trials 2000]
"""
import argparse
import platform
import sys
import time

import numpy as np

import nb_common as C

SEED = 20261216
LEVELS = [0.0, 0.02, 0.05, 0.10, 0.15, 0.20, 0.30]
DISTS = ["uniform_iid", "lognormal_iid", "uniform_group"]
TOPK = [1, 2, 4, 8]


def draw(rng, dist, x, n, groups):
    """n 个候选的乘性因子。groups = 每个候选的组号(uniform_group 用)。"""
    if x == 0:
        return np.ones(n)
    if dist == "uniform_iid":
        return rng.uniform(1 - x, 1 + x, n)
    if dist == "lognormal_iid":
        return np.exp(rng.normal(0.0, np.log1p(x) / 1.96, n))
    if dist == "uniform_group":
        g = rng.uniform(1 - x, 1 + x, int(groups.max()) + 1)
        return g[groups]
    raise ValueError(dist)


def stats(reg):
    reg = np.asarray(reg, dtype=float) * 100.0
    return {"miss_rate_pct": float((reg > 0).mean() * 100), "regret_mean_pct": float(reg.mean()),
            "regret_p95_pct": float(np.percentile(reg, 95)), "regret_max_pct": float(reg.max())}


def latency_arm(sp, mi, trials):
    cands, recs = sp["cands"], sp["recs"]
    L = [c["idx"] for c in cands if c["legal"]]
    T = np.array([cands[i]["value"] for i in L], dtype=float)
    best = T.min()
    pos = {i: k for k, i in enumerate(L)}
    #   自检:不加噪声时,这里的选法就是 dse 的选择
    if C.tool_pick(recs, L, T.tolist()) != sp["pick"]:
        raise AssertionError("tool_pick does not reproduce the dse pick for " + sp["meta"]["model"])
    #   分组:数值格式 × 读通路(平台位宽、GEMM 一拍几行、卷积装载位宽、MX 读口)
    gkey = [(cands[i]["attrs"]["prec"], cands[i]["attrs"]["rd_bits"], cands[i]["attrs"]["gemm_rows"],
             cands[i]["attrs"]["conv_wt"], cands[i]["attrs"]["mx_rd_dw"]) for i in L]
    gid = {k: j for j, k in enumerate(sorted(set(gkey)))}
    groups = np.array([gid[k] for k in gkey])
    #   不看合法性、只看估计的排法(对照):全部估得出来的候选
    A = [c["idx"] for c in cands if c["value"] is not None]
    TA = np.array([cands[i]["value"] for i in A], dtype=float)
    legalA = np.array([cands[i]["legal"] for i in A])
    gkeyA = [(cands[i]["attrs"]["prec"], cands[i]["attrs"]["rd_bits"], cands[i]["attrs"]["gemm_rows"],
              cands[i]["attrs"]["conv_wt"], cands[i]["attrs"]["mx_rd_dw"]) for i in A]
    gidA = {k: j for j, k in enumerate(sorted(set(gkeyA)))}
    groupsA = np.array([gidA[k] for k in gkeyA])
    pick_luteq = cands[sp["pick"]]["luteq"]
    out = {"n_legal": len(L), "n_groups": len(gid), "dists": {}}
    for di, dist in enumerate(DISTS):
        rows = []
        for li, x in enumerate(LEVELS):
            rng = np.random.default_rng([SEED, mi, di, li])
            reg_tool, changed, dcost = [], 0, []
            reg_k = {k: [] for k in TOPK}
            unf_illegal = 0
            for _ in range(trials):
                f = draw(rng, dist, x, len(L), groups)
                noisy = T * f
                p = C.tool_pick(recs, L, noisy.tolist())
                reg_tool.append(T[pos[p]] / best - 1)
                changed += (p != sp["pick"])
                if pick_luteq and cands[p]["luteq"]:
                    dcost.append(cands[p]["luteq"] / pick_luteq - 1)
                order = np.argsort(noisy, kind="stable")
                for k in TOPK:
                    reg_k[k].append(T[order[:k]].min() / best - 1)
                fa = draw(rng, dist, x, len(A), groupsA)
                unf_illegal += (not legalA[int(np.argmin(TA * fa))])
            r = {"x_pct": x * 100, "tool": stats(reg_tool), "pick_changed_pct": changed / trials * 100,
                 "pick_luteq_delta_mean_pct": float(np.mean(dcost) * 100) if dcost else None,
                 "topk": {str(k): stats(reg_k[k]) for k in TOPK},
                 "unfiltered_top1_illegal_pct": unf_illegal / trials * 100}
            rows.append(r)
        out["dists"][dist] = rows
    return out


def resource_arm(sp, mi, trials):
    cands, recs, meta = sp["cands"], sp["recs"], sp["meta"]
    b = meta["budget"]
    #   候选池:估得出来、别的条件都过(只差预算这一项)的候选
    P = [c["idx"] for c in cands if c["value"] is not None and c["other_ok"] and c["mx_area_known"]]
    T = np.array([cands[i]["value"] for i in P], dtype=float)
    lut = np.array([cands[i]["lut"] for i in P], dtype=float) / b["lut_cap"]
    dsp = np.array([cands[i]["dsp"] for i in P], dtype=float) / b["dsp"]
    bram = np.array([(cands[i]["bram"] or 0.0) for i in P], dtype=float) / b["bram36"]
    use = np.maximum(np.maximum(lut, dsp), bram)          # 离预算最近的那一项占预算的比例(> 1 = 超预算)
    true_ok = use <= 1.0
    if [i for i, ok in zip(P, true_ok) if ok] != [c["idx"] for c in cands if c["legal"]]:
        raise AssertionError("resource pool does not reproduce the legal set for " + meta["model"])
    best = T[true_ok].min()
    pos = {i: k for k, i in enumerate(P)}
    out = {"n_pool": len(P), "n_pool_over_budget": int((~true_ok).sum()),
           "pick_budget_use": float(use[pos[sp["pick"]]]),
           "min_over_budget_use": float(use[~true_ok].min()) if (~true_ok).any() else None,
           "n_over_budget_faster_than_pick": int(((~true_ok) & (T < best)).sum()), "dists": {}}
    for di, dist in enumerate(DISTS[:2]):
        rows = []
        for li, x in enumerate(LEVELS):
            rng = np.random.default_rng([SEED, mi, 10 + di, li])
            n_over = n_none = n_wrong = n_cross = 0
            reg = []
            kp = pos[sp["pick"]]
            for _ in range(trials):
                f = draw(rng, dist, x, len(P), None)
                seen = (use * f) <= 1.0
                n_cross += (not seen[kp])
                idx = [i for i, ok in zip(P, seen) if ok]
                if not idx:
                    n_none += 1
                    n_wrong += 1
                    continue
                p = C.tool_pick(recs, idx, [T[pos[i]] for i in idx])
                k = pos[p]
                if not true_ok[k]:
                    n_over += 1
                    n_wrong += 1
                else:
                    r = T[k] / best - 1
                    reg.append(r)
                    n_wrong += (r > 0)
            st = stats(reg) if reg else {"miss_rate_pct": None, "regret_mean_pct": None, "regret_p95_pct": None,
                                         "regret_max_pct": None}
            rows.append({"x_pct": x * 100, "pick_crosses_cap_pct": n_cross / trials * 100,
                         "pick_over_budget_pct": n_over / trials * 100,
                         "no_candidate_pct": n_none / trials * 100, "wrong_pick_pct": n_wrong / trials * 100,
                         "regret_when_feasible": st, "n_feasible_picks": len(reg)})
        out["dists"][dist] = rows
    return out


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--trials", type=int, default=2000)
    a = ap.parse_args()
    out = {"_doc": "估计器噪声实验:参考真值 = dse.py 的估计,噪声是仿真的乘性因子;选型用 dse._rd_pick。"
                   "脚本 scripts/paper_exp/nb_noise.py。",
           "seed": SEED, "trials": a.trials, "levels_pct": [x * 100 for x in LEVELS], "dists": DISTS, "topk": TOPK,
           "lognormal_sigma": "ln(1+x)/1.96", "group_key": "precision candidate x read path (rd_bits, gemm_rows, conv_wt, mx_rd_dw)",
           "python": platform.python_version(), "numpy": np.__version__, "models": {}}
    for mi, (key, name) in enumerate(C.MODELS):
        t0 = time.perf_counter()
        sp = C.enumerate_space(key)
        res = {"paper_name": name, "latency_noise": latency_arm(sp, mi, a.trials), "resource_noise": resource_arm(sp, mi, a.trials)}
        res["wall_s"] = time.perf_counter() - t0
        out["models"][key] = res
        u = res["latency_noise"]["dists"]["uniform_iid"]
        sys.stdout.write("%-10s uniform iid: " % name + "  ".join(
            "%g%%: miss %.1f%% reg %.2f/%.2f/%.2f" % (r["x_pct"], r["tool"]["miss_rate_pct"], r["tool"]["regret_mean_pct"],
                                                      r["tool"]["regret_p95_pct"], r["tool"]["regret_max_pct"]) for r in u) + "\n")
        sys.stdout.flush()
    path = C.write_json("noise-baselines-noise.json", out)
    print("wrote", C.rel(path))


if __name__ == "__main__":
    main()
