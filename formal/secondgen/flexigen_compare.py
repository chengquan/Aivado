#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""flexigen_compare.py —— FlexiGen VersaCore(snax_cluster b999090b)上三种办法的对照(改进清单第 65 条):

  (a) 普通参数断言:FlexiGen 自己的 require(转写,flexigen_versacore.fg_requires,和真的展开逐个对过)
      + snitch-forge/versacore_forge.py 的配置检查(A、B 8 位、D 32 位,不查 C);
  (b) 随机差分测试:从文档化的合法空间里随机抽配置(过 (a) 的检查)、随机全范围输入(含负数),
      在 FlexiGen 自己的 chiseltest 里跑 SpatialArray(formal/secondgen/flexigen/SgRandDiffTest.scala),和普通 GEMM 参考比;
  (c) 登记表 + 覆盖检查:不模拟,静态求值 formal/secondgen/flexigen_premises.json 的谓词。

    python formal/secondgen/flexigen_compare.py jobs > jobs.txt              # 生成 chiseltest 的作业(三个空间 × 种子 × 预算)
    python formal/secondgen/flexigen_compare.py analyze <SGRAND 日志> ...    # 收日志 + 模型 Monte Carlo + 断言计数 → JSON
                                                                              # (formal/secondgen/flexigen_compare.json)
    python formal/secondgen/flexigen_compare.py check                        # 重算不依赖日志的部分,和入库的 JSON 比(check_second_gen 用)

