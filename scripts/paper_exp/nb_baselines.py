#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""第 3 步:搜索基线对比(在真实候选空间上,目标 = dse.py 的估计)。

读第 1 步的 noise-baselines-candidates.json(dse.py 自己枚举、自己估的候选表),每个基线在同一张表上搜:
一次「评估」= 查一个候选,拿到 (dse 估的延迟, 合不合法, LUT 估值);被定理前提登记表拒绝的候选没有估值,只告诉「不合法」。
重复查同一个候选不计数(只数不同的候选)。

两种信息条件,各跑一遍:
  full        候选域 = dse 枚举的全部候选(含不合法的)。基线事先不知道哪个合法,评估了才知道。
  legal_only  候选域 = dse 的合法集合。基线和工具用同一个静态过滤,只在合法候选里搜。

基线(每个 30 个种子):
  random  均匀随机、不放回。
  sa      模拟退火:邻居 = 改一个属性再落到最近的候选;能量 = ln(延迟),不合法的再加 5(没有估值的按见过的最大值加 5);
          温度从 0.5 几何降到 0.01(按已用的评估数);连续 50 次没有新候选就跳到一个没查过的随机候选。
  nsga2   pymoo 的 NSGA-II(非支配排序 + 拥挤距离):两个目标 (ln 延迟, LUT 估值),一个约束(合法);种群 20;
          整数编码 + SBX / 多项式变异 + 取整;后代落到最近的候选(Repair)。连续 50 代没有新候选就停(种群收敛)。
  gp_bo   scikit-learn 高斯过程(Matern 5/2、每维一个长度尺度、超参数按边际似然拟合)+ 带约束的期望改进:
          EI(ln 延迟)× P(合法),P 来自对 ±1 标签的第二个高斯过程;5 个随机起点;每步在全部没查过的候选上取最大。
  tpe     optuna 的 TPE(multivariate,带约束);提议落到最近的没查过的候选,按真正查的那个候选的属性回填。
  cd      贪心坐标下降 + 随机重启:轮流沿一个属性把所有取值查一遍,走到最好的;一整轮没有改进就重启。

指标:查到最优 / 进到 1% 以内用了几次评估;评估 10 / 30 / 100 / 300 次时找到的最好合法候选的遗憾;
      没找到任何合法候选的种子单独计数(不拿别的数顶替);查到的候选里不合法的比例;算法自己花的时间。

