#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""flexigen_job.py —— FlexiGen VersaCore(snax_cluster b999090b)作业层面的前提(改进清单第 73 条,外部审稿 v1222 M4)。

登记表第 73 条加了四项(formal/AivadoFormal/SecondGen/FlexiGenJob.lean、FlexiGenPremises.lean):
  versacore.d_serial     生成期:D 的串行化拍数 × S = max(S, Mu·Nu·Dw)(FlexiGen 的 require 查;登记表只是记下来、接到定理上)
  versacore.k_nonzero    运行期:K = temporal_accumulation_times ≥ 1(FlexiGen 只有仿真里的 Chisel assert)
  versacore.c_reuse      运行期:take_in_new_c = 0 时作业只有一块(FlexiGen 不查)
  versacore.zero_point   运行期:零点 CSR 译出来是 0(FlexiGen 不查:阵列不读这个口)
运行期三项没有静态谓词(作业的 CSR 生成时不知道),在 Admissible.job_correct 里是 entry 类的剩余假设;这里的 `runtime_flags`
是驱动在写 CSR 之前可以做的检查(和登记项的文字同义,测试过,不是证明)。

    python formal/secondgen/flexigen_job.py jobs > jobs.txt         # chiseltest 会话(定向反例 + 三个空间 × 20 种子 × 20 作业)
    python formal/secondgen/flexigen_job.py analyze <treadle 日志> [<verilator 日志>] > formal/secondgen/flexigen_job.json
    python formal/secondgen/flexigen_job.py check                    # 重算不依赖日志的部分,和入库的 JSON 比(check_second_gen 用)

