#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""第 4 步:从三份结果 JSON 生成报告 docs/paper-data-2026-12-16/noise-baselines.md 和两张图。

报告里的每个数都从 JSON 里取(表格和正文里的数字都是),不手抄。板上实测的估计误差那一张表是从仓库的记录里抄的,
表里逐行写了出处,不是这次算的。

用法:python scripts/paper_exp/nb_report.py          (没有 matplotlib 时只出报告,不出图)
"""
import json
import os

import sys

HERE = os.path.dirname(os.path.abspath(__file__))
if HERE not in sys.path:
    sys.path.insert(0, HERE)
import nb_io  # noqa: E402
from nb_io import OUT_DIR, REPO  # noqa: E402

ORDER = ["resnet20", "vgg16", "resnet50", "vit_small", "deit_small", "gpt2_small", "qwen05b"]
METHOD_ZH = {"random": "随机", "sa": "模拟退火", "nsga2": "NSGA-II", "gp_bo": "GP 贝叶斯", "tpe": "TPE", "cd": "坐标下降"}
DIST_ZH = {"uniform_iid": "均匀、逐候选独立", "lognormal_iid": "对数正态、逐候选独立", "uniform_group": "均匀、同格式同读通路共用一个因子"}
#   分类色:固定次序,不循环(蓝、橙、青、黄、品红、绿、紫);每条线另有不同的标记
COLORS = ["#257de0", "#f47230", "#00b894", "#f2a600", "#ee7fac", "#008a17", "#6a4ce2"]
MARKERS = ["o", "s", "^", "D", "v", "P", "X"]


def load(name):
    with open(os.path.join(OUT_DIR, name), encoding="utf-8") as f:
        return json.load(f)


def n0(v):
    return "{:,}".format(int(round(v)))


def f1(v):
    return "—" if v is None else "%.1f" % v


def f2(v):
    return "—" if v is None else "%.2f" % v


def table(head, rows):
    out = ["| " + " | ".join(head) + " |", "|" + "|".join(["---"] * len(head)) + "|"]
    for r in rows:
        out.append("| " + " | ".join(str(c) for c in r) + " |")
    return "\n".join(out)


def rng_txt(vals, fmt="%.2f"):
    vals = [v for v in vals if v is not None]
    lo, hi = min(vals), max(vals)
    a, b = fmt % lo, fmt % hi
    return a if a == b else a + "–" + b


# --------------------------------------------------------------------------- 图
def figures(noise, base, space):
    try:
        import matplotlib
        matplotlib.use("Agg")
        import matplotlib.pyplot as plt
    except ImportError:
        return []
    plt.rcParams.update({"font.size": 8, "axes.spines.top": False, "axes.spines.right": False,
                         "axes.edgecolor": "#c2c2c2", "axes.labelcolor": "#666666", "xtick.color": "#666666",
                         "ytick.color": "#666666", "grid.color": "#e7e7e7", "grid.linewidth": 0.6, "text.color": "#191919",
                         "pdf.fonttype": 42})
    made = []
    names = {k: noise["models"][k]["paper_name"] for k in ORDER}
    #   图 1:噪声。上排漏选率,下排平均遗憾;三列 = 三种噪声分布
    fig, axs = plt.subplots(2, 3, figsize=(7.2, 4.2), sharex=True)
    for ci, dist in enumerate(noise["dists"]):
        for mi, k in enumerate(ORDER):
            rows = noise["models"][k]["latency_noise"]["dists"][dist]
            x = [r["x_pct"] for r in rows]
            kw = dict(color=COLORS[mi], marker=MARKERS[mi], ms=3.5, lw=1.4, label=names[k])
            axs[0, ci].plot(x, [r["tool"]["miss_rate_pct"] for r in rows], **kw)
            axs[1, ci].plot(x, [r["tool"]["regret_mean_pct"] for r in rows], **kw)
        axs[0, ci].set_title({"uniform_iid": "uniform, per candidate", "lognormal_iid": "lognormal, per candidate",
                              "uniform_group": "uniform, shared per format x read path"}[dist], fontsize=8)
        axs[1, ci].set_xlabel("simulated estimator noise x (%)")
        for r in (0, 1):
            axs[r, ci].grid(True, axis="y")
    axs[0, 0].set_ylabel("pick is not the best (% of trials)")
    axs[1, 0].set_ylabel("mean latency regret (%)")
    axs[0, 2].legend(fontsize=6.5, frameon=False, ncol=1, loc="upper left", bbox_to_anchor=(1.0, 1.0))
    fig.suptitle("Pick of dse.py under simulated estimator noise (reference = dse.py's own estimate; %d trials per point)"
                 % noise["trials"], fontsize=8.5)
    fig.tight_layout(rect=(0, 0, 1, 0.96))
    for ext in ("png", "pdf"):
        p = os.path.join(OUT_DIR, "noise-baselines-fig-noise." + ext)
        fig.savefig(p, dpi=200)
        made.append(p)
    plt.close(fig)
    #   图 2:基线。每个模型一格:找到最优的种子占比随评估数变(条件 full);竖线 = 候选总数(穷举)
    from matplotlib.lines import Line2D
    fig, axs = plt.subplots(2, 4, figsize=(7.2, 4.3), sharey=True)
    axs = axs.ravel()
    methods = base["methods"]
    labels = {"random": "random", "sa": "simulated annealing", "nsga2": "NSGA-II", "gp_bo": "GP-BO (EI)", "tpe": "TPE",
              "cd": "coordinate descent"}
    for pi, k in enumerate(ORDER):
        ax = axs[pi]
        R = base["models"][k]["regimes"]["full"]
        for qi, m in enumerate(methods):
            e = R["methods"][m]["evals_to_optimum"]
            hit = sorted(v for v in e["per_seed"] if v is not None)
            cap = R["methods"][m]["cap"]
            xs = [1] + hit + [cap]
            ys = [0.0] + [100.0 * (i + 1) / e["of"] for i in range(len(hit))]
            ys = ys + [ys[-1]]
            ax.step(xs, ys, where="post", color=COLORS[qi], lw=1.3)
            ax.plot([cap], [ys[-1]], color=COLORS[qi], marker=MARKERS[qi], ms=3.5, ls="none")
        ax.axvline(R["n_domain"], color="#666666", lw=0.8, ls="--")
        ax.set_xscale("log")
        ax.set_xlim(1, 1000)
        ax.set_xticks([1, 10, 100, 1000])
        ax.set_ylim(0, 104)
        ax.set_yticks([0, 25, 50, 75, 100])
        ax.set_title("%s\n%d candidates, %d legal" % (names[k], R["n_domain"], R["n_legal"]), fontsize=7)
        ax.grid(True, axis="y")
    ax = axs[7]
    ax.axis("off")
    h = [Line2D([0], [0], color=COLORS[qi], lw=1.3, marker=MARKERS[qi], ms=3.5) for qi in range(len(methods))]
    h.append(Line2D([0], [0], color="#666666", lw=0.8, ls="--"))
    ax.legend(h, [labels.get(m, m) for m in methods] + ["all candidates\n(dse.py enumerates these)"], loc="center", frameon=False,
              fontsize=7, title="search baseline", title_fontsize=7)
    fig.supxlabel("distinct candidates evaluated", fontsize=8, color="#666666")
    fig.supylabel("seeds that found the optimum (%)", fontsize=8, color="#666666")
    fig.suptitle("Search baselines on dse.py's own candidate table: share of %d seeds that found the best legal design\n"
                 "(objective = dse.py estimate, not a measurement; legality is learned on evaluation; marker = evaluation cap)"
                 % base["seeds"], fontsize=8)
    fig.tight_layout(rect=(0, 0, 1, 0.93))
    for ext in ("png", "pdf"):
        p = os.path.join(OUT_DIR, "noise-baselines-fig-baselines." + ext)
        fig.savefig(p, dpi=200)
        made.append(p)
    plt.close(fig)
    return made


# --------------------------------------------------------------------------- 报告
def main():
    space, noise, base = load("noise-baselines-space.json"), load("noise-baselines-noise.json"), load("noise-baselines-baselines.json")
    S, N, B = space["models"], noise["models"], base["models"]
    name = {k: S[k]["paper_name"] for k in ORDER}
    figs = figures(noise, base, space)
    L = []
    A = L.append

    A("# 噪声实验和搜索基线:换到真实设计空间(2026-12-16)")
    A("")
    A("论文数据核对([论文数据核对-manuscript_3](../论文数据核对-manuscript_3-2026-12-16.md) §2.4、"
      "[逐项报告 4](../paper-audit-2026-12-16/4-zcu102-dse-experiments.md) §1.4 / §1.5)查出:稿子里的「估计器噪声实验」和"
      "「五种搜索基线」是在手写的合成网格和手写的延迟式上算的,没有调用 `models/dse.py`。这份报告把两个实验换到真实的设计空间上重做:"
      "候选表、延迟、成本、合法性、选择全部来自 `models/dse.py` 自己的函数,脚本里不另写任何式子。")
    A("")
    A("脚本在 `scripts/paper_exp/`(`nb_*.py`,用法见那里的 `README-noise-baselines.md`),结果是本目录的三份结果 JSON 和一份候选表,"
      "下面每张表、正文里每个数都是 `nb_report.py` 从 JSON 里取的。")
    A("")
    A("## 0. 先说清楚:哪些是测的,哪些是算的,哪些是仿真的")
    A("")
    A(table(["内容", "性质"], [
        ["候选空间、每个候选的延迟和成本、合法性、工具的选择(§1)", "**算的**:`dse.py` 的解析估计。没有 Vivado,没有板子"],
        ["噪声实验(§2)", "**仿真**:参考真值就是 `dse.py` 的估计,噪声是随机数。它回答「估计错到 ±x% 时选择会不会变」,不回答「估计实际错多少」"],
        ["真实的估计误差(§2.6)", "**板上测的**,但不是这次测的:从仓库已有的记录里抄,逐行写了出处"],
        ["搜索基线(§3)", "**算的**:每个基线查的是 `dse.py` 估的那张候选表;「评估一次」是查一个候选的估计,不是建一颗 bit"],
        ["基线算法自己花的时间(§3.5)", "这台机器上的墙钟,跑的时候机器上还有别的负载,只能看量级"],
    ]))
    A("")
    A("__SUMMARY__")
    A("")

    # ------------------------------------------------------------------ §1
    A("## 1. 真实的候选空间")
    A("")
    A("做法(`nb_common.enumerate_space`):对每个模型读交付的层表 `models/nets/<名字>.json`,调 `dse.explore()` 和 `dse.unified_best()`(ZCU102 预算:"
      "LUT %s × %.0f%%、DSP %s、BRAM36 %s)。候选 = `unified_best` 算过的全部组合(返回值的 `recs`)加上它按定理前提登记表"
      "(`models/premises.json`,经 `premise_check.dse_candidate_violations`)拒绝、不往下算的点(`refused`,每条按读通路的档数展开)。"
      "合法 = `dse.py` 自己选型用的那个集合(`selectable`)。工具的选择 = `best_rec`。"
      % (n0(S[ORDER[0]]["budget"]["lut_total"]), S[ORDER[0]]["budget"]["lut_frac"] * 100, n0(S[ORDER[0]]["budget"]["dsp"]),
         n0(S[ORDER[0]]["budget"]["bram36"])))
    A("")
    rows = []
    for k in ORDER:
        s = S[k]
        p = s["pick"]
        rows.append([name[k], "`%s`" % s["net"].split("/")[-1], s["objective"]["kind"], s["n_candidates"], s["n_estimated"],
                     s["n_premise_refused"], s["n_legal"], p["label"], n0(p["cycles"]),
                     ("%.3f ms" % p["ms"]) if p["ms"] < 1000 else ("%.2f s" % (p["ms"] / 1000)),
                     n0(p["luteq"]) if p["luteq"] else "—", "%.0f%%" % (p["lut_frac_of_device"] * 100),
                     "%.2f s" % s["time_total_s"]])
    A(table(["模型", "层表", "目标", "候选", "估了延迟", "登记表拒绝", "合法", "工具的选择(Tin×Tout)", "估的延迟(拍)", "时间(100 MHz)",
             "C_LUTeq", "LUT 占整片", "枚举一遍"], rows))
    A("")
    A("- 目标 `table` = 层表走一遍(一张图 / 一次 %d 个 token 的前向);`request` = Qwen 层表自带的目标:%d 个 token 的提示 + 生成 %d 个 token。"
      % (S["gpt2_small"]["objective"]["prompt_len"], S["qwen05b"]["objective"]["prompt_len"], S["qwen05b"]["objective"]["gen_len"]))
    A("- 「枚举一遍」= 进程内 `explore()` + `unified_best()` 的墙钟(%d 次取中位数;机器当时有别的负载)。平均每个候选 %s ms。"
      % (S[ORDER[0]]["time_repeats"], rng_txt([S[k]["time_per_estimated_candidate_ms"] for k in ORDER], "%.1f")))
    A("- 七个模型里工具选的都是合法集合里估的延迟最小的那个(`pick_is_min_latency` 全为真),所以下面的遗憾统一对「合法集合里的最小延迟」算。")
    A("")
    A("**空间很小。** 七个模型的候选是 %s 个,合法的 %s 个,整张表算一遍 %s 秒。这是这份报告最要紧的一个事实:§3 的所有基线都是在和一个"
      "「不到两秒就能穷举」的空间比。" % (rng_txt([S[k]["n_candidates"] for k in ORDER], "%d"), rng_txt([S[k]["n_legal"] for k in ORDER], "%d"),
                              rng_txt([S[k]["time_total_s"] for k in ORDER], "%.2f")))
    A("")
    A("不合法的候选各是什么原因(每个候选只归到表里从左到右第一个成立的原因):")
    A("")
    reasons = [("premise_refused", "定理前提登记表拒绝"), ("over_tier", "阵列档超预算(只列出、不参选)"), ("over_budget", "加上 MX / 读通路后超预算"),
               ("mx_area_unknown", "MX 档面积没量过"), ("mx_tier_uncalibrated", "MX 档没标定"), ("format_area_unknown", "格式面积没量过"),
               ("rd_would_hang", "窄读通路会挂死"), ("rd_not_in_tree", "读通路这棵树的 RTL 建不出来"), ("rd_not_default", "读通路缺省不选")]
    used = [r for r in reasons if any(S[k]["n_illegal_by_first_reason"].get(r[0]) for k in ORDER)]
    rows = []
    for k in ORDER:
        s = S[k]
        rows.append([name[k], s["n_candidates"], s["n_legal"]] + [s["n_illegal_by_first_reason"].get(r[0], 0) for r in used]
                    + ["%.1f%%" % (100.0 * s["n_premise_refused"] / s["n_candidates"]), s["n_budget_fitting"],
                       "%.1f%%" % (100.0 * (1 - s["n_budget_fitting_legal"] / s["n_budget_fitting"]))])
    A(table(["模型", "候选", "合法"] + [r[1] for r in used] + ["登记表拒绝占候选", "预算内的候选", "预算内不可选的占比"], rows))
    A("")
    A("- 真正由「编译出来的静态规则」(定理前提登记表)拒绝的,只有 VGG-16 和 ResNet-50 各 %d 个点(占 %.1f%%),全部是 `conv.wt_group` 一条"
      "(一组输出通道的权重要装得进权重缓存);另外五个模型一个也没有。" % (S["vgg16"]["n_premise_refused"],
                                                 100.0 * S["vgg16"]["n_premise_refused"] / S["vgg16"]["n_candidates"]))
    A("- 其余不合法的候选不是规则拒绝的,是「现在选不了」:这棵树的 RTL 还建不出那种读通路、MX 档的面积没量过所以不拿来选型、"
      "或者是为了在报告里说明「为什么不选更大的阵列」而顺带算的超预算那一档。")
    cut = [100.0 * (1 - S[k]["n_budget_fitting_legal"] / S[k]["n_budget_fitting"]) for k in ORDER]
    A("- 最后两列:只看预算内的候选(登记表拒绝的那些没有资源估值,这里也算在预算内),`dse.py` 的全部静态条件一共筛掉 %s%%。"
      "这个比例和稿子的「55.4%%–95.3%%」看上去差不多,但组成不一样:里面是定理前提的只有上面那 %d 个 × 2,"
      "其余是「读通路在这棵树里建不出」(CNN)和「MX 档没标定」(transformer)。"
      % (rng_txt(cut, "%.0f"), S["vgg16"]["n_premise_refused"]))
    A("- DeiT-S 的选择(16×16、全 MXINT8、MX 8 行、读口 512 位)和 ViT-S 的选择是同一套硬件,就是 2026-12-10 重建时时序没过"
      "(WNS −1.546 ns)的那颗 `deit_mx`。`dse.py` 不知道哪颗建出来不过时序(台账 §3,2026-12-16 那条),这里照它实际的行为记。")
    A("")
    A("合法集合里最好的和后面几个差多少(决定了噪声实验的结果):")
    A("")
    rows = []
    for k in ORDER:
        s = S[k]
        rows.append([name[k], s["n_legal"], s["n_legal_distinct_latency"], s["n_legal_tied_at_best"], "%.2f%%" % s["gap_to_second_distinct_pct"],
                     s["n_legal_within_1pct"], s["n_legal_within_5pct"], s["n_legal_within_10pct"], "%.1f×" % s["legal_latency_max_over_min"],
                     s["n_illegal_estimated_faster_than_pick"]])
    A(table(["模型", "合法", "不同的延迟值", "和最好并列", "次好比最好慢", "1% 以内", "5% 以内", "10% 以内", "最慢 / 最快", "估得比选中的还快的不合法候选"], rows))
    A("")
    A("- 三个 CNN 的前几名挤在一起(次好只慢 %s%%);四个 transformer 里三个的次好慢 %s%% 以上,Qwen 的次好(8×8 阵列、同样的 MX 档)只慢 %.2f%%。"
      % (rng_txt([S[k]["gap_to_second_distinct_pct"] for k in ("resnet20", "vgg16", "resnet50")]),
         "%.0f" % min(S[k]["gap_to_second_distinct_pct"] for k in ("vit_small", "deit_small", "gpt2_small")),
         S["qwen05b"]["gap_to_second_distinct_pct"]))
    r20c = nb_io.read_candidates("resnet20")
    r20l = sorted((c for c in r20c if c["legal"]), key=lambda c: (c["value"], c["luteq"] or 0))
    r20b = r20l[0]
    r20s = next(c for c in r20l if c["value"] > r20b["value"])
    A("- ResNet-20 的 %s 只比 %s 快 %.2f%%,而 C_LUTeq 是它的 %.2f 倍;`dse.py` 的规则是先比延迟、完全相同才比成本,所以它选前者"
      "(交付用的是 32×32,owner 2026-12-09 定的)。" % (r20b["label"].split(" ")[0], r20s["label"].split(" ")[0],
                                         S["resnet20"]["gap_to_second_distinct_pct"], r20b["luteq"] / r20s["luteq"]))
    A("- 最后一列:四个 transformer 都有估得比选中的更快、但不能选的候选(超预算的 32×32 档、没量过面积的 MX 档)。只看估计、不看合法性的话排在最前面的是它们。")
    A("")

    # ------------------------------------------------------------------ §2
    A("## 2. 估计器噪声实验")
    A("")
    A("### 2.1 做法")
    A("")
    A("问题:延迟 / 资源估计如果错到 ±x%,工具选的还是不是真正最好的?不是的话慢多少?")
    A("")
    A("- 参考真值 = `dse.py` 的估计(延迟 = 目标值)。「带噪声的估计」= 参考值 × 每个候选一个乘性因子 f。")
    A("- 选型:在合法集合上,用 `dse.py` 自己的选择函数 `_rd_pick`(每种平台读通路位宽取最好的,再从窄到宽取第一个不慢于全体最好 %.0f%% 的)对带噪声的值选一个。"
      "不加噪声时它复现工具的选择(脚本里有断言)。" % (S[ORDER[0]]["rd_min_gain"] * 100))
    A("- 遗憾 = 选中候选的参考延迟 / 合法集合里最小的参考延迟 − 1。漏选 = 遗憾 > 0。")
    A("- 三种分布:① 均匀 f ~ U(1 − x, 1 + x),每个候选独立;② 对数正态 ln f ~ N(0, s),s = ln(1 + x) / 1.96(约 95% 的因子落在 [1 / (1 + x), 1 + x]),每个候选独立;"
      "③ 均匀、但「数值格式 × 读通路」相同的候选共用一个因子(阵列、缓存、MX 行数不同的候选一起偏)。③ 更像板上量到的误差:同一种格式、同一种读通路的设计偏在同一边(§2.6)。")
    A("- x = %s%%;每个(模型, 分布, x)%s 次试验;种子固定(`default_rng([%d, 模型号, 分布号, 档号])`)。"
      % (" / ".join("%g" % v for v in noise["levels_pct"]), n0(noise["trials"]), noise["seed"]))
    A("")
    A("### 2.2 结果(工具自己的选择规则)")
    A("")
    A("每格四个数:**漏选率 % · 平均遗憾 % · p95 遗憾 % · 最大遗憾 %**。")
    for dist in noise["dists"]:
        A("")
        A("**%s**" % DIST_ZH[dist])
        A("")
        rows = []
        for k in ORDER:
            r = N[k]["latency_noise"]["dists"][dist]
            rows.append([name[k]] + ["%s · %s · %s · %s" % (f1(c["tool"]["miss_rate_pct"]), f2(c["tool"]["regret_mean_pct"]),
                                                             f2(c["tool"]["regret_p95_pct"]), f2(c["tool"]["regret_max_pct"])) for c in r])
        A(table(["模型"] + ["x = %g%%" % v for v in noise["levels_pct"]], rows))
    A("")

    def cell(k, dist, x, field, sub="tool"):
        r = next(c for c in N[k]["latency_noise"]["dists"][dist] if abs(c["x_pct"] - x) < 1e-9)
        return r[sub][field] if sub == "tool" else r["topk"][sub][field]

    cnn, tfm = ("resnet20", "vgg16", "resnet50"), ("vit_small", "deit_small", "gpt2_small", "qwen05b")
    A("读法:")
    A("")
    A("- **x = 0 时漏选率是 0**,这是按定义成立的(没有噪声就是工具自己的选择),不是实验结果。")
    A("- **三个 CNN 在很小的噪声下选择就会变**:逐候选独立的 ±2%% 噪声下漏选率 %s%%,±10%% 时 %s%%。原因是前几名本来就只差零点几个百分点(§1 的表)。"
      "平均遗憾不大:±5%% 时 %s%%,±10%% 时 %s%%,±30%% 时 %s%%;最坏情况在 ±30%% 时到 %s%%。"
      % (rng_txt([cell(k, "uniform_iid", 2, "miss_rate_pct") for k in cnn], "%.0f"),
         rng_txt([cell(k, "uniform_iid", 10, "miss_rate_pct") for k in cnn], "%.0f"),
         rng_txt([cell(k, "uniform_iid", 5, "regret_mean_pct") for k in cnn]),
         rng_txt([cell(k, "uniform_iid", 10, "regret_mean_pct") for k in cnn]),
         rng_txt([cell(k, "uniform_iid", 30, "regret_mean_pct") for k in cnn]),
         rng_txt([cell(k, "uniform_iid", 30, "regret_max_pct") for k in cnn], "%.0f")))
    A("- **ViT-S、DeiT-S、GPT-2 在 ±10%% 以内几乎不变**(漏选率 %s%%),因为次好的候选慢 %.0f%% 以上;到 ±30%% 漏选率 %s%%、平均遗憾 %s%%,"
      "一旦选错就是掉到慢几十个百分点的那一档(最大遗憾 %s%%)。"
      % (rng_txt([cell(k, "uniform_iid", 10, "miss_rate_pct") for k in tfm[:3]], "%.1f"),
         min(S[k]["gap_to_second_distinct_pct"] for k in tfm[:3]),
         rng_txt([cell(k, "uniform_iid", 30, "miss_rate_pct") for k in tfm[:3]], "%.0f"),
         rng_txt([cell(k, "uniform_iid", 30, "regret_mean_pct") for k in tfm[:3]], "%.1f"),
         rng_txt([cell(k, "uniform_iid", 30, "regret_max_pct") for k in tfm[:3]], "%.0f")))
    A("- **Qwen** 有一个只慢 %.2f%% 的次好候选(8×8 阵列),所以 ±2%% 时漏选率就有 %.0f%%,但遗憾封顶在 %.2f%%,直到 ±30%% 才出现更大的(最大 %.0f%%)。"
      % (S["qwen05b"]["gap_to_second_distinct_pct"], cell("qwen05b", "uniform_iid", 2, "miss_rate_pct"),
         S["qwen05b"]["gap_to_second_distinct_pct"], cell("qwen05b", "uniform_iid", 30, "regret_max_pct")))
    A("- **同格式同读通路一起偏**(第三张表)时:VGG-16 在 ±10%% 时漏选率 %.0f%%,ResNet-50 在 ±5%% 时漏选率 %.0f%%、平均遗憾 %.2f%%;"
      "ResNet-20 在 ±2%% 时漏选率 %.0f%%(见下一条);四个 transformer 到 ±20%% 的漏选率是 %s%%。"
      % (cell("vgg16", "uniform_group", 10, "miss_rate_pct"),
         cell("resnet50", "uniform_group", 5, "miss_rate_pct"), cell("resnet50", "uniform_group", 5, "regret_mean_pct"),
         cell("resnet20", "uniform_group", 2, "miss_rate_pct"),
         rng_txt([cell(k, "uniform_group", 20, "miss_rate_pct") for k in tfm], "%.0f")))
    r20 = next(c for c in N["resnet20"]["latency_noise"]["dists"]["uniform_iid"] if c["x_pct"] == 2)
    b20 = min(c["value"] for c in r20c if c["legal"])
    g256 = (min(c["value"] for c in r20c if c["legal"] and c["attrs"]["rd_bits"] == 256) / b20 - 1) * 100
    A("- **ResNet-20 的遗憾大半来自选择规则本身,不是排错了**:`_rd_pick` 在「窄读通路的最好方案不慢于全体最好 3%%」时取窄的。ResNet-20 的 256 位读通路"
      "方案参考值慢 %.2f%%,刚好在线外;±2%% 的噪声就能把它推进线内,工具于是选 256 位(这些试验里选中设计的 C_LUTeq 平均比不加噪声时的选择低 %.0f%%)。"
      "同样 ±2%% 的噪声下,只按带噪声的延迟取最小(不用 3%% 规则)的平均遗憾是 %.2f%%,用工具的规则是 %.2f%%。"
      % (g256, -r20["pick_luteq_delta_mean_pct"], r20["topk"]["1"]["regret_mean_pct"], r20["tool"]["regret_mean_pct"]))
    A("")
    A("### 2.3 如果把估计排前 K 名的都建出来再挑(Top-K)")
    A("")
    A("`dse.py` 没有这个功能(它只给一个选择)。这里算的是:按带噪声的延迟排序、取前 K 个、假设都建了并量出参考延迟、留最快的那个,它的平均遗憾(%)。"
      "K = 1 是「只按延迟取最小」,和 §2.2 的差别只在不用 3% 读通路规则。均匀、逐候选独立的噪声:")
    A("")
    rows = []
    for k in ORDER:
        r = N[k]["latency_noise"]["dists"]["uniform_iid"]
        row = [name[k]]
        for x in (5, 10, 20, 30):
            c = next(q for q in r if q["x_pct"] == x)
            row.append(" / ".join(f2(c["topk"][str(K)]["regret_mean_pct"]) for K in noise["topk"]))
        rows.append(row)
    A(table(["模型"] + ["x = %d%%(K = %s)" % (x, " / ".join(str(K) for K in noise["topk"])) for x in (5, 10, 20, 30)], rows))
    A("")

    def topk_max(x, K, dist="uniform_iid"):
        return max(next(q for q in N[k]["latency_noise"]["dists"][dist] if q["x_pct"] == x)["topk"][str(K)]["regret_mean_pct"] for k in ORDER)

    A("- 七个模型里最大的平均遗憾:Top-1 在 ±5 / 10 / 20 / 30%% 时是 %s%%;Top-4 是 %s%%;Top-8 是 %s%%。"
      % (" / ".join(f2(topk_max(x, 1)) for x in (5, 10, 20, 30)), " / ".join(f2(topk_max(x, 4)) for x in (5, 10, 20, 30)),
         " / ".join(f2(topk_max(x, 8)) for x in (5, 10, 20, 30))))
    A("- 噪声按格式和读通路成组时 Top-K 的帮助小得多(一组候选一起排到前面):同样的表,Top-4 在 ±10 / 20 / 30%% 时七个模型里最大的平均遗憾是 %s%%"
      "(数在 JSON 的 `uniform_group` 里)。" % " / ".join(f2(topk_max(x, 4, "uniform_group")) for x in (10, 20, 30)))
    A("")
    A("### 2.4 不看合法性、只按估计排")
    A("")
    A("稿子里有一条「不剪枝的排序」对照。真实空间上能算的只有这一件事:把全部估得出来的候选(含不合法的)按带噪声的延迟排,第一名不合法的比例(%):")
    A("")
    rows = []
    for k in ORDER:
        r = N[k]["latency_noise"]["dists"]["uniform_iid"]
        rows.append([name[k]] + [f1(c["unfiltered_top1_illegal_pct"]) for c in r])
    A(table(["模型"] + ["x = %g%%" % v for v in noise["levels_pct"]], rows))
    A("")
    A("- 四个 transformer 不加噪声时第一名就不合法(估得最快的是超预算的 32×32 档),所以这一列几乎都是 100%;三个 CNN 不加噪声时第一名就是工具的选择,"
      "噪声大了才有不合法的排到第一。")
    A("- 第一名不合法时「遗憾」没有定义(那个设计建不出来或者不能选),这里不给遗憾数。稿子的做法是随机挑几个合法点顶替,那个数由顶替规则决定。")
    A("")
    A("### 2.5 资源估计的噪声")
    A("")
    A("成本在 `dse.py` 的选型里只起两个作用:延迟完全相同时比 C_LUTeq(有连续噪声时不会完全相同),以及预算检查。所以这里只看预算:"
      "因子 f 乘在每个候选的 LUT / DSP / BRAM 估值上(三项同一个 f),工具按带噪声的估值判装不装得下,再在它认为装得下的里面按参考延迟选。"
      "候选池 = 别的条件都满足、只看预算的候选;七个模型里这个池子都没有「参考值超预算」的候选(超预算的那些同时也因为别的原因不能选),"
      "所以噪声只会把本来装得下的判成装不下。每格:**选错的比例 % · 平均遗憾 %**(均匀、逐候选独立)。")
    A("")
    rows = []
    for k in ORDER:
        rn = N[k]["resource_noise"]
        r = rn["dists"]["uniform_iid"]
        rows.append([name[k], "%.1f%%" % (rn["pick_budget_use"] * 100)] + ["%s · %s" % (f1(c["wrong_pick_pct"]), f2(c["regret_when_feasible"]["regret_mean_pct"])) for c in r])
    A(table(["模型", "选中的设计用掉预算的"] + ["x = %g%%" % v for v in noise["levels_pct"]], rows))
    A("")
    c10 = [next(c for c in N[k]["resource_noise"]["dists"]["uniform_iid"] if c["x_pct"] == 10) for k in tfm]
    c20 = [next(c for c in N[k]["resource_noise"]["dists"]["uniform_iid"] if c["x_pct"] == 20) for k in cnn]
    c15 = [c for k in cnn for c in N[k]["resource_noise"]["dists"]["uniform_iid"] if c["x_pct"] <= 15]
    pv, pd = S["vgg16"]["pick"], S["deit_small"]["pick"]
    A("- 「用掉预算的」= LUT / DSP / BRAM 三项里离预算线最近的那一项:CNN 是 DSP(%s / %s),transformer 是 LUT(%s / %s,预算线是整片的 %.0f%%)。"
      % (n0(pv["dsp"]), n0(S["vgg16"]["budget"]["dsp"]), n0(pd["lut"]), n0(S["deit_small"]["budget"]["lut_cap"]),
         S["deit_small"]["budget"]["lut_frac"] * 100))
    A("- transformer 的选择离 LUT 预算线只有 %.1f%%:资源估计偏高 %.1f%% 以上它就被判成装不下。±10%% 时选错 %s%%,平均遗憾 %s%%(掉到后面的档)。"
      "CNN 离 DSP 线 %.1f%%,±15%% 以内选错 %s%%,±20%% 时选错 %s%%。"
      % ((1 - N["deit_small"]["resource_noise"]["pick_budget_use"]) * 100,
         (1 / N["deit_small"]["resource_noise"]["pick_budget_use"] - 1) * 100, rng_txt([c["wrong_pick_pct"] for c in c10], "%.1f"),
         rng_txt([c["regret_when_feasible"]["regret_mean_pct"] for c in c10]),
         (1 - N["vgg16"]["resource_noise"]["pick_budget_use"]) * 100, rng_txt([c["wrong_pick_pct"] for c in c15], "%.0f"),
         rng_txt([c["wrong_pick_pct"] for c in c20], "%.0f")))
    A("- 反过来读同一组数:如果估计偏低,选中的设计实际越过预算线的比例就是 JSON 里的 `pick_crosses_cap_pct`(transformer ±10%% 时 %s%%)。"
      "越过的是 85%% 这条留余量的线,不等于装不下;DeiT 那颗时序不过的 bit 估的就是整片 LUT 的 79%%。"
      % rng_txt([c["pick_crosses_cap_pct"] for c in c10], "%.1f"))
    A("- 仓库量到的成本误差(同一配置、OOC 之后的估计对 post-route):C_LUTeq 0.0%–2.8%,逐项 LUT ≤ 0.4%、FF ≤ 5.8%、DSP 0、BRAM ≤ 16.8%"
      "([DSE 验证记录](../rtl-cleanup/2026-12-10-dse-validation.md) §7、逐项报告 4 §1.6)。在这个范围里,上表是 0。")
    A("")
    A("### 2.6 仓库里量到的真实估计误差(用来给上面的 x 定位)")
    A("")
    A("这一节的数是板上测的,**不是这次算的**,从仓库记录里抄。误差 = 预测 / 实测 − 1(正 = 估大了,实际更快)。")
    A("")
    A(table(["数据", "误差", "出处"], [
        ["重建之前、标定用过的 7 个整模型点(样本内)", "平均 3.1%,最大 5.3%", "[DSE 验证记录](../rtl-cleanup/2026-12-10-dse-validation.md) §2"],
        ["同 7 点,留一工作负载、单一来源常数退回理想值(strict)", "平均 8.1%,最大 17.2%(DeiT-S)", "同上"],
        ["同 7 点,留一工作负载、用同平台别的工作负载补(augmented)", "平均 4.9%,最大 9.1%(Qwen)", "同上"],
        ["从没进过拟合的 24 个逐算子点", "平均 3.5%,最大 19.8%", "同上"],
        ["重建之后,事先登记的预测:VGG-16 INT4、卷积装载 512(`p64w4rd512`)", "+12.5%(438,579 对 389,681 拍)", "`python models/dse_validation.py --quick --board-logs formal/board/data-2026-12-14/best_fmt`(今天重跑,同值)"],
        ["同上:VGG-16 INT8 1 MB(`p64`,同一次上电)", "+5.8%(886,437 对 837,696)", "同上"],
        ["同上:ResNet-50 INT4(`p64w4rd512`)", "+9.6%(3,669,073 对 3,348,137)", "预测在 `models/dse_validation_prereg.json`,实测在 `formal/board/data-2026-12-14/best_fmt/summary.txt`(6,696,273 / 2)"],
        ["同上:Qwen MXINT8 解码(`llm_mx`)", "+9.1%(主机计时 107 ms);按片上计数器 115 ms 折算是 +1.4%", "同一条命令;片上计时见台账 §3(2026-12-16)"],
        ["同上:Qwen base MXINT8 解码", "−0.7%(主机计时);按片上 115 ms 折算是 −4.3%", "同上"],
        ["同上:GPT-2 MX 解码(`gpt2_mx`)", "**−25.6%**(5,004,887 对 6,726,315)", "同一条命令;台账 §3(2026-12-14)"],
        ["同上:DeiT-S MXINT8、读口 256(`deit_mx256`)", "**−20.8%**(25,498,165 对 32,200,000)", "同上"],
        ["同上:三个语言模型的首 token", "−72% 到 −85%", "同上;DSE 的预填充不含 CPU 上的活,只用来排序"],
    ]))
    A("")
    A("重建之后的排序(逐项报告 4 §1.6、台账 §3):DeiT-S 的第 1 名(MX、读口 512)时序没过、没上板;第 2 名(MX、读口 256)预测 255 ms、板上 322 ms,"
      "比排在它后面的 FP16(预测 274 ms、板上 281 ms)慢,次序反了,在量过的两个里遗憾 14.6%;ViT-S 同样(290 对 281 ms,3.2%)。")
    A("")
    A("放到一起看:")
    A("")
    A("- 重建之后上过板的这六个设计(上表从 VGG-16 INT4 到 DeiT-S 那几行,不算 INT8 对照和首 token)误差按主机计时是 0.7%–25.6%,六个里五个在 9% 以上;两个 Qwen 改用片上计时后是 1.4%–25.6%,四个在 9% 以上。多数"
      "落在本实验 x = 10%–30% 这一段,而不是稿子说的「标定后的噪声 5%–10%」。")
    A("- 这些误差是成组的:INT4 / 卷积 512 那一档偏 +10% 左右,MX 在 GPT-2 / DeiT 上偏 −21% 到 −26%,同一模型的 FP16 / INT8 对照只偏 −3% 到 +6%。"
      "决定选型的是同一模型里两种设计之间的相对误差:VGG-16 预测 INT4-512 比 INT8-256 快 2.02×,板上 2.15×,次序没变;"
      "DeiT-S 预测 MX-256 比 FP16 快 7%,板上慢 15%,次序反了。")
    A("- 本实验的第三种分布(成组)在 ±20%% 时 DeiT-S 的漏选率是 %.0f%%,和板上「反了」并不矛盾:仿真里工具选的是读口 512 的那一档(比次好快 %.0f%%),"
      "板上那一档因为时序不过而缺席,反的是第 2 名和第 4 名。时序失败不是估计器噪声,这个仿真不包含它。"
      % (cell("deit_small", "uniform_group", 20, "miss_rate_pct"), S["deit_small"]["gap_to_second_distinct_pct"]))
    A("")

    # ------------------------------------------------------------------ §3
    A("## 3. 搜索基线")
    A("")
    A("### 3.1 做法")
    A("")
    A("同一张候选表、同一个目标(`dse.py` 估的延迟,合法的里面取最小)。一次评估 = 查一个候选,得到(估的延迟, 合不合法, LUT 估值);"
      "被登记表拒绝的候选没有估值,只知道不合法。重复查同一个候选不计数。每个基线 %d 个种子,最多查 min(%d, 候选数) 个不同的候选。"
      % (base["seeds"], base["cap"]))
    A("")
    A("两种信息条件各跑一遍:")
    A("")
    A("- **full**:候选域 = `dse.py` 枚举的全部候选。基线事先不知道哪个合法,查了才知道(查到不合法的也算一次评估)。")
    A("- **legal_only**:候选域 = `dse.py` 的合法集合。基线拿到和工具一样的静态过滤,只在合法候选里搜。")
    A("")
    A(table(["基线", "实现", "它知道什么、怎么用"], [
        ["随机", "自己写", "均匀随机、不放回。不用任何反馈"],
        ["模拟退火", "自己写", "邻居 = 改一个属性后最近的候选;能量 = ln(延迟),不合法的加 5(比任何合法的都差);温度 0.5 → 0.01 几何下降;连续 50 次没有新候选就跳到一个没查过的"],
        ["NSGA-II", "pymoo %s" % base["versions"]["pymoo"], "非支配排序 + 拥挤距离;两个目标(ln 延迟, LUT 估值)+ 一个约束(合法);种群 20;整数编码、SBX、多项式变异;后代落到最近的候选;连续 50 代没有新候选就停"],
        ["GP 贝叶斯", "scikit-learn %s" % base["versions"]["sklearn"], "高斯过程(Matern 5/2、每维一个长度尺度、超参数按边际似然拟合)对 ln(延迟)建模;带约束的期望改进 EI × P(合法),P 来自对 ±1 合法标签的第二个高斯过程;5 个随机起点;每步在全部没查过的候选上取最大"],
        ["TPE", "optuna %s" % base["versions"]["optuna"], "multivariate TPE,带约束;提议落到最近的没查过的候选,按真正查的那个候选的属性回填"],
        ["坐标下降", "自己写", "贪心:轮流沿一个属性把所有取值查一遍,走到最好的(合法优先,再比延迟);一整轮没有改进就随机重启"],
    ]))
    A("")
    A("候选的编码:阵列 Tout、Tin / Tout、缓存、精度方案、MX 档的种类 / 格式库 / 行数 / 读口 / 两个缓存、平台读通路位宽、GEMM 一拍几行、卷积装载位宽(只留取值不止一个的)。"
      "真实空间不是这些属性的完整乘积(MX 档跟精度方案和阵列走),所以改属性之后要落到最近的真实候选;所有基线只会查 `dse.py` 真的枚举过的点。")
    A("")
    A("工具自己:`unified_best()` 把候选表整张算一遍(评估数 = 「估了延迟」那一列),然后取最小。它在自己的估计上遗憾是 0,这是按定义成立的,不是比出来的;"
      "能比的只有「花多少次评估、多少时间」。")
    A("")
    A("### 3.2 找到最优要查多少个候选")
    A("")
    A("每格:**平均(中位数)· 找到的种子数 / %d**;平均是把没找到的按上限计(上限 = min(%d, 候选数))。「工具」= 整张表。" % (base["seeds"], base["cap"]))
    for rg, title in (("full", "full(不知道哪个合法)"), ("legal_only", "legal_only(只在合法候选里搜)")):
        A("")
        A("**%s**" % title)
        A("")
        rows = []
        for k in ORDER:
            R = B[k]["regimes"][rg]
            row = [name[k], R["n_domain"], R["n_legal"]]
            for m in base["methods"]:
                e = R["methods"][m]["evals_to_optimum"]
                med = e["stats_reached"]["median"]
                row.append("%.0f(%s)· %d" % (e["mean_censored_at_cap"], "—" if med is None else "%.0f" % med, e["reached"]))
            row.append(B[k]["tool"]["evals_full"] if rg == "full" else R["n_domain"])
            rows.append(row)
        A(table(["模型", "候选域", "其中合法"] + [METHOD_ZH[m] for m in base["methods"]] + ["工具(穷举)"], rows))
    A("")
    A("进到最优的 1% 以内要查多少个(同样的格式):")
    for rg, title in (("full", "full"), ("legal_only", "legal_only")):
        A("")
        A("**%s**" % title)
        A("")
        rows = []
        for k in ORDER:
            R = B[k]["regimes"][rg]
            row = [name[k]]
            for m in base["methods"]:
                e = R["methods"][m]["evals_to_within_1pct"]
                med = e["stats_reached"]["median"]
                row.append("%.0f(%s)· %d" % (e["mean_censored_at_cap"], "—" if med is None else "%.0f" % med, e["reached"]))
            rows.append(row)
        A(table(["模型"] + [METHOD_ZH[m] for m in base["methods"]], rows))
    A("")
    A("### 3.3 固定评估数时找到的最好合法候选的遗憾")
    A("")
    A("每格:**平均遗憾 %%(中位数 %%)**,后面方括号里是 %d 个种子里一个合法候选都没找到的个数(这些种子不进平均,也不拿别的数顶替)。"
      "评估数超过候选域大小时就是穷举,记「穷举」。标准差、最大值、逐种子的值在 JSON 里。" % base["seeds"])
    for rg, title in (("full", "full(不知道哪个合法)"), ("legal_only", "legal_only(只在合法候选里搜)")):
        for b in base["budgets"]:
            A("")
            A("**%s,评估 %d 次**" % (title, b))
            A("")
            rows = []
            for k in ORDER:
                R = B[k]["regimes"][rg]
                row = [name[k]]
                for m in base["methods"]:
                    c = R["methods"][m]["budgets"][str(b)]
                    if c["exhaustive"]:
                        row.append("穷举")
                    else:
                        rp = c["regret_pct"]
                        row.append("%s(%s)%s" % (f2(rp["mean"]), f2(rp["median"]), " [%d]" % c["no_legal_found"] if c["no_legal_found"] else ""))
                rows.append(row)
            A(table(["模型"] + [METHOD_ZH[m] for m in base["methods"]], rows))
    A("")
    A("### 3.4 查到的候选里不合法的比例(full 条件,前 30 次评估,%)")
    A("")
    rows = []
    for k in ORDER:
        R = B[k]["regimes"]["full"]
        rows.append([name[k], "%.1f" % (100.0 * (R["n_domain"] - R["n_legal"]) / R["n_domain"])]
                    + [f1(R["methods"][m]["budgets"]["30"]["illegal_share_pct"]) for m in base["methods"]])
    A(table(["模型", "候选域里不合法的占比"] + [METHOD_ZH[m] for m in base["methods"]], rows))
    A("")
    A("- 随机搜索的这个比例就是候选域里不合法候选的占比。四个 transformer 的候选域里 %s%% 是「现在选不了」的档(§1),不是规则拒绝的设计。"
      % rng_txt([100.0 * (S[k]["n_candidates"] - S[k]["n_legal"]) / S[k]["n_candidates"] for k in tfm], "%.0f"))
    A("- 工具自己把这些候选也都算了一遍(它们在候选表里),只是不选;所以「工具 0% 不合法提议」这种说法在真实工具上不成立,成立的是「工具不会选中不合法的」。")
    A("")
    A("### 3.5 时间")
    A("")
    A("工具:整张表算一遍的墙钟(§1)。基线:算法自己的开销(查表不花时间),跑到上限的平均秒数;另加「查这么多候选要让 `dse.py` 算多久」的折算在最后一列说明。")
    A("")
    rows = []
    for k in ORDER:
        R = B[k]["regimes"]["full"]
        rows.append([name[k], "%.2f" % S[k]["time_total_s"], "%.1f" % S[k]["time_per_estimated_candidate_ms"]]
                    + ["%.2f" % R["methods"][m]["algo_time_s"]["mean"] for m in base["methods"]])
    A(table(["模型", "工具穷举(s)", "每个候选(ms)"] + [METHOD_ZH[m] + "(s)" for m in base["methods"]], rows))
    A("")
    A("- 基线每查一个候选,真实流程里要让 `dse.py` 估一次,约 %s ms;查 100 个就是 %s 秒,和穷举整张表(%s 秒)同一个量级。"
      % (rng_txt([S[k]["time_per_estimated_candidate_ms"] for k in ORDER], "%.1f"),
         rng_txt([S[k]["time_per_estimated_candidate_ms"] / 10 for k in ORDER], "%.2f"), rng_txt([S[k]["time_total_s"] for k in ORDER], "%.2f")))

    def algo_t(m):
        return rng_txt([B[k]["regimes"]["full"]["methods"][m]["algo_time_s"]["mean"] for k in ORDER], "%.1f")

    A("- 有模型的三个基线自己的开销:NSGA-II %s 秒、GP 贝叶斯 %s 秒、TPE %s 秒,和穷举整张表(%s 秒)相当或者更长。"
      "基线跑的时候 %d 个进程并行、机器上还有别的负载,这些秒数只看量级。"
      % (algo_t("nsga2"), algo_t("gp_bo"), algo_t("tpe"), rng_txt([S[k]["time_total_s"] for k in ORDER], "%.2f"), base["workers"]))
    A("")
    A("### 3.6 读法")
    A("")

    def reach(k, rg, m):
        return B[k]["regimes"][rg]["methods"][m]["evals_to_optimum"]

    def reg_at(k, rg, m, b):
        return B[k]["regimes"][rg]["methods"][m]["budgets"][str(b)]

    best30 = {}
    for m in base["methods"]:
        vals = [reg_at(k, "full", m, 30)["regret_pct"]["mean"] for k in ORDER]
        best30[m] = (min(vals), max(vals))
    A("- **空间小到穷举是最省事的做法。** 候选域 %s 个,`dse.py` 全算一遍 %s 秒。任何基线最多省下不到两秒的估计时间,自己的开销还更大。"
      "在这个空间上比「谁用更少的评估找到最优」没有实际意义;这是真实数据给出的结论,对稿子的基线对比不利。"
      % (rng_txt([S[k]["n_candidates"] for k in ORDER], "%d"), rng_txt([S[k]["time_total_s"] for k in ORDER], "%.2f")))
    A("- **评估 30 次时基线离最优还远**(full 条件,七个模型的平均遗憾范围):" + ";".join(
        "%s %s%%" % (METHOD_ZH[m], rng_txt(list(best30[m]), "%.1f")) for m in base["methods"]) + "。"
      "transformer 上还有种子在 30 次里一个合法候选都没碰到(§3.3 方括号)。")
    n_all = {m: sum(1 for k in ORDER if reach(k, "full", m)["reached"] == base["seeds"]) for m in base["methods"]}
    A("- **评估到上限(min(%d, 候选数))时**,full 条件下 %d 个种子全部找到最优的模型数:" % (base["cap"], base["seeds"]) + ";".join(
        "%s %d / 7" % (METHOD_ZH[m], n_all[m]) for m in base["methods"]) + "。上限等于或接近候选总数的模型上,这其实就是把空间查完了。")
    avg = {m: sum(reach(k, "full", m)["mean_censored_at_cap"] for k in ORDER) / len(ORDER) for m in base["methods"]}
    order_m = sorted(base["methods"], key=lambda m: avg[m])
    bm = order_m[0]
    share = [100.0 * reach(k, "full", bm)["mean_censored_at_cap"] / B[k]["regimes"]["full"]["n_domain"] for k in ORDER]
    A("- 基线之间:full 条件下找到最优的平均评估数(七个模型平均,没找到的按上限计)从少到多是 " + "、".join(
        "%s %.0f" % (METHOD_ZH[m], avg[m]) for m in order_m) + "。最省的 %s 是随机的 %.0f%%,但它也要查掉候选域的 %s%% 才找到最优。"
      % (METHOD_ZH[bm], 100.0 * avg[bm] / avg["random"], rng_txt(share, "%.0f")))
    lo = {m: [reach(k, "legal_only", m)["mean_censored_at_cap"] for k in ORDER] for m in base["methods"]}
    A("- **legal_only 条件下**候选域只有 %s 个,评估 100 次时除 %s 外都已经是穷举;找到最优的平均评估数:"
      % (rng_txt([B[k]["regimes"]["legal_only"]["n_domain"] for k in ORDER], "%d"),
         " / ".join(name[k] for k in ORDER if B[k]["regimes"]["legal_only"]["n_domain"] > 100))
      + ";".join("%s %s" % (METHOD_ZH[m], rng_txt(lo[m], "%.0f")) for m in base["methods"]) + "。")
    A("- 这个对比**不涉及**估计准不准:所有方法(包括工具)优化的都是同一个估计。工具「最优」的意思只是「在它自己的估计上最小」。")
    A("")

    # ------------------------------------------------------------------ §4
    A("## 4. 稿子里的句子要改成什么")
    A("")
    A("左边是 manuscript_3 现在写的(行号见逐项报告 4),右边是真实空间上算出来、能支撑的说法。")
    A("")

    def at40(k, m):
        c = B[k]["regimes"]["full"]["methods"][m]["curve_mean_regret_pct"]
        return c[39] if len(c) > 39 else None

    r40 = {m: [at40(k, m) for k in ORDER] for m in base["methods"]}
    ill40 = {m: [B[k]["regimes"]["full"]["methods"][m]["budgets"]["30"]["illegal_share_pct"] for k in ORDER] for m in base["methods"]}
    tool5 = [cell(k, "uniform_iid", 5, "regret_mean_pct") for k in ORDER]
    tool10 = [cell(k, "uniform_iid", 10, "regret_mean_pct") for k in ORDER]
    miss5 = [cell(k, "uniform_iid", 5, "miss_rate_pct") for k in ORDER]
    miss10 = [cell(k, "uniform_iid", 10, "miss_rate_pct") for k in ORDER]
    A(table(["稿子现在写的", "真实空间上的数", "怎么写"], [
        ["「0%–30% 乘性高斯噪声、100 次试验、六个标定过的 ZCU102 设计空间」",
         "七个模型,`dse.py` 自己枚举的 %s 个候选(合法 %s 个);%s 次试验;均匀 / 对数正态 / 成组三种噪声;参考真值是估计本身"
         % (rng_txt([S[k]["n_candidates"] for k in ORDER], "%d"), rng_txt([S[k]["n_legal"] for k in ORDER], "%d"), n0(noise["trials"])),
         "写成「在工具自己的候选表上的 Monte-Carlo;遗憾相对于同一个解析估计」;去掉 calibrated、ZCU102 estimator noise 这类让人以为有板上数的词"],
        ["「编译出来的静态规则剪掉 55.4%–95.3% 的装得下的设计」",
         "定理前提登记表拒绝的:VGG-16、ResNet-50 各 %d / %d = %.1f%%(`conv.wt_group`),另外五个模型 0"
         % (S["vgg16"]["n_premise_refused"], S["vgg16"]["n_candidates"], 100.0 * S["vgg16"]["n_premise_refused"] / S["vgg16"]["n_candidates"])
         + ";预算内的候选里 `dse.py` 全部静态条件筛掉的是 %s%%,其中大部分是读通路建不出 / MX 档没标定,不是定理前提" % rng_txt(cut, "%.0f"),
         "要么写定理前提那两个数,要么写「预算内的候选有 %s%% 不可选」并说明原因的组成。不能写成「规则剪掉」。95.3%% 来自旧脚本的一个 bug"
         % rng_txt(cut, "%.0f")],
        ["「幸存者漏选严格 0.0%」",
         "±5%% 逐候选噪声下工具的选择不是最优的比例 %s%%,±10%% 时 %s%%(CNN 高、transformer 低)" % (rng_txt(miss5, "%.0f"), rng_txt(miss10, "%.0f")),
         "不能写 0.0%。能写的是:合法性过滤不依赖估计,所以噪声不会让合法的最优被「剪掉」;但最后选哪一个仍然依赖估计"],
        ["「标定噪声(5%–10%)下 Top-1 的平均遗憾 0.95%–1.80%」",
         "工具的规则:±5%% 时 %s%%,±10%% 时 %s%%(七个模型的范围)" % (rng_txt(tool5), rng_txt(tool10)),
         "换成这两个范围;并写明重建之后实测的误差是 0.7%–25.6%,不止 5%–10%"],
        ["「Top-4 一批把平均遗憾压到 0.06 / 0.19 / 0.37 / 0.54 / 1.01 / 1.91%(5–30%)」",
         "七个模型里最大的 Top-4 平均遗憾:±5 / 10 / 15 / 20 / 30%% 时 %s%%(逐候选独立);成组噪声 ±10 / 20 / 30%% 时 %s%%"
         % (" / ".join(f2(topk_max(x, 4)) for x in (5, 10, 15, 20, 30)), " / ".join(f2(topk_max(x, 4, "uniform_group")) for x in (10, 20, 30))),
         "可以换成这组数,但要写明 Top-K 是假设把 K 个都建出来量,工具没有这个功能,也没有真的建"],
        ["「不剪枝的排序平均遗憾 29.9%–46.9%」「低 20.3×」",
         "没有对应的量。能算的是:不看合法性时估计第一名不合法的比例,transformer 约 100%(不加噪声也是),CNN 不加噪声时 0%",
         "删掉这两个数;要留就写第一名不合法的比例"],
        ["「五种基线各 40 次评估、30 个种子;非法提议 47.6%–68.0%,Aivado 0.0%」",
         "full 条件前 30 次评估里不合法的比例:" + ";".join("%s %s%%" % (METHOD_ZH[m], rng_txt(ill40[m], "%.0f")) for m in base["methods"])
         + "。这些「不合法」绝大多数是树里建不出 / 面积没量过的档,不是违反规则的设计;工具自己也把它们都算了一遍",
         "不要写成「基线浪费在非法设计上、Aivado 0%」。可以写候选域里合法的占比"],
        ["「Aivado 的平均延迟低 1.54×–2.72×」",
         "评估 40 次时基线找到的最好合法设计比最优慢(七个模型的平均遗憾范围):" + ";".join(
             "%s %s%%" % (METHOD_ZH[m], rng_txt(r40[m], "%.0f")) for m in base["methods"])
         + "。但工具是把 %s 个候选全算了(%s 秒);给基线同样多的评估,它们也就把空间查完了"
         % (rng_txt([S[k]["n_estimated"] for k in ORDER], "%d"), rng_txt([S[k]["time_total_s"] for k in ORDER], "%.2f")),
         "这一条在真实空间上撑不起来。老实的写法:空间只有几百个候选,穷举不到两秒,所以工具直接穷举;基线在 30–40 次评估内平均还差百分之几十,要到一百次以上才稳定找到最优"],
        ["「保证 0.0% 最优漏选」",
         "穷举在自己的估计上当然不漏;对板上真值没有保证(§2.6:DeiT-S 的第 1 名时序不过、第 2 名比第 4 名慢)",
         "限定成「相对于估计器」;板上的排序结果另写"],
    ]))
    A("")

    # ------------------------------------------------------------------ §5
    A("## 5. 局限")
    A("")
    A("- 没有一个数是新测的。延迟和成本全部是 `dse.py` 的估计;噪声是仿真的。板上的误差只在 §2.6 引用。")
    A("- 候选空间是 `dse.py` 今天(分支 `final`)的枚举:它不含时序,所以 DeiT-S / ViT-S 的「最优」是一颗建出来时序不过的 bit。把那一档去掉以后这两个模型的结论会变(次好的候选 DeiT-S 慢 %.0f%%、ViT-S 慢 %.0f%%)。"
      % (S["deit_small"]["gap_to_second_distinct_pct"], S["vit_small"]["gap_to_second_distinct_pct"]))
    A("- 噪声模型是「每个候选(或每组)一个乘性因子」。真实误差有结构(§2.6),第三种分布只是粗略地学了一下;没有按实测误差逐格式去拟合噪声。")
    A("- Top-K(§2.3)和资源噪声(§2.5)是在工具现有行为之外加的假设,文中都标了。")
    A("- 基线的超参数没有逐模型调,用的是各库的常规设置(§3.1 的表)。模拟退火和坐标下降是自己写的;NSGA-II、高斯过程、TPE 用的是公开的库。"
      "离散空间上的「落到最近的候选」是脚本加的一层,对所有需要它的基线用的是同一个函数。")
    A("- 时间是在有别的负载的机器上量的。")
    A("")
    A("## 6. 重跑和文件")
    A("")
    A("```")
    A("python scripts/paper_exp/nb_space.py        # 约 20 秒,写 noise-baselines-space.json 和 noise-baselines-candidates.json")
    A("python scripts/paper_exp/nb_noise.py        # 约 1 分钟,写 noise-baselines-noise.json")
    A("python scripts/paper_exp/nb_baselines.py    # 10 个进程约 %d 分钟,写 noise-baselines-baselines.json" % max(1, round(base["wall_s"] / 60)))
    A("python scripts/paper_exp/nb_report.py       # 写这份报告和两张图")
    A("```")
    A("")
    A("后两步要 scikit-learn / pymoo / optuna / matplotlib(`scripts/paper_exp/requirements-noise-baselines.txt`)。种子固定:"
      "`nb_space.py`、`nb_noise.py` 重跑逐位相同(计时字段除外);`nb_baselines.py` 的评估次序由种子定,只有时间字段会变。")
    A("")
    A(table(["文件", "内容"], [
        ["`noise-baselines-space.json`", "七个模型的汇总:候选数、合法数、各种原因的计数、工具的选择、间隔、枚举时间"],
        ["`noise-baselines-candidates.json`", "完整的候选表,一行一个候选(属性、估的延迟、合法性、各项原因、资源估值;列的含义见 `scripts/paper_exp/nb_io.py`)"],
        ["`noise-baselines-noise.json`", "噪声实验:每个(模型, 分布, x)的漏选率、遗憾、Top-K、资源噪声"],
        ["`noise-baselines-baselines.json`", "基线:每个(模型, 条件, 方法)的逐种子结果、曲线、时间"],
        ["`noise-baselines-fig-noise.png` / `.pdf`", "图 1:三种噪声分布下的漏选率和平均遗憾" if figs else "(没有生成:缺 matplotlib)"],
        ["`noise-baselines-fig-baselines.png` / `.pdf`", "图 2:full 条件下各基线找到最优的种子占比随评估数的变化" if figs else "(没有生成:缺 matplotlib)"],
    ]))
    A("")
    if figs:
        A("![图 1](noise-baselines-fig-noise.png)")
        A("")
        A("![图 2](noise-baselines-fig-baselines.png)")
        A("")
    # ------------------------------------------------------------------ 结论(放在最前面,数从上面同样的地方取)
    allm = lambda dist, x, f: [cell(k, dist, x, f) for k in ORDER]
    summ = [
        "### 结论(先看这个)",
        "",
        "1. **真实的设计空间很小。** 七个模型的候选是 %s 个,合法的 %s 个;`dse.py` 把整张表算一遍 %s 秒。工具本来就是穷举。"
        % (rng_txt([S[k]["n_candidates"] for k in ORDER], "%d"), rng_txt([S[k]["n_legal"] for k in ORDER], "%d"),
           rng_txt([S[k]["time_total_s"] for k in ORDER], "%.2f")),
        "2. **规则剪掉的没有稿子写的那么多。** 定理前提登记表拒绝的候选:VGG-16、ResNet-50 各 %d 个(%.1f%%),另外五个模型 0。"
        "预算内的候选里不可选的一共占 %s%%,但其余的原因是「读通路在这棵树里建不出」「MX 档没标定」这一类,不是定理前提(§1)。"
        % (S["vgg16"]["n_premise_refused"], 100.0 * S["vgg16"]["n_premise_refused"] / S["vgg16"]["n_candidates"], rng_txt(cut, "%.0f")),
        "3. **有噪声时漏选不是 0。** 仿真(参考真值 = 估计本身,逐候选独立的均匀噪声):±5%% 时工具的选择不是最优的比例,三个 CNN 是 %s%%,"
        "四个 transformer 是 %s%%;平均遗憾 %s%%。±10%% 时平均遗憾 %s%%,±30%% 时 %s%%(单次最坏 %s%%)。"
        "CNN 的前几名只差零点几个百分点,所以容易换,但换了损失也小;transformer 的最优领先 22%% 以上(Qwen 除外),±10%% 以内基本不换,换了就损失几十个百分点。"
        % (rng_txt([cell(k, "uniform_iid", 5, "miss_rate_pct") for k in cnn], "%.0f"),
           rng_txt([cell(k, "uniform_iid", 5, "miss_rate_pct") for k in tfm], "%.0f"),
           rng_txt(allm("uniform_iid", 5, "regret_mean_pct")), rng_txt(allm("uniform_iid", 10, "regret_mean_pct")),
           rng_txt(allm("uniform_iid", 30, "regret_mean_pct")), "%.0f" % max(allm("uniform_iid", 30, "regret_max_pct"))),
        "4. **板上量到的误差比 5%–10% 大,而且成组。** 仓库的记录(§2.6,不是这次测的):重建之后上过板的六个设计,事先登记的预测差 0.7%–25.6%;"
        "DeiT-S 上预测的次序在板上反了;工具今天仍然会选时序没过的那颗。后两件事不在噪声仿真里。",
        "5. **基线对比在真实空间上没有多少意义。** 评估 30 次时各基线离最优还差得远(§3.3),找到最优平均要查 %s 个候选(full 条件,七个模型平均;最少的是%s,最多的是%s);"
        "但整个空间只有几百个候选,穷举不到两秒,基线自己的开销还更大。稿子的「比五种基线快 1.54×–2.72×」换到真实空间后撑不住(§4)。"
        % ("%.0f–%.0f" % (avg[order_m[0]], avg[order_m[-1]]), METHOD_ZH[order_m[0]], METHOD_ZH[order_m[-1]]),
    ]
    L[L.index("__SUMMARY__")] = "\n".join(summ)
    path = os.path.join(OUT_DIR, "noise-baselines.md")
    with open(path, "w", encoding="utf-8", newline="\n") as f:
        f.write("\n".join(L))
    print("wrote", os.path.relpath(path, REPO).replace("\\", "/"), "+ %d figure files" % len(figs))


if __name__ == "__main__":
    main()