抽样(「一个合格工程师不看定理会怎么抽」):每个参数在它的文档化取值里均匀抽,FlexiGen 的 require(和空间 forge 时
versacore_forge 的检查)不过就重抽;总线宽取刚好够(和 SgArrayTest 一样)。输入照 FlexiGen 自己的 VersaCoreTest:
每个元素在 [0, 2^w) 里均匀抽位模式(即全范围有符号数,约一半是负的)。
"""
import itertools
import json
import os
import random
import statistics
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import flexigen_versacore as fv  # noqa: E402

P_VALS = [8, 16, 32, 64]                 # 乘法器数:AdderTree 要 2 的幂;8 … 64 保持模拟便宜(交付配置是 64 / 512 / 1024)
DIM_VALS = list(range(1, 9))             # Mu、Ku、Nu 各在 1 … 8 里抽(Ku 不是 2 的幂、Mu·Ku·Nu > P 的被 require 拒掉重抽)
AB_VALS = [4, 8, 16]                     # A、B 元素位宽(FlexiGen 的 Int4 / Int8 / Int16;自己的测试用了 Int4、Int8、Int16)
CD_VALS = [8, 16, 32]                    # C、D 元素位宽(Int8 / Int16 / Int32)
SPACES = {
    "hw": "FlexiGen require only: Aw, Bw in {4, 8, 16}; Cw, Dw in {8, 16, 32} independently",
    "forge": "FlexiGen require + versacore_forge.py: Aw = Bw = 8, Dw = 32, Cw in {8, 16, 32} (forge does not check C)",
    "typical": "as FlexiGen's own VersaCoreTest: Cw = Dw in {8, 16, 32}, Aw, Bw in {4, 8, 16}",
}
SIM_SEEDS = range(20)                    # 真模拟:每个空间 20 个种子
SIM_BUDGET = 20                          # 每个种子 20 次模拟
MC_SEEDS = 10000                         # 模型 Monte Carlo:每个空间 1 万个种子(模型和 chiseltest 逐值对过,见 analyze)
MC_BUDGET = 64


def forge_ok(aw, bw, cw, dw):
    """snitch-forge/versacore_forge.py Cluster.__init__ 里和位宽有关的检查(第 58-62 行):A、B 8 位,D 32 位;C 不查。"""
    return aw == 8 and bw == 8 and dw == 32


def sample_config(rnd, space):
    while True:
        P = rnd.choice(P_VALS)
        mu, ku, nu = rnd.choice(DIM_VALS), rnd.choice(DIM_VALS), rnd.choice(DIM_VALS)
        if space == "forge":
            aw, bw, dw, cw = 8, 8, 32, rnd.choice(CD_VALS)
        elif space == "typical":
            aw, bw = rnd.choice(AB_VALS), rnd.choice(AB_VALS)
            cw = dw = rnd.choice(CD_VALS)
        else:
            aw, bw, cw, dw = rnd.choice(AB_VALS), rnd.choice(AB_VALS), rnd.choice(CD_VALS), rnd.choice(CD_VALS)
        if fv.fg_requires(P, aw, bw, cw, dw, [(mu, ku, nu)], **fv.natural_widths(mu, ku, nu, aw, bw, cw, dw)):
            continue
        if space == "forge" and not forge_ok(aw, bw, cw, dw):
            continue
        return dict(aw=aw, bw=bw, cw=cw, dw=dw, mu=mu, ku=ku, nu=nu, p=P)


def sample_inputs(rnd, c):
    return ([rnd.randrange(1 << c["aw"]) for _ in range(c["mu"] * c["ku"])],
            [rnd.randrange(1 << c["bw"]) for _ in range(c["nu"] * c["ku"])],
            [rnd.randrange(1 << c["cw"]) for _ in range(c["mu"] * c["nu"])])


def job_stream(space, seed):
    rnd = random.Random("%s-%d" % (space, seed))
    while True:
        c = sample_config(rnd, space)
        A, B, C = sample_inputs(rnd, c)
        yield c, A, B, C


def model_d(c, A, B, C):
    return fv.model_out(c["mu"], c["ku"], c["nu"], c["p"], c["aw"], c["bw"], c["cw"], c["dw"], A, B, C)


def ref_d(c, A, B, C):
    return fv.ref_out(c["mu"], c["ku"], c["nu"], c["aw"], c["bw"], c["cw"], c["dw"], A, B, C)


def registry_flags(c):
    return fv.check(fv.env_of(c["mu"], c["ku"], c["nu"], c["p"], c["cw"], c["dw"]))


def jobs():
    out = []
    for space in SPACES:
        for seed in SIM_SEEDS:
            for i, (c, A, B, C) in zip(range(SIM_BUDGET), job_stream(space, seed)):
                out.append("%s-%d-%d %d %d %d %d %d %d %d %d %s %s %s" % (
                    space, seed, i, c["aw"], c["bw"], c["cw"], c["dw"], c["mu"], c["ku"], c["nu"], c["p"],
                    ",".join(map(str, A)), ",".join(map(str, B)), ",".join(map(str, C))))
    return out


# ------------------------------------------------------------------ (a) 断言

def assertion_counts():
    """原始(拒绝之前的)抽样空间上,FlexiGen 的 require / forge 各拒多少,Cw < Dw(登记表拒)的里头它们拒多少。"""
    cnt = {"raw_configs": 0, "require_reject": 0, "require_accept": 0, "require_accept_registry_reject": 0,
           "require_forge_accept": 0, "require_forge_accept_registry_reject": 0, "registry_reject_caught_by_require": 0,
           "registry_reject_caught_by_forge_only": 0}
    for P, mu, ku, nu, aw, bw, cw, dw in itertools.product(P_VALS, DIM_VALS, DIM_VALS, DIM_VALS, AB_VALS, AB_VALS,
                                                            CD_VALS, CD_VALS):
        cnt["raw_configs"] += 1
        t = not fv.fg_requires(P, aw, bw, cw, dw, [(mu, ku, nu)], **fv.natural_widths(mu, ku, nu, aw, bw, cw, dw))
        r_width = dw > cw
        cnt["require_reject"] += not t
        cnt["require_accept"] += t
        if t and r_width:
            cnt["require_accept_registry_reject"] += 1
        f = t and forge_ok(aw, bw, cw, dw)
        cnt["require_forge_accept"] += f
        if f and r_width:
            cnt["require_forge_accept_registry_reject"] += 1
        if t and r_width and not forge_ok(aw, bw, cw, dw):
            cnt["registry_reject_caught_by_forge_only"] += 1
    # require 拒掉的原因里没有一条和 Cw、Dw 的关系有关:Cw < Dw 的配置被 require 拒绝,只是因为形状 / 乘法器数不合法
    for P, mu, ku, nu, cw, dw in itertools.product(P_VALS, DIM_VALS, DIM_VALS, DIM_VALS, CD_VALS, CD_VALS):
        if dw > cw:
            bad = fv.fg_requires(P, 8, 8, cw, dw, [(mu, ku, nu)], **fv.natural_widths(mu, ku, nu, 8, 8, cw, dw))
            ok_shape = fv.is_pow2(ku) and mu * ku * nu <= P
            if bad and ok_shape:
                cnt["registry_reject_caught_by_require"] += 1
    return cnt


# ------------------------------------------------------------------ (b) 模型 Monte Carlo

def first_detect(space, seed, budget):
    """这个种子的作业流里第一次输出 ≠ 参考是第几次模拟(1 起);预算内没有就 None。也返回第一次撞上 Cw < Dw 配置是第几次。"""
    hit_bad = None
    for i, (c, A, B, C) in zip(range(budget), job_stream(space, seed)):
        if hit_bad is None and c["dw"] > c["cw"]:
            hit_bad = i + 1
        if model_d(c, A, B, C) != ref_d(c, A, B, C):
            return i + 1, hit_bad
    return None, hit_bad


def monte_carlo(space, seeds, budget):
    firsts, bads = [], []
    for s in range(seeds):
        f, b = first_detect(space, s, budget)
        firsts.append(f)
        bads.append(b)
    det = [f for f in firsts if f is not None]
    curve = {b: sum(1 for f in det if f <= b) / seeds for b in (1, 2, 3, 5, 10, 20, 50, budget)}
    return {"seeds": seeds, "budget": budget, "detected": len(det),
            "p_detect_within": {str(k): round(v, 4) for k, v in curve.items()},
            "sims_to_detect_mean": round(statistics.mean(det), 3) if det else None,
            "sims_to_detect_median": statistics.median(det) if det else None,
            "sims_to_detect_p95": sorted(det)[int(0.95 * len(det)) - 1] if det else None,
            "sims_to_first_bad_config_mean": round(statistics.mean([b for b in bads if b]), 3) if any(bads) else None}


def per_config_detection(space, n=20000, seed=7):
    """Cw < Dw 的配置上一次随机输入就露馅的概率(和形状大小的关系)。"""
    rnd = random.Random(seed)
    tot = hit = 0
    small = small_hit = 0
    while tot < n:
        c = sample_config(rnd, space)
        if c["dw"] <= c["cw"]:
            continue
        A, B, C = sample_inputs(rnd, c)
        wrong = model_d(c, A, B, C) != ref_d(c, A, B, C)
        tot += 1
        hit += wrong
        if c["mu"] * c["ku"] * c["nu"] == 1:
            small += 1
            small_hit += wrong
    return {"bad_configs": tot, "detected_by_one_sim": round(hit / tot, 4),
            "shape_1x1x1": small, "shape_1x1x1_detected": round(small_hit / small, 4) if small else None}


# ------------------------------------------------------------------ 从失败样本推条件(Daikon 式,对照用)

VARS = ["aw", "bw", "cw", "dw", "mu", "ku", "nu", "p"]
CONSTS = [1, 2, 4, 8, 16, 32]


def atoms():
    ops = {"<": lambda x, y: x < y, "<=": lambda x, y: x <= y, "==": lambda x, y: x == y, "!=": lambda x, y: x != y}
    out = []
    for x, y in itertools.permutations(VARS, 2):
        for o, f in ops.items():
            if o in ("==", "!=") and x > y:
                continue
            out.append(("%s %s %s" % (x, o, y), (lambda f, x, y: lambda c: f(c[x], c[y]))(f, x, y)))
    for x in VARS:
        for k in CONSTS:
            for o, f in ops.items():
                out.append(("%s %s %d" % (x, o, k), (lambda f, x, k: lambda c: f(c[x], k))(f, x, k)))
                if o in ("<", "<="):
                    out.append(("%d %s %s" % (k, o, x), (lambda f, x, k: lambda c: f(k, c[x]))(f, x, k)))
    return out


def infer(samples):
    """samples: [(config, failed)]。返回「全部失败样本都满足」的原子条件里,精度(满足它的样本中失败的比例)最高的那些。"""
    fails = [c for c, f in samples if f]
    if not fails:
        return None
    best, cands = -1.0, []
    for name, a in ATOMS:
        if not all(a(c) for c in fails):
            continue
        sat = [f for c, f in samples if a(c)]
        prec = sum(sat) / len(sat)
        if prec > best + 1e-12:
            best, cands = prec, [name]
        elif abs(prec - best) <= 1e-12:
            cands.append(name)
    return best, cands


ATOMS = atoms()


def inference_curve(space, seeds=200, budgets=(5, 10, 20, 40, 80, 160)):
    """随机测试的样本(配置 + 对 / 错)要多少个,才能把 `cw < dw` 单独挑出来:在 8 个参数的两两关系和常数比较
    (len(ATOMS) 个原子条件)里,它是「全部失败样本都满足」的条件中精度最高的唯一一个。"""
    res = {}
    for b in budgets:
        unique = 0
        for s in range(seeds):
            smp = [(c, model_d(c, A, B, C) != ref_d(c, A, B, C)) for _, (c, A, B, C) in zip(range(b), job_stream(space, s + 1000))]
            r = infer(smp)
            if r and r[1] == ["cw < dw"]:
                unique += 1
        res[str(b)] = round(unique / seeds, 3)
    return {"seeds": seeds, "atoms": len(ATOMS), "p_cw_lt_dw_unique_top": res}


# ------------------------------------------------------------------ 汇总

def static_part():
    return {
        "spaces": SPACES,
        "sampling": {"multiplier_num": P_VALS, "mu_ku_nu": DIM_VALS, "a_b_widths": AB_VALS, "c_d_widths": CD_VALS,
                     "inputs": "uniform bit patterns in [0, 2^w) per element (full signed range), as FlexiGen's VersaCoreTest",
                     "rejection": "resample until FlexiGen's require (transcribed, matched against real elaboration) and, "
                                  "for space forge, versacore_forge.py's width check pass"},
        "assertions": assertion_counts(),
        # typical 空间(Cw = Dw)在 array_correct 的前提之内,错的概率是 0(定理);Monte Carlo 只跑 1,000 个种子作对照
        "monte_carlo": {sp: monte_carlo(sp, MC_SEEDS if sp != "typical" else MC_SEEDS // 10, MC_BUDGET) for sp in SPACES},
        "one_sim_detection_on_bad_configs": {sp: per_config_detection(sp) for sp in ("hw", "forge")},
        "condition_inference": inference_curve("hw"),
    }


def parse_logs(paths):
    rows = {}
    for p in paths:
        for line in open(p, encoding="utf-8", errors="replace"):
            if "SGRAND " not in line:
                continue
            f = line[line.index("SGRAND "):].split()
            backend, jid = f[1], f[2]
            got = [int(x) for x in f[3][5:-1].split(",")]
            ref = [int(x) for x in f[4][5:-1].split(",")]
            rows[(backend, jid)] = {"got": got, "ref": ref, "match": f[5] == "match=true", "ms": int(f[6][3:])}
    return rows


def analyze(paths):
    sims = parse_logs(paths)
    job = {}
    for space in SPACES:
        for seed in SIM_SEEDS:
            for i, (c, A, B, C) in zip(range(SIM_BUDGET), job_stream(space, seed)):
                job["%s-%d-%d" % (space, seed, i)] = (c, A, B, C)
    out = {"backends": sorted({b for b, _ in sims}), "simulations": len(sims), "model_equals_chiseltest": 0,
           "model_differs": [], "ref_equals_python_ref": 0, "registry_rejected_and_wrong": 0,
           "registry_rejected_and_right": 0, "registry_accepted_and_wrong": 0, "registry_accepted_and_right": 0,
           "per_space": {}}
    for (backend, jid), r in sims.items():
        c, A, B, C = job[jid]
        out["model_equals_chiseltest"] += model_d(c, A, B, C) == r["got"]
        if model_d(c, A, B, C) != r["got"]:
            out["model_differs"].append([backend, jid])
        out["ref_equals_python_ref"] += ref_d(c, A, B, C) == r["ref"]
        rej = bool(registry_flags(c))
        key = "registry_%s_and_%s" % ("rejected" if rej else "accepted", "right" if r["match"] else "wrong")
        out[key] += 1
    for space in SPACES:
        firsts, ms, n = [], [], 0
        for seed in SIM_SEEDS:
            first = None
            for i in range(SIM_BUDGET):
                r = sims.get(("treadle", "%s-%d-%d" % (space, seed, i)))
                if r is None:
                    continue
                n += 1
                ms.append(r["ms"])
                if first is None and not r["match"]:
                    first = i + 1
            firsts.append(first)
        det = [f for f in firsts if f is not None]
        out["per_space"][space] = {
            "seeds": len(SIM_SEEDS), "budget": SIM_BUDGET, "simulations": n,
            "wrong": sum(1 for seed in SIM_SEEDS for i in range(SIM_BUDGET)
                         if not sims.get(("treadle", "%s-%d-%d" % (space, seed, i)), {"match": True})["match"]),
            "seeds_detected": len(det),
            "p_detect_within": {str(b): round(sum(1 for f in det if f <= b) / len(SIM_SEEDS), 3) for b in (1, 2, 3, 5, 10, 20)},
            "sims_to_detect": det,
            "sims_to_detect_mean": round(statistics.mean(det), 2) if det else None,
            "ms_per_sim_median": statistics.median(ms) if ms else None,
            "ms_per_sim_mean": round(statistics.mean(ms)) if ms else None}
    vl = [(jid, r) for (b, jid), r in sims.items() if b == "verilator"]
    if vl:
        out["verilator"] = {"simulations": len(vl),
                            "agrees_with_treadle": sum(1 for jid, r in vl if sims.get(("treadle", jid), {}).get("got") == r["got"]),
                            "ms_per_sim_median": statistics.median([r["ms"] for _, r in vl])}
    return out


def main(argv):
    try:
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    except (AttributeError, ValueError):
        pass
    if argv and argv[0] == "jobs":
        print("\n".join(jobs()))
        return 0
    if argv and argv[0] == "analyze":
        res = {"target": "FlexiGen (KULeuven-MICAS/snax_cluster b999090b) VersaCore SpatialArray, integer path",
               "generator": "formal/secondgen/flexigen_compare.py analyze <logs of SgRandDiffTest.scala>; do not edit",
               "static": static_part(), "chiseltest": analyze(argv[1:])}
        print(json.dumps(res, ensure_ascii=False, indent=1))
        return 0
    if argv and argv[0] == "check":
        stored = json.load(open(os.path.join(HERE, "flexigen_compare.json"), encoding="utf-8"))
        now = json.loads(json.dumps(static_part()))
        if now != stored["static"]:
            print("FAIL: flexigen_compare.json 的 static 部分和重算的不同")
            return 1
        print("OK: static part reproduces")
        return 0
    print(__doc__)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