模型(`model_session`)和 FlexiGenJob.lean 的 jrun / jstep / cval / emits 同一份定义,每一步的加法树值用
flexigen_versacore 的 Lean 同义模型;参考(`ref_session`)是 FlexiGen 自己的 golden 的意思:
block_gemm_golden_model —— 逐块 D = C + Σ (A − a)(B − b),take_in_new_c = 0 的作业把上一个作业同一块的 D 当 C
(snax-versacore-to-matmul 第二段的 D2 = golden(C = D1))。
"""
import json
import os
import random
import statistics
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import flexigen_versacore as fv  # noqa: E402

AW = BW = 8
CW = DW = 32
W32 = 1 << 32
SHAPES = [(mu, ku, nu) for mu in (1, 2, 3, 4) for ku in (1, 2, 4) for nu in (1, 2, 3, 4)]
P_VALS = [8, 16, 32, 64]
SPACES = {
    "api": "every CSR the driver API exposes (set_versacore_csr, gen_subtraction_config), uniform over its documented "
           "domain: take_in_new_c in {0, 1} (0 only after a job, re-accumulating the same tiling), K in [1, 8], "
           "output_times in [1, 4], zero points uniform int8",
    "api_zp0": "as api, zero points fixed at 0 (as FlexiGen's datagen writes them)",
    "typical": "as FlexiGen's own snax-versacore-to-matmul: M = N = 1 (output_times = 1), zero points 0, "
               "take_in_new_c 1 then 0 / 1 at random, K in [1, 8]",
}
SIM_SEEDS = range(10)
SIM_BUDGET = 20
MC_SEEDS = 10000
MC_BUDGET = 20                           # = SIM_BUDGET:同一预算


# ------------------------------------------------------------------ 模型(FlexiGenJob.lean 同义)

def cm1(K):
    return (K + (W32 - 1)) % W32


def cnext(K, v):
    return v + 1 if v < cm1(K) else 0


def zp(sub):
    """零点 CSR 的两个 int8(gen_subtraction_config 的逆:低 8 位 A 的,次 8 位 B 的)。"""
    return fv.sx(8, sub % 256), fv.sx(8, sub // 256 % 256)


def gen_sub(a, b):
    """snax-versacore-to-lib.c gen_subtraction_config(int8 a, int8 b)。"""
    return ((b & 0xFF) << 8) | (a & 0xFF)


def tree_lanes(mu, ku, nu, P, a, b):
    """一步的加法树在通道 0 … Mu·Nu − 1 上的值:flexigen_versacore.model_out(C = 0)就是 Lean 的 tree(加 0 不变)。"""
    return fv.model_out(mu, ku, nu, P, AW, BW, CW, DW, a, b, [0] * (mu * nu))


def model_job(cfg, j, acc):
    """一个作业(FlexiGenJob.lean 的 jrun / jstep / emits,每个输出通道一份):返回 (状态, D 列表, 作业之后的累加器)。
    K = 0:状态 hang(FlexiGen 的仿真 assert 在配置那一拍就停;综合出来的电路不送 D、不结束 —— bad_k0_hang)。"""
    mu, ku, nu, P = cfg
    lanes = mu * nu
    acc = list(acc)
    K, T, tnc, a, b, c = j["K"], j["T"], j["tnc"], j["a"], j["b"], j["c"]
    if K == 0:
        return "hang", [], acc
    cc, nc, d = 0, 0, []
    for i in range(K * T):
        tv = tree_lanes(mu, ku, nu, P, a[i], b[i])
        ext = cc == 0 and tnc == 1
        for l in range(lanes):
            other = fv.bits(DW, fv.bits(CW, c[nc][l])) if ext else acc[l]
            acc[l] = fv.bits(DW, fv.sx(DW, tv[l]) + fv.sx(DW, other))
        if ext:
            nc += 1
        if cc == cm1(K):
            d.append(list(acc))
        cc = cnext(K, cc)
    return "ok", d, acc


def ref_job(cfg, j, prev):
    """FlexiGen 自己的 golden 的意思(block_gemm_golden_model;take_in_new_c = 0 的作业接着上一个作业同一块的 D)。"""
    mu, ku, nu, P = cfg
    K, T, tnc = j["K"], j["T"], j["tnc"]
    za, zb = zp(j["sub"])
    d = []
    for t in range(T):
        row = []
        for m in range(mu):
            for n in range(nu):
                base = fv.sx(CW, j["c"][t][m * nu + n]) if tnc == 1 else                     (fv.sx(DW, prev[t][m * nu + n]) if prev is not None and t < len(prev) else 0)
                s = sum((fv.sx(AW, j["a"][t * K + u][m * ku + k]) - za) * (fv.sx(BW, j["b"][t * K + u][n * ku + k]) - zb)
                        for u in range(K) for k in range(ku))
                row.append(fv.bits(DW, base + s))
        d.append(row)
    return d


def model_session(cfg, jobs):
    """一个会话(同一块硬件上连续几个作业;累加器 RegInit 0,作业之间不清零)。hang 之后的作业不跑。"""
    acc, out = [0] * (cfg[0] * cfg[2]), []
    for j in jobs:
        st, d, acc = model_job(cfg, j, acc)
        out.append((st, d))
        if st != "ok":
            break
    return out


def ref_session(cfg, jobs):
    prev, out = None, []
    for j in jobs:
        prev = ref_job(cfg, j, prev)
        out.append(prev)
    return out


def runtime_flags(j, prev_clean=True):
    """驱动写 CSR 之前能做的检查(登记项 versacore:job 三项的文字);返回不成立的 id。"""
    za, zb = zp(j["sub"])
    bad = []
    if not j["K"] >= 1:
        bad.append("versacore.k_nonzero")
    if not (j["tnc"] == 1 or j["T"] <= 1):
        bad.append("versacore.c_reuse")
    if not (za == 0 and zb == 0):
        bad.append("versacore.zero_point")
    return bad


# ------------------------------------------------------------------ 抽样

def sample_cfg(rnd):
    while True:
        mu, ku, nu = rnd.choice(SHAPES)
        P = rnd.choice(P_VALS)
        if mu * ku * nu <= P:
            return mu, ku, nu, P


def sample_job(rnd, cfg, space, idx, prevT):
    mu, ku, nu, P = cfg
    K = rnd.randint(1, 8)
    if space == "typical":
        T = 1
        tnc = 1 if idx == 0 else rnd.choice([0, 1])
    else:
        tnc = 1 if idx == 0 else rnd.choice([0, 1])
        T = prevT if tnc == 0 else rnd.randint(1, 4)
    sub = gen_sub(rnd.randrange(-128, 128), rnd.randrange(-128, 128)) if space == "api" else 0
    a = [[rnd.randrange(256) for _ in range(mu * ku)] for _ in range(K * T)]
    b = [[rnd.randrange(256) for _ in range(nu * ku)] for _ in range(K * T)]
    c = [[rnd.randrange(W32) for _ in range(mu * nu)] for _ in range(T)] if tnc == 1 else []
    return dict(K=K, T=T, tnc=tnc, sub=sub, a=a, b=b, c=c)


def session(space, seed, n):
    rnd = random.Random("job-%s-%d" % (space, seed))
    cfg = sample_cfg(rnd)
    jobs, prevT = [], 1
    for i in range(n):
        j = sample_job(rnd, cfg, space, i, prevT)
        prevT = j["T"]
        jobs.append(j)
    return cfg, jobs


def directed():
    """定向反例 / 对照(和 FlexiGenJob.lean 的 bad_* 同一种情形,用 2×2×2 的阵列)。"""
    rnd = random.Random("job-directed")
    cfg = (2, 2, 2, 8)

    def j(K, T, tnc, sub=0):
        return dict(K=K, T=T, tnc=tnc, sub=sub, a=[[rnd.randrange(256) for _ in range(4)] for _ in range(K * T)],
                    b=[[rnd.randrange(256) for _ in range(4)] for _ in range(K * T)],
                    c=[[rnd.randrange(W32) for _ in range(4)] for _ in range(T)] if tnc == 1 else [])
    return {
        # snax-versacore-to-matmul 的两段(set_versacore_csr(1, K, N·M) 再 (0, K, N·M)),M·N = 2
        "cex_reuse": (cfg, [j(2, 2, 1), j(2, 2, 0)]),
        # 同样两段,M·N = 1(FlexiGen 自己测的情形):对
        "ctl_reuse_t1": (cfg, [j(2, 1, 1), j(2, 1, 0)]),
        # 零点 a = 3、b = −2(gen_subtraction_config 接受)
        "cex_zero_point": (cfg, [j(2, 2, 1, gen_sub(3, -2))]),
        # K = 0
        "cex_k0": (cfg, [j(0, 1, 1)]),
    }


ELAB = [  # (id, mu, nu, dw, S, dArr):D 的串行化
    ("dser_96_64", 3, 1, 32, 64, 128),     # Mu·Nu·Dw = 96 > S = 64,不整除:FlexiGen 拒绝,登记表拒绝(bad_d_serial)
    ("dser_64_64", 2, 1, 32, 64, 128),     # 正好一拍
    ("dser_128_64", 4, 1, 32, 64, 128),    # 两拍
    ("dser_32_64", 1, 1, 32, 64, 64),      # 不满一拍(因子取 1)
    ("dser_fit", 4, 2, 32, 64, 128),       # 256 位放不进 128 位的阵列口:FlexiGen 拒绝,登记表拒绝
]


def d_serial_env(mu, nu, dw, S, dArr):
    return {"mu": mu, "nu": nu, "d_w": dw, "s_cd": S, "d_arr": dArr}


def d_serial_ok(mu, nu, dw, S, dArr):
    import premise_check as pc
    p = [e for e in fv.REG["premises"] if e["id"] == "versacore.d_serial"][0]
    return pc.eval_pred(p["pred"], d_serial_env(mu, nu, dw, S, dArr))


def hexbeats(rows, w):
    if not rows:
        return "-"
    return ",".join("%x" % sum((v % (1 << w)) << (i * w) for i, v in enumerate(r)) for r in rows)


def session_line(sid, cfg, jobs):
    mu, ku, nu, P = cfg
    toks = ["SESSION", sid, str(mu), str(ku), str(nu), str(P)]
    for j in jobs:
        toks.append("%d:%d:%d:%d:%s:%s:%s" % (j["K"], j["T"], j["tnc"], j["sub"], hexbeats(j["a"], AW),
                                              hexbeats(j["b"], BW), hexbeats(j["c"], CW)))
    return " ".join(toks)


def jobs_file():
    out = ["# generated by formal/secondgen/flexigen_job.py jobs; do not edit"]
    for sid, mu, nu, dw, S, dArr in ELAB:
        out.append("ELAB %s %d %d %d %d %d" % (sid, mu, nu, dw, S, dArr))
    for sid, (cfg, jobs) in directed().items():
        out.append(session_line(sid, cfg, jobs))
    for space in SPACES:
        for seed in SIM_SEEDS:
            cfg, jobs = session(space, seed, SIM_BUDGET)
            out.append(session_line("%s-%d" % (space, seed), cfg, jobs))
    return out


# ------------------------------------------------------------------ 分析

def classify(cfg, jobs):
    """每个作业:违反了哪几项(runtime_flags),以及它的 D 按定理该不该对(自己和 tnc = 0 链上的前一个作业都不违反)。"""
    clean_prev, rows = True, []
    for j in jobs:
        bad = runtime_flags(j)
        clean = not bad and (j["tnc"] == 1 or clean_prev)
        rows.append((bad, clean))
        clean_prev = clean
    return rows


def first_detect(cfg, jobs, n):
    """前 n 个作业里第一个 D 和参考不同(或不结束)的作业序号(1 起),没有就 None。逐个作业算,发现就停。"""
    acc, prev = [0] * (cfg[0] * cfg[2]), None
    for i, j in enumerate(jobs[:n]):
        st, d, acc = model_job(cfg, j, acc)
        prev = ref_job(cfg, j, prev)
        if st != "ok" or d != prev:
            return i + 1
    return None


def monte_carlo(space, seeds=MC_SEEDS, budget=MC_BUDGET):
    det, which = [], {}
    for s in range(seeds):
        cfg, jobs = session(space, 100000 + s, budget)
        f = first_detect(cfg, jobs, budget)
        if f is not None:
            det.append(f)
            for p in runtime_flags(jobs[f - 1]) or ["(chain)"]:
                which[p] = which.get(p, 0) + 1
    res = {"seeds": seeds, "budget": budget, "detected": len(det), "detected_by_violation": dict(sorted(which.items()))}
    if det:
        res.update(mean=round(statistics.mean(det), 2), median=statistics.median(det), max=max(det),
                   within={str(k): round(sum(1 for x in det if x <= k) / seeds, 4) for k in (1, 3, 5, 10, 20)})
    return res


def assertion_counts():
    """FlexiGen 自己的检查对三项运行期前提:硬件(VersaCore.scala)、驱动(snax-versacore-to-lib.c)、forge、golden。"""
    return {
        "versacore.k_nonzero": {"hardware": "Chisel assert at config (simulation only; synthesised RTL accepts K = 0)",
                                "driver_lib": "none", "forge": "none (writes VC_ACCUM_BOUND = beats a tile)",
                                "golden": "n/a"},
        "versacore.c_reuse": {"hardware": "none", "driver_lib": "none (set_versacore_csr(0, K, N*M, ...) is used by "
                                                                  "snax-versacore-to-matmul phase 2)",
                              "forge": "avoids it: vc_init writes VC_TAKE_IN_NEW_C = 1 for every job",
                              "golden": "block_gemm_golden_model(C = D1): per-tile continuation; params.hjson M = N = 1"},
        "versacore.zero_point": {"hardware": "none (in_subtraction is never read)",
                                 "driver_lib": "none (gen_subtraction_config packs any int8 pair)",
                                 "forge": "never writes VC_SUBTRACTIONS (stays at its reset value 0)",
                                 "golden": "int: subtracts the zero points; fp8: assert subtraction == 0; datagen fixes 0"},
        "versacore.d_serial": {"hardware": "Chisel require at elaboration (VersaCore.scala)", "forge": "stricter: whole beats",
                               "golden": "n/a"},
    }


def static_part():
    return {
        "spaces": SPACES, "sim_seeds": len(SIM_SEEDS), "sim_budget": SIM_BUDGET,
        "flexigen_checks": assertion_counts(),
        "monte_carlo": {s: monte_carlo(s) for s in SPACES},
        "elab_expect": [{"id": sid, "registry_accepts": d_serial_ok(mu, nu, dw, S, dArr)} for sid, mu, nu, dw, S, dArr in ELAB],
    }


def unhex(h, w, lanes):
    v = int(h, 16)
    return [(v >> (i * w)) & ((1 << w) - 1) for i in range(lanes)]


def parse_logs(paths):
    rows, elab = {}, {}
    for p in paths:
        for line in open(p, encoding="utf-8", errors="replace"):
            if line.startswith("SGJOBELAB "):
                f = line.split()
                elab[f[1]] = (f[2], " ".join(f[3:]))
            if not line.startswith("SGJOB "):
                continue
            f = line.split()
            kv = dict(x.split("=", 1) for x in f[4:])
            rows.setdefault((f[1], f[2]), {})[int(f[3])] = kv
    return rows, elab


def all_sessions():
    s = {sid: v for sid, v in directed().items()}
    for space in SPACES:
        for seed in SIM_SEEDS:
            s["%s-%d" % (space, seed)] = session(space, seed, SIM_BUDGET)
    return s


def analyze(paths):
    rows, elab = parse_logs(paths)
    sess = all_sessions()
    out = {"generator": "formal/secondgen/flexigen_job.py analyze (logs of formal/secondgen/flexigen/SgJobTest.scala); do not edit",
           "static": static_part(), "backends": {}, "elab": {}, "directed": {}, "random": {}}
    for sid, mu, nu, dw, S, dArr in ELAB:
        got = elab.get(sid, ("missing", ""))
        out["elab"][sid] = {"flexigen": got[0], "message": got[1][:160], "registry_accepts": d_serial_ok(mu, nu, dw, S, dArr)}
    for (backend, sid), res in sorted(rows.items()):
        cfg, jobs = sess[sid]
        lanes = cfg[0] * cfg[2]
        model = model_session(cfg, jobs)
        ref = ref_session(cfg, jobs)
        cls = classify(cfg, jobs)
        b = out["backends"].setdefault(backend, {"jobs": 0, "model_equal": 0, "model_differs": [], "accepted_right": 0,
                                                 "accepted_wrong": 0, "rejected_wrong": 0, "rejected_right": 0})
        recs = []
        for ji in sorted(res):
            kv = res[ji]
            st = kv["status"]
            d = [] if kv["d"] == "-" else [unhex(h, DW, lanes) for h in kv["d"].split(",")]
            hw_ok = st == "ok"
            mst, md = model[ji] if ji < len(model) else ("missing", [])
            same = (st == mst and d == md) or (mst == "hang" and st.startswith("assert"))
            b["jobs"] += 1
            if same:
                b["model_equal"] += 1
            else:
                b["model_differs"].append([sid, ji])
            right = hw_ok and d == ref[ji]
            bad, clean = cls[ji]
            key = ("accepted_" if clean else "rejected_") + ("right" if right else "wrong")
            b[key] += 1
            recs.append({"job": ji, "K": jobs[ji]["K"], "T": jobs[ji]["T"], "tnc": jobs[ji]["tnc"],
                         "zero_points": list(zp(jobs[ji]["sub"])), "status": st, "violates": bad, "clean": clean,
                         "right": right, "d": d if sid in sess and not sid.split("-")[0] in SPACES else None,
                         "ref": ref[ji] if not sid.split("-")[0] in SPACES else None})
        if sid.split("-")[0] in SPACES:
            space = sid.split("-")[0]
            r = out["random"].setdefault(backend, {}).setdefault(space, {"sessions": 0, "first_detect": [], "never": 0})
            r["sessions"] += 1
            f = next((x["job"] + 1 for x in recs if not x["right"]), None)
            if f is None:
                r["never"] += 1
            else:
                r["first_detect"].append([f] + (recs[f - 1]["violates"] or ["(chain)"]))
        else:
            out["directed"].setdefault(backend, {})[sid] = {"cfg": list(cfg), "jobs": recs}
    for backend, sp in out["random"].items():
        for space, r in sp.items():
            fd = [x[0] for x in r["first_detect"]]
            if fd:
                r["mean"] = round(statistics.mean(fd), 2)
                r["max"] = max(fd)
    return out


def check():
    """不重跑 Monte Carlo(约 40 s):FlexiGen 检查表、展开期望(登记表对 ELAB 各例的判定)和入库的相同。"""
    want = json.load(open(os.path.join(HERE, "flexigen_job.json"), encoding="utf-8"))["static"]
    got = json.loads(json.dumps({"flexigen_checks": assertion_counts(),
                                 "elab_expect": [{"id": sid, "registry_accepts": d_serial_ok(mu, nu, dw, S, dArr)}
                                                 for sid, mu, nu, dw, S, dArr in ELAB]}))
    return all(got[k] == want[k] for k in got), got, want


def main(argv):
    try:
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    except (AttributeError, ValueError):
        pass
    if argv and argv[0] == "jobs":
        print("\n".join(jobs_file()))
    elif argv and argv[0] == "analyze":
        print(json.dumps(analyze(argv[1:]), ensure_ascii=False, indent=1))
    elif argv and argv[0] == "check":
        ok, got, want = check()
        print("OK" if ok else "DIFF")
        return 0 if ok else 1
    elif argv and argv[0] == "mc":
        print(json.dumps({s: monte_carlo(s, seeds=int(argv[1]) if len(argv) > 1 else 1000) for s in SPACES}, indent=1))
    else:
        print(__doc__)
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