依赖:numpy、scipy、scikit-learn、pymoo、optuna(版本见 requirements-noise-baselines.txt)。
用法:python scripts/paper_exp/nb_baselines.py [--seeds 30] [--workers 8] [--methods random,sa,...] [--models vgg16,...]
"""
import argparse
import json
import math
import os
import platform
import sys
import time
import warnings

os.environ.setdefault("OMP_NUM_THREADS", "1")
os.environ.setdefault("OPENBLAS_NUM_THREADS", "1")
os.environ.setdefault("MKL_NUM_THREADS", "1")

import numpy as np  # noqa: E402

HERE = os.path.dirname(os.path.abspath(__file__))
if HERE not in sys.path:
    sys.path.insert(0, HERE)
import nb_io  # noqa: E402
from nb_io import ATTRS, OUT_DIR, REPO  # noqa: E402

CATEGORICAL = {"prec", "mx_kind", "mx_lib"}        # 其余属性有大小次序
BUDGETS = [10, 30, 100, 300]
CAP = 300
METHODS = ["random", "sa", "nsga2", "gp_bo", "tpe", "cd"]
REGIMES = ["full", "legal_only"]
SEED0 = 1000


# --------------------------------------------------------------------------- 候选域
class Space:
    def __init__(self, cands, regime):
        if regime == "legal_only":
            cands = [c for c in cands if c["legal"]]
        self.n = len(cands)
        self.cap = min(self.n, CAP)
        self.legal = np.array([c["legal"] for c in cands], dtype=bool)
        self.lnv = np.array([math.log(c["value"]) if c["value"] is not None else np.nan for c in cands])
        self.value = np.array([c["value"] if c["value"] is not None else np.nan for c in cands], dtype=float)
        self.lut = np.array([c["lut"] if c["lut"] is not None else np.nan for c in cands], dtype=float)
        self.best = float(np.nanmin(np.where(self.legal, self.value, np.nan)))
        #   属性 -> 取值的序号(只留取值不止一个的属性)
        cols, names, cards = [], [], []
        for a in ATTRS:
            vals = sorted(set(c["attrs"][a] for c in cands), key=lambda v: (isinstance(v, str), v))
            if len(vals) < 2:
                continue
            pos = {v: i for i, v in enumerate(vals)}
            cols.append([pos[c["attrs"][a]] for c in cands])
            names.append(a)
            cards.append(len(vals))
        self.attr = np.array(cols, dtype=int).T.reshape(self.n, len(names))
        self.names, self.cards = names, cards
        self.index = {tuple(r): i for i, r in enumerate(self.attr.tolist())}
        #   高斯过程用的数值特征:有次序的属性一列(序号缩到 [0, 1]),无次序的属性 one-hot
        f = []
        for k, a in enumerate(names):
            if a in CATEGORICAL:
                for v in range(cards[k]):
                    f.append((self.attr[:, k] == v).astype(float))
            else:
                f.append(self.attr[:, k] / max(1, cards[k] - 1))
        self.feat = np.array(f).T.reshape(self.n, len(f))

    def repair(self, x, rng, fixed=None, exclude=None):
        """离属性向量 x 最近(不同属性的个数最少)的候选;并列时随机取一个。fixed = (属性号, 取值):只在这一列等于该值的候选里找;
        exclude = 布尔数组,True 的候选不取。找不到返回 None。"""
        d = (self.attr != np.asarray(x)).sum(1).astype(float)
        if fixed is not None:
            d[self.attr[:, fixed[0]] != fixed[1]] = np.inf
        if exclude is not None:
            d[exclude] = np.inf
        m = d.min()
        if not np.isfinite(m):
            return None
        idx = np.flatnonzero(d == m)
        return int(idx[rng.integers(len(idx))])


class Run:
    """一次搜索:记下查过的不同候选的次序。"""

    def __init__(self, space):
        self.s = space
        self.order = []
        self.seen = np.zeros(space.n, dtype=bool)

    @property
    def full(self):
        return len(self.order) >= self.s.cap

    def eval(self, i):
        if not self.seen[i]:
            self.seen[i] = True
            self.order.append(int(i))
        return self.s.lnv[i], bool(self.s.legal[i]), self.s.lut[i]


def key_of(space, i):
    """比较两个候选:合法的在前,再比估的延迟(没有估值的排最后)。"""
    v = space.lnv[i]
    return (0 if space.legal[i] else 1, v if not np.isnan(v) else np.inf)


# --------------------------------------------------------------------------- 基线
def run_random(space, seed):
    rng = np.random.default_rng(seed)
    r = Run(space)
    for i in rng.permutation(space.n)[:space.cap]:
        r.eval(i)
    return r.order


def run_sa(space, seed):
    rng = np.random.default_rng(seed)
    r = Run(space)
    worst = [0.0]

    def energy(i):
        v, legal, _ = r.eval(i)
        if not np.isnan(v):
            worst[0] = max(worst[0], v)
        base = v if not np.isnan(v) else worst[0]
        return base + (0.0 if legal else 5.0)

    cur = int(rng.integers(space.n))
    e_cur = energy(cur)
    stale, it = 0, 0
    t0, t1 = 0.5, 0.01
    while not r.full and it < 200 * space.cap:
        it += 1
        temp = t0 * (t1 / t0) ** (len(r.order) / space.cap)
        k = int(rng.integers(len(space.names)))
        choices = [v for v in range(space.cards[k]) if v != space.attr[cur, k]]
        v = choices[int(rng.integers(len(choices)))]
        x = space.attr[cur].copy()
        x[k] = v
        nb = space.repair(x, rng, fixed=(k, v))
        if nb is None or nb == cur:
            continue
        new = not r.seen[nb]
        e_nb = energy(nb)
        stale = 0 if new else stale + 1
        if e_nb <= e_cur or rng.random() < math.exp(-(e_nb - e_cur) / temp):
            cur, e_cur = nb, e_nb
        if stale >= 50 and not r.full:
            rest = np.flatnonzero(~r.seen)
            cur = int(rest[rng.integers(len(rest))])
            e_cur = energy(cur)
            stale = 0
    return r.order


def run_cd(space, seed):
    rng = np.random.default_rng(seed)
    r = Run(space)
    while not r.full:
        rest = np.flatnonzero(~r.seen)
        cur = int(rest[rng.integers(len(rest))])
        r.eval(cur)
        improved = True
        while improved and not r.full:
            improved = False
            for k in rng.permutation(len(space.names)):
                line = [cur]
                for v in range(space.cards[k]):
                    if v == space.attr[cur, k] or r.full:
                        continue
                    x = space.attr[cur].copy()
                    x[k] = v
                    j = space.repair(x, rng, fixed=(int(k), v))
                    if j is not None:
                        r.eval(j)
                        line.append(j)
                b = min(line, key=lambda i: key_of(space, i))
                if key_of(space, b) < key_of(space, cur):
                    cur, improved = b, True
    return r.order


class _Stop(Exception):
    pass


def run_nsga2(space, seed):
    from pymoo.algorithms.moo.nsga2 import NSGA2
    from pymoo.core.problem import ElementwiseProblem
    from pymoo.core.repair import Repair
    from pymoo.operators.crossover.sbx import SBX
    from pymoo.operators.mutation.pm import PM
    from pymoo.operators.repair.rounding import RoundingRepair
    from pymoo.operators.sampling.rnd import IntegerRandomSampling
    from pymoo.optimize import minimize

    rng = np.random.default_rng(seed)
    r = Run(space)
    big_f = float(np.nanmax(space.lnv)) + 5.0
    big_l = float(np.nanmax(space.lut)) * 2.0

    class Dom(Repair):
        def _do(self, problem, X, **kw):
            out = np.array(X, dtype=int)
            for q in range(len(out)):
                x = np.clip(np.rint(out[q]).astype(int), 0, np.array(space.cards) - 1)
                out[q] = space.attr[space.repair(x, rng)]
            return out

    class Prob(ElementwiseProblem):
        def __init__(self):
            super().__init__(n_var=len(space.names), n_obj=2, n_ieq_constr=1, xl=np.zeros(len(space.names)),
                             xu=np.array(space.cards) - 1, vtype=int)

        def _evaluate(self, x, out, *a, **kw):
            i = space.index.get(tuple(int(v) for v in np.rint(x)))
            if i is None:
                i = space.repair(np.rint(x).astype(int), rng)
            if r.full and not r.seen[i]:
                raise _Stop()
            v, legal, lut = r.eval(i)
            out["F"] = [v if not np.isnan(v) else big_f, lut if not np.isnan(lut) else big_l]
            out["G"] = [0.0 if legal else 1.0]

    algo = NSGA2(pop_size=20, sampling=IntegerRandomSampling(),
                 crossover=SBX(prob=0.9, eta=15, vtype=float, repair=RoundingRepair()),
                 mutation=PM(eta=20, vtype=float, repair=RoundingRepair()),
                 repair=Dom(), eliminate_duplicates=True)
    state = {"n": 0, "stale": 0}

    def on_gen(_algo):
        #   连续 50 代没有查到新候选(种群收敛了)就停;剩下的预算不用,曲线保持不变
        state["stale"] = 0 if len(r.order) > state["n"] else state["stale"] + 1
        state["n"] = len(r.order)
        if state["stale"] >= 50 or r.full:
            raise _Stop()

    try:
        minimize(Prob(), algo, ("n_gen", 400), seed=int(seed), verbose=False, callback=on_gen)
    except _Stop:
        pass
    return r.order


def run_gp_bo(space, seed):
    from scipy.stats import norm
    from sklearn.exceptions import ConvergenceWarning
    from sklearn.gaussian_process import GaussianProcessRegressor
    from sklearn.gaussian_process.kernels import ConstantKernel, Matern, WhiteKernel

    warnings.simplefilter("ignore", ConvergenceWarning)
    rng = np.random.default_rng(seed)
    r = Run(space)
    X = space.feat
    d = X.shape[1]

    def k0():
        return (ConstantKernel(1.0, (1e-2, 1e2)) * Matern(length_scale=np.ones(d), length_scale_bounds=(0.05, 20.0), nu=2.5)
                + WhiteKernel(1e-3, (1e-6, 1e-1)))

    kern = {"obj": None, "con": None}

    def fit(which, Xt, yt, refit):
        k = kern[which] if kern[which] is not None else k0()
        gp = GaussianProcessRegressor(kernel=k, alpha=1e-8, normalize_y=True,
                                      optimizer="fmin_l_bfgs_b" if (refit or kern[which] is None) else None,
                                      n_restarts_optimizer=0, random_state=int(seed))
        gp.fit(Xt, yt)
        kern[which] = gp.kernel_
        return gp.predict(X, return_std=True)

    for i in rng.choice(space.n, size=min(5, space.cap), replace=False):
        r.eval(i)
    while not r.full:
        ev = np.array(r.order)
        n_ev = len(ev)
        y = space.lnv[ev]
        hasv = ~np.isnan(y)
        leg = space.legal[ev]
        rest = np.flatnonzero(~r.seen)
        if hasv.sum() < 2 or not leg.any():
            r.eval(int(rest[rng.integers(len(rest))]))        # 还没有合法点 / 估值太少:随机再查一个
            continue
        refit = n_ev <= 40 or (n_ev <= 120 and n_ev % 5 == 0) or n_ev % 20 == 0
        with warnings.catch_warnings():
            warnings.simplefilter("ignore")
            mu, sd = fit("obj", X[ev][hasv], y[hasv], refit)
            if leg.all():
                pf = np.ones(space.n)
            else:
                mc, sc = fit("con", X[ev], np.where(leg, 1.0, -1.0), refit)
                pf = norm.cdf(mc / np.maximum(sc, 1e-9))
        best = y[leg & hasv].min()
        sd = np.maximum(sd, 1e-9)
        z = (best - mu) / sd
        acq = ((best - mu) * norm.cdf(z) + sd * norm.pdf(z)) * pf
        acq = acq[rest]
        top = rest[np.flatnonzero(acq >= acq.max() - 1e-15)]
        r.eval(int(top[rng.integers(len(top))]))
    return r.order


def run_tpe(space, seed):
    import optuna
    from optuna.distributions import CategoricalDistribution, IntDistribution

    optuna.logging.set_verbosity(optuna.logging.ERROR)
    warnings.simplefilter("ignore")
    rng = np.random.default_rng(seed)
    r = Run(space)
    dists = {}
    for k, a in enumerate(space.names):
        dists[a] = (CategoricalDistribution(tuple(range(space.cards[k]))) if a in CATEGORICAL
                    else IntDistribution(0, space.cards[k] - 1))
    sampler = optuna.samplers.TPESampler(seed=int(seed), n_startup_trials=10, multivariate=True,
                                         constraints_func=lambda t: t.system_attrs.get("constraints", (0.0,)))
    study = optuna.create_study(direction="minimize", sampler=sampler)
    worst = 0.0
    while not r.full:
        trial = study.ask(dists)
        x = [trial.params[a] for a in space.names]
        i = space.repair(x, rng, exclude=r.seen)            # 最近的、还没查过的候选
        v, legal, _ = r.eval(i)
        if not np.isnan(v):
            worst = max(worst, v)
        yv = float(v) if not np.isnan(v) else worst + 1.0
        study.tell(trial, state=optuna.trial.TrialState.FAIL)   # 提议本身不记;记真正查的那个候选
        study.add_trial(optuna.trial.create_trial(
            params={a: int(space.attr[i, k]) for k, a in enumerate(space.names)}, distributions=dists, value=yv,
            system_attrs={"constraints": (0.0 if legal else 1.0,)}))
    return r.order


RUNNERS = {"random": run_random, "sa": run_sa, "nsga2": run_nsga2, "gp_bo": run_gp_bo, "tpe": run_tpe, "cd": run_cd}

_SPACES = {}


def _space(key, regime):
    if (key, regime) not in _SPACES:
        if "_tables" not in _SPACES:
            _SPACES["_tables"] = nb_io.read_candidates()
        _SPACES[(key, regime)] = Space(_SPACES["_tables"][key], regime)
    return _SPACES[(key, regime)]


def job(args):
    key, regime, method, s = args
    sp = _space(key, regime)
    t0 = time.perf_counter()
    order = RUNNERS[method](sp, SEED0 + s)
    dt = time.perf_counter() - t0
    if len(set(order)) != len(order) or len(order) > sp.cap:
        raise AssertionError("bad evaluation order from %s" % method)
    return key, regime, method, s, order, dt


# --------------------------------------------------------------------------- 汇总
def _msd(a):
    a = np.asarray(a, dtype=float)
    if len(a) == 0:
        return {"n": 0, "mean": None, "std": None, "median": None, "min": None, "max": None}
    return {"n": int(len(a)), "mean": float(a.mean()), "std": float(a.std(ddof=1)) if len(a) > 1 else 0.0,
            "median": float(np.median(a)), "min": float(a.min()), "max": float(a.max())}


def aggregate(sp, runs):
    """runs = [(order, 秒)],一个 (模型, 条件, 方法) 的全部种子。"""
    S = len(runs)
    curves = np.full((S, sp.cap), np.inf)
    illegal = np.zeros((S, sp.cap))
    used = []
    for q, (order, _dt) in enumerate(runs):
        best = np.inf
        nill = 0
        for k in range(sp.cap):
            if k < len(order):
                i = order[k]
                if sp.legal[i]:
                    best = min(best, sp.value[i])
                else:
                    nill += 1
            curves[q, k] = best
            illegal[q, k] = nill / (min(k, len(order) - 1) + 1)
        used.append(len(order))
    reg = curves / sp.best - 1.0                                   # inf = 还没找到合法候选
    out = {"n_domain": sp.n, "cap": sp.cap, "seeds": S, "evals_used": _msd(used), "budgets": {}}
    for b in BUDGETS:
        k = min(b, sp.cap) - 1
        rb = reg[:, k]
        found = np.isfinite(rb)
        out["budgets"][str(b)] = {
            "exhaustive": b >= sp.n, "evals": k + 1, "no_legal_found": int((~found).sum()),
            "regret_pct": _msd(rb[found] * 100), "at_optimum": int((rb == 0).sum()), "within_1pct": int((rb <= 0.01).sum()),
            "illegal_share_pct": float(illegal[:, k].mean() * 100),
            "regret_pct_per_seed": [None if not np.isfinite(v) else round(float(v) * 100, 4) for v in rb]}
    for name, thr in (("to_optimum", 0.0), ("to_within_1pct", 0.01)):
        first = []
        for q in range(S):
            hit = np.flatnonzero(reg[q] <= thr)
            first.append(int(hit[0]) + 1 if len(hit) else None)
        ok = [v for v in first if v is not None]
        cens = [v if v is not None else sp.cap for v in first]
        out["evals_" + name] = {"reached": len(ok), "of": S, "stats_reached": _msd(ok), "mean_censored_at_cap": float(np.mean(cens)),
                                "per_seed": first}
    fin = np.where(np.isfinite(reg), reg, np.nan)
    with warnings.catch_warnings():
        warnings.simplefilter("ignore")
        out["curve_mean_regret_pct"] = [None if np.isnan(v) else round(float(v) * 100, 4) for v in np.nanmean(fin, axis=0)]
        out["curve_median_regret_pct"] = [None if np.isnan(v) else round(float(v) * 100, 4) for v in np.nanmedian(fin, axis=0)]
    out["curve_found_legal"] = [int(v) for v in np.isfinite(reg).sum(axis=0)]
    out["algo_time_s"] = _msd([dt for _o, dt in runs])
    return out


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--seeds", type=int, default=30)
    ap.add_argument("--workers", type=int, default=8)
    ap.add_argument("--methods", default=",".join(METHODS))
    ap.add_argument("--models", default="")
    ap.add_argument("--regimes", default=",".join(REGIMES))
    ap.add_argument("--out", default="noise-baselines-baselines.json")
    a = ap.parse_args()
    space = nb_io.read_json("noise-baselines-space.json")
    keys = [k for k in space["models"] if not a.models or k in a.models.split(",")]
    methods = a.methods.split(",")
    regimes = a.regimes.split(",")
    jobs = [(k, rg, m, s) for k in keys for rg in regimes for m in methods for s in range(a.seeds)]
    #   慢的(高斯过程)先发,进度更均匀
    jobs.sort(key=lambda j: (j[2] != "gp_bo", j[2] != "tpe"))
    t0 = time.perf_counter()
    res = {}
    if a.workers > 1:
        import multiprocessing as mp
        with mp.Pool(a.workers) as pool:
            for n, (k, rg, m, s, order, dt) in enumerate(pool.imap_unordered(job, jobs, chunksize=1)):
                res.setdefault((k, rg, m), {})[s] = (order, dt)
                if (n + 1) % 200 == 0:
                    sys.stdout.write("  %d / %d jobs, %.0f s\n" % (n + 1, len(jobs), time.perf_counter() - t0))
                    sys.stdout.flush()
    else:
        for j in jobs:
            k, rg, m, s, order, dt = job(j)
            res.setdefault((k, rg, m), {})[s] = (order, dt)
    import scipy
    vers = {"python": platform.python_version(), "numpy": np.__version__, "scipy": scipy.__version__}
    for mod in ("sklearn", "pymoo", "optuna"):
        try:
            vers[mod] = __import__(mod).__version__
        except ImportError:
            vers[mod] = None
    out = {"_doc": "搜索基线对比:目标 = dse.py 的估计(查 noise-baselines-candidates.json 的候选表),评估数只数不同的候选。"
                   "脚本 scripts/paper_exp/nb_baselines.py。",
           "seeds": a.seeds, "seed0": SEED0, "budgets": BUDGETS, "cap": CAP, "methods": methods, "regimes": regimes,
           "versions": vers, "wall_s": None, "workers": a.workers, "models": {}}
    for k in keys:
        ms = space["models"][k]
        mo = {"paper_name": ms["paper_name"], "tool": {
            "evals_full": ms["n_estimated"], "premise_checks_only": ms["n_premise_refused"], "n_candidates": ms["n_candidates"],
            "n_legal": ms["n_legal"], "regret_pct": 0.0, "time_unified_best_s": ms["time_unified_best_s"],
            "time_explore_s": ms["time_explore_s"], "time_per_estimated_candidate_ms": ms["time_per_estimated_candidate_ms"]},
            "regimes": {}}
        for rg in regimes:
            sp = _space(k, rg)
            mo["regimes"][rg] = {"n_domain": sp.n, "n_legal": int(sp.legal.sum()), "n_attrs": len(sp.names), "attrs": sp.names,
                                 "cards": sp.cards, "n_optimal": int((sp.value[sp.legal] == sp.best).sum()), "methods": {}}
            for m in methods:
                runs = [res[(k, rg, m)][s] for s in range(a.seeds)]
                mo["regimes"][rg]["methods"][m] = aggregate(sp, runs)
        out["models"][k] = mo
    out["wall_s"] = time.perf_counter() - t0
    os.makedirs(OUT_DIR, exist_ok=True)
    path = os.path.join(OUT_DIR, a.out)
    with open(path, "w", encoding="utf-8", newline="\n") as f:
        json.dump(out, f, ensure_ascii=False, indent=1)
        f.write("\n")
    print("wrote", os.path.relpath(path, REPO).replace("\\", "/"), "in %.0f s" % out["wall_s"])


if __name__ == "__main__":
    main()
