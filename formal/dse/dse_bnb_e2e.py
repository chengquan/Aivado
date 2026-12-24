#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""dse_bnb_e2e.py —— `--dse-mode bnb`(lake exe dsebnb)的端到端数据。docs/paper-data-2026-12-16/dse-bnb.md 的数都从这里来。

    python formal/dse/dse_bnb_e2e.py <工作目录> [--repeat N] [--out <json>]

做的事(全部在真的候选表上,候选表 = models/selection_cert.py 的 build,和缺省 DSE / generate 用的同一张):
  1. 6 个模型(resnet20 / vgg16 / resnet50 / vit_small / gpt2_small / qwen05b)冷启动:B&B 的选择 vs 缺省 DSE 的选择 vs 整张表穷举;
     `python aivado.py generate` 导出工程(不跑 Vivado),工程里 selection_certificate.json 的选择 vs B&B 的选择。
  2. 4 种更新(预算收紧到 0.9 倍、放宽到 1.1 倍、加一条静态规则、换 RTL 版本哈希),每种都带上一次的证书跑增量,记复用 / 重开的点数和时间。
  3. 冲突割:ViT-Small / DeiT-Small 加上已知时序不过的配置(models/dse_timing_failures.json)后的选择。
  4. 规模:每个模型在各块板子、更大的假想预算下真实的定义域大小;逐算子档位(--tiers per-op)的组合数(dsebnb 不搜它)。
  5. 故障注入:60 份改坏的真证书、10 份改坏的生成工程(RTL 参数头 / 构建宏)、12 份改坏的旧证书,每个检测器都真跑。
时间 = dsebnb 这个编出来的程序自己量的墙钟时间(搜索、检查、穷举各一段),不是 Lean 内核检查;机器是共享的,取中位数并给出范围。
"""
import json
import math
import os
import re
import shutil
import statistics
import subprocess
import sys
import tarfile
import io
import time

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(os.path.dirname(HERE))
sys.path.insert(0, os.path.join(ROOT, "models"))
sys.path.insert(0, os.path.join(ROOT, "scripts"))
import dse  # noqa: E402
import selection_cert as sc  # noqa: E402

MODELS = ["resnet20", "vgg16", "resnet50", "vit_small", "gpt2_small", "qwen05b"]
CUT_MODELS = ["vit_small", "deit_small"]
OUT_DEFAULT = os.path.join(ROOT, "docs", "paper-data-2026-12-16", "dse_bnb_e2e_results.json")


def load(name):
    return dse._load_spec(os.path.join(ROOT, "models", "nets", name + ".json"), "layer table", expect=None)


class budget:
    """临时换 dse 的预算(板子 / 倍数),出来时还原。"""

    def __init__(self, scale=None, board=None):
        self.scale, self.board = scale, board

    def __enter__(self):
        self.saved = (dse.BOARD, dse.ZCU102_LUT, dse.ZCU102_DSP, dse.ZCU102_BRAM_TILE)
        if self.board:
            dse.set_board(self.board)
        if self.scale:
            dse.ZCU102_LUT = int(dse.ZCU102_LUT * self.scale)
            dse.ZCU102_DSP = int(dse.ZCU102_DSP * self.scale)
            dse.ZCU102_BRAM_TILE = int(dse.ZCU102_BRAM_TILE * self.scale)

    def __exit__(self, *a):
        dse.BOARD, dse.ZCU102_LUT, dse.ZCU102_DSP, dse.ZCU102_BRAM_TILE = self.saved


def table(model, **kw):
    with budget(**kw):
        return sc.build(model)


def wfile(path, text):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w", encoding="utf-8", newline="\n") as f:
        f.write(text)


def rfile(path):
    with open(path, encoding="utf-8", newline="") as f:
        return f.read()


def P(path):
    return sc._posix(path)


def runs(argvs):
    res, why = sc.run_bnb_many(argvs)
    if res is None:
        raise SystemExit("dsebnb 没跑成:" + str(why))
    assert len(res) == len(argvs), (len(res), len(argvs))
    return res


def old_rtl_hash():
    """上一版 RTL:最后一次改 src/ 的提交之前的 src/,按 selection_cert.rtl_hash 同一个算法算。"""
    last = subprocess.run(["git", "log", "-1", "--format=%H", "--", "src"], cwd=ROOT, capture_output=True,
                          text=True).stdout.strip()
    data = subprocess.run(["git", "archive", "--format=tar", last + "^", "src"], cwd=ROOT, capture_output=True).stdout
    items = []
    with tarfile.open(fileobj=io.BytesIO(data)) as tf:
        for m in tf.getmembers():
            if m.isfile():
                body = tf.extractfile(m).read().replace(b"\r\n", b"\n")
                items.append("%s %s\n" % (sc._sha(body), m.name[len("src/"):]))
    return sc._sha("".join(sorted(items)).encode())[:16], last[:12]


def med(xs):
    xs = [int(x) for x in xs]
    return {"median": int(statistics.median(xs)), "min": min(xs), "max": max(xs), "n": len(xs)}


def fnv(s):
    h = 14695981039346656037
    for ch in s:
        h = ((h ^ ord(ch)) * 1099511628211) & 0xFFFFFFFFFFFFFFFF
    return "%016x" % h


def src(kind, **kw):
    kw["source"] = kind
    return kw


# ---------------------------------------------------------------------------------------------------------------
#   证书的解析 / 改写(故障注入用;格式见 formal/DseBnbMain.lean 的 certBody)

def parse_cert(text):
    lines = text.split("\n")
    head, tree, tail = [], [], []
    st = 0
    for l in lines:
        if st == 0 and (l.startswith("N ") or l.startswith("L ")):
            st = 1
        if st == 1 and l == "END":
            st = 2
        (head if st == 0 else tree if st == 1 else tail).append(l)
    return head, tree, tail


def nodes_of(tree):
    """前序的行 → [(行号, 种类, 数, 盒子)];种类 N / LB / LE / LI。"""
    out = []
    for i, l in enumerate(tree):
        w = l.split()
        if w[0] == "N":
            out.append((i, "N", [int(w[1]), int(w[2])], [int(x) for x in w[3:19]]))
        else:
            kind = "L" + w[1]
            nums = [int(x) for x in w[2:-16]]
            out.append((i, kind, nums, [int(x) for x in w[-16:]]))
    return out


def subtree_end(nd, i):
    """前序里以第 i 个结点为根的子树结束位置(不含)。"""
    need, j = 1, i
    while need:
        need += 1 if nd[j][1] == "N" else -1
        j += 1
    return j


def line_of(kind, nums, box):
    if kind == "N":
        return "N %d %d %s" % (nums[0], nums[1], " ".join(map(str, box)))
    return "L %s %s %s" % (kind[1], " ".join(map(str, nums)), " ".join(map(str, box)))


def in_box(box, xs):
    return all(box[2 * a] <= xs[a] < box[2 * a + 1] for a in range(8))


def cert_text(head, tree, tail):
    body = "\n".join(head + tree + [l for l in tail if not l.startswith("DIGEST")])
    return body


def with_digest(input_text, body_lines_text):
    """body(不含 DIGEST 行,末尾带换行)+ DIGEST(攻击者也能算:FNV 不是 MAC)。"""
    return body_lines_text + "DIGEST %s\n" % fnv(input_text + body_lines_text)


def unverified_check(cert, xrows):
    """没证明的结构检查(对照组):树结构(子盒子 = 父盒子在切点两边)、选择的点在表里且表说它在预算内、
    叶子上写的下界 / 目标值都不比选择的点小(相信叶子上写的数,不重算;不查根盒子盖住整个定义域,也不查每个点)。"""
    try:
        head, tree, _tail = parse_cert(cert)
        inc = next(l for l in head if l.startswith("INC ")).split()
        ri = int(inc[1])
        nd = nodes_of(tree)
    except Exception:            # noqa: BLE001
        return False
    if ri not in xrows or not xrows[ri]["budget_ok"]:
        return False
    v_inc = xrows[ri]["value"]

    def walk(i):
        _ln, kind, nums, box = nd[i]
        if kind != "N":
            if kind == "LB" and nums[0] * 100 < v_inc * 100:
                return None
            if kind == "LE" and nums[0] < v_inc:
                return None
            return i + 1
        ax, cut = nums
        if not (box[2 * ax] < cut < box[2 * ax + 1]):
            return None
        lb = list(box)
        lb[2 * ax + 1] = cut
        rb = list(box)
        rb[2 * ax] = cut
        j = i + 1
        if j >= len(nd) or nd[j][3] != lb:
            return None
        k = walk(j)
        if k is None or k >= len(nd) or nd[k][3] != rb:
            return None
        return walk(k)
    try:
        end = walk(0)
    except (IndexError, RecursionError):
        return False
    return end == len(nd)


def xrows_of(text):
    """X 行 → {序号: {value, budget_ok}}(列的次序见 selection_cert.build)。"""
    out = {}
    for l in text.splitlines():
        w = l.split()
        if w and w[0] == "X":
            out[int(w[1])] = {"value": int(w[12]), "budget_ok": w[14] == "1"}
    return out


def claim_a(text):
    for l in text.splitlines():
        if l.startswith("A "):
            return int(l.split()[1])
    return -1


# ---------------------------------------------------------------------------------------------------------------

def main(argv):
    try:
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    except (AttributeError, ValueError):
        pass
    args = [a for a in argv if not a.startswith("--")]
    if not args:
        print(__doc__)
        return 2
    work = os.path.abspath(args[0])
    rep = int(argv[argv.index("--repeat") + 1]) if "--repeat" in argv else 5
    out_json = argv[argv.index("--out") + 1] if "--out" in argv else OUT_DEFAULT
    os.makedirs(work, exist_ok=True)
    t_start = time.time()
    rtl_now = sc.rtl_hash()
    rtl_old, rtl_old_commit = old_rtl_hash()
    print("rtl now %s, previous %s (before commit %s)" % (rtl_now, rtl_old, rtl_old_commit), flush=True)
    R = {"meta": {"generated_by": "formal/dse/dse_bnb_e2e.py", "repeat": rep,
                  "timing_what": "wall-clock time measured inside the compiled Lean executable `lake exe dsebnb` "
                                 "(IO.monoNanosNow around search, proved checker, exhaustive enumeration); not Lean kernel "
                                 "checking; shared 28-core machine, median of the repeats with min/max",
                  "rtl_hash_now": src("computed", value=rtl_now, how="sha256 over src/ files (LF), first 16 hex"),
                  "rtl_hash_previous": src("computed", value=rtl_old, how="same hash over src/ at the parent of commit %s "
                                                                          "(the last commit that touched src/)" % rtl_old_commit)},
         "models": {}}

    # ---- 1. 表 ----
    models = {m: load(m) for m in MODELS + [c for c in CUT_MODELS if c not in MODELS]}
    tabs = {}
    cache = os.path.join(work, "tables.json")
    if "--reuse-tables" in argv and os.path.isfile(cache):      # 只为调试脚本;交付的数据不带这个开关
        tabs = {m: {k: tuple(v) for k, v in d.items()} for m, d in json.load(open(cache, encoding="utf-8")).items()}
    for m, model in models.items():
        if m in tabs:
            continue
        print("table", m, flush=True)
        base, sel = table(model)
        tabs[m] = {"base": (base, sel)}
        if m in MODELS:
            tabs[m]["tight"] = table(model, scale=0.9)
            tabs[m]["relax"] = table(model, scale=1.1)
    wfile(cache, json.dumps(tabs, ensure_ascii=False))
    rule = ("no_rd512", sc.bnb_box(rd_bits=512))
    inputs = {}
    for m in models:
        d = os.path.join(work, m)
        base = tabs[m]["base"][0]
        inputs[m] = {"base": os.path.join(d, "base.in")}
        wfile(inputs[m]["base"], sc.bnb_input(base, rtl_now))
        if m in MODELS:
            for k in ("tight", "relax"):
                inputs[m][k] = os.path.join(d, k + ".in")
                wfile(inputs[m][k], sc.bnb_input(tabs[m][k][0], rtl_now))
            inputs[m]["rule"] = os.path.join(d, "rule.in")
            wfile(inputs[m]["rule"], sc.bnb_input(base, rtl_now, rules=[rule]))
            inputs[m]["rtl"] = os.path.join(d, "rtl.in")
            wfile(inputs[m]["rtl"], sc.bnb_input(base, rtl_old))
        cuts = sc.failure_cuts(models[m])
        if cuts:
            inputs[m]["cut"] = os.path.join(d, "cut.in")
            wfile(inputs[m]["cut"], sc.bnb_input(base, rtl_now, cuts=cuts))
            tabs[m]["cuts"] = cuts

    # ---- 2. 冷启动(第一次带 --points 和 --out) ----
    cold_argv = []
    for m in models:
        cold_argv.append([P(inputs[m]["base"]), "--out", P(os.path.join(work, m, "base.cert")), "--points"])
    for _ in range(rep - 1):
        for m in MODELS:
            cold_argv.append([P(inputs[m]["base"])])
    print("cold runs", len(cold_argv), flush=True)
    cold = runs(cold_argv)
    points = {}
    for i, m in enumerate(models):
        txt, _p = cold[i]
        points[m] = {}
        for l in txt.splitlines():
            if l.startswith("P "):
                w = list(map(int, l.split()[1:]))
                points[m][w[0]] = {"legal": w[1] == 1, "value": w[2], "xs": w[3:11]}
    for m in models:
        base, sel = tabs[m]["base"]
        res = [p for (t, p) in [cold[i] for i, mm in enumerate(models) if mm == m]]
        res += [cold[len(models) + r * len(MODELS) + MODELS.index(m)][1] for r in range(rep - 1)] if m in MODELS else []
        p0 = res[0]
        pk, cd, ex, dom, hd = p0["pick"], p0["cold"], p0.get("exhaustive", {}), p0["domain_enum"], p0["dsebnb"]
        ch = sel["chosen"]
        legal_pts = sum(1 for v in points[m].values() if v["legal"])
        entry = {
            "objective": src("computed", value=hd["objective"]),
            "layers": src("computed", value=int(hd["layers"])),
            "space_points": src("computed", value=int(dom["points"]), how="DseCert.domainX enumerated by dsebnb; equals the X rows"),
            "table_rows": src("computed", value=int(hd["table_rows"])),
            "legal_points": src("computed", value=legal_pts, how="Inst.legal evaluated on every point (--points)"),
            "cost_checked": src("computed", value=hd["value_modeled"] == "true",
                                how="true = Lean recomputes every objective value (netCostRd); false = some values trusted from the table"),
            "trusted_points": src("computed", value=sum(1 for l in base.splitlines() if l.startswith("X ") and l.split()[7] == "1")
                                  if hd["value_modeled"] == "true" else int(dom["points"]),
                                  how="points whose objective value Lean takes from the table (MX tier rows; all rows when the "
                                      "objective is not modelled)"),
            "default_pick": src("computed", index=ch["index"], tout=ch["tout"], tin=ch["tin"], buf=ch["buf"],
                                read_path=ch["read_path"], value=ch["objective_value"], how="models/selection_cert.build (= dse.unified_best)"),
            "bnb_pick": src("measured_run", index=int(pk["idx"]), tout=int(pk["tout"]), tin=int(pk["tin"]), buf=int(pk["buf"]),
                            cand=int(pk["cand"]), tier=int(pk["tier"]), rd=pk["rd"], value=int(pk["value"])),
            "certificate_valid": src("measured_run", value=cd["valid"] == "true", how="DseBnb.check (proved) on the emitted certificate"),
            "exact_opt": src("measured_run", value=ex.get("exact_opt") == "true", how="pick == sel over the whole domain (exhaustive)"),
            "agrees_with_default": src("computed", value=int(pk["idx"]) == ch["index"]),
            "tree": src("measured_run", nodes=int(cd["nodes"]), leaves=int(cd["leaves"]), infeasible_leaves=int(cd["infeas_leaves"]),
                        bound_leaves=int(cd["bnd_leaves"]), exact_leaves=int(cd["exact_leaves"])),
            "layer_evals": src("measured_run", search=int(cd["search_evals"]), probe=int(cd["probe_evals"]),
                               check=int(cd["check_evals"]), exhaustive=int(ex.get("evals", 0)),
                               how="one layer eval = one layerBestRd call; trusted points cost 0"),
            "time_us": src("measured_run", search=med([r["cold"]["search_us"] for r in res]),
                           check=med([r["cold"]["check_us"] for r in res]),
                           cold_total=med([r["cold"]["cold_us"] for r in res]),
                           exhaustive=med([r["exhaustive"]["us"] for r in res if "exhaustive" in r]),
                           domain_enum=med([r["domain_enum"]["us"] for r in res])),
        }
        R["models"][m] = entry
        print(m, "pick", pk["idx"], "default", ch["index"], "valid", cd["valid"], "exact", ex.get("exact_opt"), flush=True)

    # ---- 3. 更新(带旧证书)+ 冲突割 ----
    upd_argv, upd_key = [], []
    for r in range(rep):
        for m in models:
            kinds = (["tight", "relax", "rule", "rtl"] if m in MODELS else []) + (["cut"] if "cut" in inputs[m] else [])
            for k in kinds:
                av = [P(inputs[m][k]), "--prior", P(inputs[m]["base"]), P(os.path.join(work, m, "base.cert"))]
                if r == 0:
                    av += ["--out", P(os.path.join(work, m, k + ".cert"))]
                upd_argv.append(av)
                upd_key.append((m, k))
    print("update runs", len(upd_argv), flush=True)
    upd = runs(upd_argv)
    for m in models:
        R["models"].setdefault(m, {})
        R["models"][m].setdefault("updates", {})
        for k in ("tight", "relax", "rule", "rtl", "cut"):
            rs = [p for (key, (_t, p)) in zip(upd_key, upd) if key == (m, k)]
            if not rs:
                continue
            p0 = rs[0]
            w, c, pk, ex = p0.get("warm", {}), p0["cold"], p0["pick"], p0.get("exhaustive", {})
            pr = p0["prior"]
            e = {"prior": src("measured_run", status=pr["_"][0], allow_reuse=pr["allow_reuse"] == "true",
                              rtl_changed=pr["rtl_changed"] == "true"),
                 "pick": src("measured_run", index=int(pk["idx"]), tout=int(pk["tout"]), tin=int(pk["tin"]), buf=int(pk["buf"]),
                             cand=int(pk["cand"]), tier=int(pk["tier"]), rd=pk["rd"], value=int(pk["value"])),
                 "valid": src("measured_run", cold=c["valid"] == "true", warm=w.get("valid") == "true",
                              warm_same_pick_as_cold=w.get("same_pick_as_cold") == "true"),
                 "exact_opt": src("measured_run", value=ex.get("exact_opt") == "true"),
                 "space_points": src("computed", value=int(p0["domain_enum"]["points"])),
                 "legal_points": src("measured_run", value=int(c["legal"])),
                 "reused": src("measured_run", value=int(w.get("reused", 0)),
                               how="points whose cost fact came from the prior certificate (checkW, reuseFact)"),
                 "reopened": src("measured_run", value=int(w.get("reopened", 0)),
                                 how="legal points in bound/exact leaves recomputed because no prior fact applied"),
                 "layer_evals": src("measured_run", cold_search=int(c["search_evals"]), cold_check=int(c["check_evals"]),
                                    warm_search=int(w.get("search_evals", 0)), warm_check=int(w.get("check_evals", 0))),
                 "time_us": src("measured_run", cold=med([r["cold"]["cold_us"] for r in rs]),
                                warm=med([r["warm"]["warm_us"] for r in rs if "warm" in r]),
                                exhaustive=med([r["exhaustive"]["us"] for r in rs if "exhaustive" in r]))}
            if k in ("tight", "relax"):
                e["default_pick_index"] = src("computed", value=tabs[m][k][1]["chosen"]["index"] if tabs[m][k][1]["chosen"] else None)
                e["agrees_with_default"] = src("computed", value=e["default_pick_index"]["value"] == int(pk["idx"]))
            if k == "cut":
                e["cuts"] = src("computed", value=[n for n, _b in tabs[m]["cuts"]])
                e["cut_removed_legal_points"] = src("measured_run", value=int(R["models"][m].get("legal_points", {}).get("value", 0))
                                                    - int(c["legal"]) if "legal_points" in R["models"][m] else None)
            R["models"][m]["updates"][k] = e
            print(m, k, "pick", pk["idx"], "reused", w.get("reused"), "reopened", w.get("reopened"), flush=True)
    # 增量前先用证明过的检查器重查旧证书(--verify-prior)要多少时间:预算收紧那一种,每个模型跑 rep 次
    vp_argv = [[P(inputs[m]["tight"]), "--prior", P(inputs[m]["base"]), P(os.path.join(work, m, "base.cert")), "--verify-prior",
                "--no-exhaustive"] for _ in range(rep) for m in MODELS]
    vp = runs(vp_argv)
    for m in MODELS:
        rs = [p for av, (_t, p) in zip(vp_argv, vp) if av[0] == P(inputs[m]["tight"])]
        R["models"][m]["updates"]["tight"]["prior_verify_us"] = src(
            "measured_run", value=med([r["prior_verify"]["us"] for r in rs]),
            valid=all(r["prior_verify"]["valid"] == "true" for r in rs),
            how="--verify-prior: DseBnb.check re-run on the prior certificate before reuse (not included in warm time)")
    # 冲突割之后的选择 vs 不用 MX 的最好点(FP16)
    for m in CUT_MODELS:
        pts = points[m]
        xr = {}
        for l in tabs[m]["base"][0].splitlines():
            w = l.split()
            if w and w[0] == "X":
                xr[int(w[1])] = w
        fp = [(v["value"], i) for i, v in pts.items() if v["legal"] and xr[i][7] == "0"]
        if fp:
            v, i = min(fp)
            R["models"][m]["best_non_mx_point"] = src("computed", index=i, value=v, tout=int(xr[i][2]), tin=int(xr[i][3]),
                                                      how="smallest objective among legal points with no MX tier (Inst.value)")

    # ---- 4. generate ----
    gen = {}
    for m in MODELS:
        dest = os.path.join(work, "gen", m)
        if os.path.isdir(dest):
            shutil.rmtree(dest)
        r = subprocess.run([sys.executable, os.path.join(ROOT, "aivado.py"), "generate", m, dest], cwd=ROOT,
                           capture_output=True, text=True, encoding="utf-8", errors="replace")
        ok = r.returncode == 0 and os.path.isfile(os.path.join(dest, "selection_certificate.json"))
        g = {"returncode": r.returncode}
        if ok:
            scj = json.load(open(os.path.join(dest, "selection_certificate.json"), encoding="utf-8"))
            g["chosen_index"] = scj["chosen"]["index"]
            g["build"] = scj["build"]
            g["agrees_with_bnb"] = scj["chosen"]["index"] == R["models"][m]["bnb_pick"]["index"]
        gen[m] = g
        R["models"][m]["generate"] = src("measured_run", **g)
        print("generate", m, g.get("chosen_index"), g.get("agrees_with_bnb"), flush=True)

    # ---- 5. 规模 ----
    scal = {}
    sc_argv, sc_key = [], []
    for m in MODELS:
        for lab, kw in (("zcu102", {}), ("genesys2", {"board": "genesys2"}), ("zcu102_x2", {"scale": 2.0}),
                        ("zcu102_x4", {"scale": 4.0})):
            if lab == "zcu102":
                p = inputs[m]["base"]
            else:
                p = os.path.join(work, m, "scale_%s.in" % lab)
                if not ("--reuse-tables" in argv and os.path.isfile(p)):
                    wfile(p, sc.bnb_input(table(models[m], **kw)[0], rtl_now))
            sc_argv.append([P(p)])
            sc_key.append((m, lab))
    print("scaling runs", len(sc_argv), flush=True)
    for (m, lab), (_t, p) in zip(sc_key, runs(sc_argv)):
        c = p["cold"]
        scal.setdefault(m, {})[lab] = src(
            "measured_run", space_points=int(p["domain_enum"]["points"]), legal=int(c["legal"]),
            search_evals=int(c["search_evals"]), check_evals=int(c["check_evals"]),
            exhaustive_evals=int(p.get("exhaustive", {}).get("evals", 0)),
            exact_opt=p.get("exhaustive", {}).get("exact_opt") == "true", valid=c["valid"] == "true",
            cold_us=int(c["cold_us"]), exhaustive_us=int(p.get("exhaustive", {}).get("us", 0)),
            budget=("ZCU102 (calibrated)" if lab == "zcu102" else
                    "Genesys2 budget, cost model calibrated on ZCU102 only" if lab == "genesys2" else
                    "hypothetical %s x ZCU102 LUT/DSP/BRAM; cost model calibrated on ZCU102 only" % lab[-1]))
    for m in MODELS:
        try:
            pr = dse.perop_search(models[m])
            scal[m]["per_op_tiers"] = src("computed", combos=len(pr["recs"]) if pr else 0,
                                          note="dse.perop_search joint per-operator tier space (--tiers per-op); "
                                               "not searched or certified by dsebnb (no Lean model of it)")
        except Exception as e:   # noqa: BLE001
            scal[m]["per_op_tiers"] = src("computed", combos=None, note="perop_search failed: %s" % e)
    R["scaling"] = scal

    # ---- 6. 故障注入:证书 ----
    faults = []
    fdir = os.path.join(work, "faults")
    os.makedirs(fdir, exist_ok=True)
    for m in MODELS:
        base = tabs[m]["base"][0]
        cert = rfile(os.path.join(work, m, "base.cert"))
        head, tree, tail = parse_cert(cert)
        nd = nodes_of(tree)
        pts = points[m]
        ri = R["models"][m]["bnb_pick"]["index"]
        ex_idx = ri
        legal_sorted = sorted((v["value"], i) for i, v in pts.items() if v["legal"])
        runner = next((i for v, i in legal_sorted if i != ri), None)

        def leaf_of(xs):
            for (ln, kind, nums, box) in nd:
                if kind != "N" and in_box(box, xs):
                    return ln
            return None

        def legal_in(box):
            return [i for i, v in pts.items() if v["legal"] and in_box(box, v["xs"])]

        def emit(kind, t2, h2=None, what="", wrong_pick=False):
            body = cert_text(h2 or head, t2, tail)
            path = os.path.join(fdir, "%s_%s.cert" % (m, kind))
            wfile(path, body + "\n" if not body.endswith("\n") else body)
            faults.append({"model": m, "kind": kind, "path": path, "what": what, "wrong_pick": wrong_pick,
                           "input": inputs[m]["base"]})

        internal = [x for x in nd if x[1] == "N"]
        leaves_b = [x for x in nd if x[1] == "LB" and legal_in(x[3])]
        leaves_e = [x for x in nd if x[1] == "LE"]
        inc_leaf = leaf_of(pts[ri]["xs"])
        # 1 丢一枝:某个内部结点换成它的左子树(右半边的点没有叶子)
        tgt = next((x for x in internal[1:] if legal_in(x[3])), internal[0] if internal else None)
        if tgt:
            i = nd.index(tgt)
            jl = i + 1
            jr = subtree_end(nd, jl)
            t2 = tree[:i] + tree[jl:jr] + tree[subtree_end(nd, i):]
            emit("drop_branch", t2, what="internal node at line %d replaced by its left subtree" % i)
        # 2 缩叶子:选择点所在叶子在一根轴上缩掉选择点
        ln, kind, nums, box = nd[inc_leaf]
        b2 = list(box)
        xs = pts[ri]["xs"]
        ax = next((a for a in range(8) if box[2 * a] < xs[a]), None)
        if ax is not None:
            b2[2 * ax + 1] = xs[ax]
        else:
            ax = 0
            b2[0] = xs[0] + 1
        emit("shrink_leaf", tree[:ln] + [line_of(kind, nums, b2)] + tree[ln + 1:],
             what="leaf holding the pick shrunk on axis %d so the pick is outside it" % ax)
        # 3 移叶子:某个有合法点的叶子在一根轴上整体平移 1
        tl = (leaves_b or leaves_e)[0]
        b3 = list(tl[3])
        a3 = next(a for a in range(8) if b3[2 * a + 1] - b3[2 * a] >= 1)
        b3[2 * a3] += 1
        b3[2 * a3 + 1] += 1
        emit("shift_box", tree[:tl[0]] + [line_of(tl[1], tl[2], b3)] + tree[tl[0] + 1:],
             what="leaf box shifted by +1 on axis %d" % a3)
        # 4 下界写错:有合法点的界叶子(没有就取选择点的叶子改成界叶子),下界 = 盒子里合法点的最大目标值 + 1(必然超过真部分和)
        if leaves_b:
            tl = leaves_b[0]
            vmax = max(pts[i]["value"] for i in legal_in(tl[3]))
            emit("wrong_bound", tree[:tl[0]] + [line_of("LB", [vmax + 1, tl[2][1]], tl[3])] + tree[tl[0] + 1:],
                 what="bound leaf lb set above the true cost of its legal points")
        else:
            tl = nd[inc_leaf]
            vmax = max(pts[i]["value"] for i in legal_in(tl[3]))
            emit("wrong_bound", tree[:tl[0]] + [line_of("LB", [vmax + 1, 1], tl[3])] + tree[tl[0] + 1:],
                 what="exact leaf of the pick replaced by a bound leaf with lb above its true cost")
        # 5 旧的选择:INC 换成第二好的合法点(选择本身错了)
        if runner is not None:
            h2 = [("INC %d %s" % (runner, l.split()[2]) if l.startswith("INC ") else l) for l in head]
            emit("stale_incumbent", tree, h2, what="INC replaced by the runner-up legal point %d" % runner, wrong_pick=True)
            # 6 旧的选择 + 伪造的界:再把真最优点的叶子改成界叶子,下界 = 第二好的值 + 1(专门骗结构检查)
            vr = pts[runner]["value"]
            tl = nd[inc_leaf]
            emit("stale_incumbent_forged_bound", tree[:tl[0]] + [line_of("LB", [vr * 2 + 1, 1], tl[3])] + tree[tl[0] + 1:], h2,
                 what="INC = runner-up %d and the true optimum's leaf rewritten as a bound leaf with a forged lb" % runner,
                 wrong_pick=True)
        # 7 乱用冲突割:有合法点的叶子改成「冲突割排除」(输入里没有这条割)
        tl = (leaves_b or [x for x in leaves_e if x[0] != inc_leaf] or leaves_e)[0]
        emit("invalid_cut", tree[:tl[0]] + [line_of("LI", [4], tl[3])] + tree[tl[0] + 1:],
             what="leaf with legal points relabelled infeasible by a conflict cut that is not in the input")
        # 8 叶子的值写错:选择点那片精确叶子 v - 1
        tl = nd[inc_leaf]
        if tl[1] == "LE":
            emit("wrong_leaf_value", tree[:tl[0]] + [line_of("LE", [tl[2][0] - 1], tl[3])] + tree[tl[0] + 1:],
                 what="exact leaf value of the pick decreased by 1")
        # 9 根盒子没盖住:根盒子 Tout 轴的上界改成最大 Tout(最大 Tout 的点出了根盒子;子树不动)
        rl = nd[0]
        b9 = list(rl[3])
        tmax = max(v["xs"][0] for v in pts.values())
        b9[1] = tmax
        emit("missing_root_coverage", [line_of(rl[1], rl[2], b9)] + tree[1:],
             what="root box upper bound on Tout lowered to %d" % tmax)
        # 10 子树换位:根的左右子树对调
        if rl[1] == "N":
            jl = 1
            jr = subtree_end(nd, jl)
            emit("swapped_children", [tree[0]] + tree[jr:] + tree[jl:jr], what="root's left and right subtrees swapped")
        else:
            emit("swapped_children", tree, what="(single-leaf tree: no children to swap)")
    print("cert faults", len(faults), flush=True)
    chk = runs([[P(f["input"]), "--check-only", P(f["path"])] for f in faults])
    det = {"proved_checker": 0, "unverified_structure": 0, "estimator_only": 0, "no_check": 0}
    det_wrong = dict((k, 0) for k in det)
    rows = []
    for f, (_t, p) in zip(faults, chk):
        base = tabs[f["model"]]["base"][0]
        cert = rfile(f["path"])
        v = {"proved_checker": p.get("VERDICT", {}).get("verdict") != "ACCEPT",
             "unverified_structure": not unverified_check(cert, xrows_of(base)),
             "estimator_only": int(next(l for l in cert.split("\n") if l.startswith("INC ")).split()[1]) != claim_a(base),
             "no_check": False}
        for k in det:
            det[k] += v[k]
            if f["wrong_pick"]:
                det_wrong[k] += v[k]
        rows.append({"model": f["model"], "kind": f["kind"], "what": f["what"], "wrong_pick": f["wrong_pick"],
                     "detected": v})
    by_kind = {}
    for r in rows:
        e = by_kind.setdefault(r["kind"], dict([("n", 0)] + [(k, 0) for k in det]))
        e["n"] += 1
        for k in det:
            e[k] += r["detected"][k]
    R["faults_certificates"] = src("measured_run", n=len(faults), n_wrong_pick=sum(f["wrong_pick"] for f in faults),
                                   detected=det, detected_wrong_pick=det_wrong, by_kind=by_kind, cases=rows,
                                   detectors={"proved_checker": "lake exe dsebnb --check-only (DseBnb.check, check_sound)",
                                              "unverified_structure": "dse_bnb_e2e.unverified_check: tree structure + "
                                              "incumbent in budget + numbers written in leaves not below the incumbent "
                                              "(trusts the numbers, no root coverage, no per-point check)",
                                              "estimator_only": "certificate INC == the Python estimator's pick (table A row)",
                                              "no_check": "accept everything"})
    print("cert fault detection", det, det_wrong, flush=True)

    # ---- 7. 故障注入:旧证书(增量用的) ----
    pf = []
    for m in MODELS:
        cert = rfile(os.path.join(work, m, "base.cert"))
        in_text = rfile(inputs[m]["base"])
        head, tree, tail = parse_cert(cert)
        nd = nodes_of(tree)
        ri = R["models"][m]["bnb_pick"]["index"]
        pts = points[m]
        # 把选择点以外的一片精确叶子(或界叶子)的值改小:如果被当成事实复用,增量会被骗
        cand = [x for x in nd if x[1] == "LE" and not in_box(x[3], pts[ri]["xs"])] or [x for x in nd if x[1] == "LB"]
        if not cand:
            cand = [x for x in nd if x[1] == "LE"]
        tl = cand[0]
        t2 = tree[:tl[0]] + [line_of("LE", [1], tl[3])] + tree[tl[0] + 1:]
        body = cert_text(head, t2, tail)
        body = body if body.endswith("\n") else body + "\n"
        keep = body + next(l for l in tail if l.startswith("DIGEST")) + "\n"
        forged = with_digest(in_text, body)
        for lab, txt in (("digest_kept", keep), ("digest_recomputed", forged)):
            path = os.path.join(fdir, "%s_prior_%s.cert" % (m, lab))
            wfile(path, txt)
            pf.append((m, lab, path))
    pargv = []
    for (m, lab, path) in pf:
        pargv.append([P(inputs[m]["tight"]), "--prior", P(inputs[m]["base"]), P(path)])
        pargv.append([P(inputs[m]["tight"]), "--prior", P(inputs[m]["base"]), P(path), "--verify-prior"])
    pres = runs(pargv)
    prow = []
    for j, (m, lab, path) in enumerate(pf):
        a, b = pres[2 * j][1], pres[2 * j + 1][1]
        prow.append({"model": m, "tamper": lab,
                     "without_verify_prior": {"prior": a["prior"]["_"][0], "warm_valid": a.get("warm", {}).get("valid") == "true",
                                              "final_pick_exact_opt": a.get("exhaustive", {}).get("exact_opt") == "true",
                                              "verdict": a["VERDICT"]["verdict"]},
                     "with_verify_prior": {"prior": b["prior"]["_"][0], "warm_valid": b.get("warm", {}).get("valid") == "true",
                                           "final_pick_exact_opt": b.get("exhaustive", {}).get("exact_opt") == "true",
                                           "verdict": b["VERDICT"]["verdict"]}})
    R["faults_prior_certificates"] = src("measured_run", n=len(pf), cases=prow,
                                         note="digest = FNV-64 over input + body, an integrity tag not a MAC; warm_sound "
                                              "assumes the prior certificate passed DseBnb.check, which --verify-prior re-runs")

    # ---- 8. 故障注入:生成工程里的 RTL 参数头 / 构建宏 ----
    import check_contracts
    hdr = []
    tdir = os.path.join(work, "tamper")
    if os.path.isdir(tdir):
        shutil.rmtree(tdir)

    def tcl_path(p):
        return os.path.join(p, "fpga", "zcu102", "scripts", "build_stage2.tcl")

    def defines_of(p):
        return re.findall(r"-verilog_define\s+(\S+)", rfile(tcl_path(p)))

    def param_files(p):
        out = {}
        for rel in ("rtl/defines/TOP_defines.vh", "rtl/defines/acc_tier_flags.vh", "rtl/defines/acc_rd512.vh",
                    "rtl/op_convint8/core/CONV_defines.vh"):
            fp = os.path.join(p, rel)
            if os.path.isfile(fp):
                out[rel] = sc._sha(open(fp, "rb").read())
        return out

    def regen_diff(p, pristine):
        """重新生成对照:构建宏的集合 + 参数头文件的哈希 == 同一层表新生成的工程。"""
        return set(defines_of(p)) != set(defines_of(pristine)) or param_files(p) != param_files(pristine)

    def pick_vs_header(p, m):
        """B&B 认证过的选择 → 工程的阵列宏:TOUT_T<tout> 有且只有一个、等于选择的 Tout;有 TIN_T 宏时等于选择的 Tin;
        卷积权重 512 位读口的宏(ACC_CONV_WT_RD512)在、不在和选择的生成配置(selection_cert.build 的 build.read_path)一致。"""
        d = defines_of(p)
        b = R["models"][m]["bnb_pick"]
        bad = [x for x in d if re.fullmatch(r"TOUT_T\d+", x)] != ["TOUT_T%d" % b["tout"]]
        tins = [x for x in d if re.fullmatch(r"TIN_T\d+", x)]
        bad = bad or (bool(tins) and tins != ["TIN_T%d" % b["tin"]])
        keys = json.loads(rfile(os.path.join(p, "assurance_contract.json")))["inputs"]["keys"]
        want512 = "convint8" in keys and tabs[m]["base"][1]["build"]["read_path"]["conv_bits"] == 512
        return bad or (("ACC_CONV_WT_RD512" in d) != want512)

    def sub_tcl(p, a, b):
        t = rfile(tcl_path(p))
        assert a in t, (p, a)
        wfile(tcl_path(p), t.replace(a, b, 1))

    def sub_file(p, rel, a, b):
        fp = os.path.join(p, rel)
        t = rfile(fp)
        assert a in t, (fp, a)
        wfile(fp, t.replace(a, b, 1))

    def first_define(p, pat):
        return next(x for x in defines_of(p) if re.fullmatch(pat, x))

    tampers = [
        ("resnet20", "tout_define", lambda p: sub_tcl(p, "-verilog_define TOUT_T32", "-verilog_define TOUT_T16")),
        ("resnet20", "tin_define", lambda p: sub_tcl(p, "-verilog_define TIN_T32", "-verilog_define TIN_T16")),
        ("resnet20", "drop_rd512_define", lambda p: sub_tcl(p, "    -verilog_define ACC_CONV_WT_RD512 \\\n", "")),
        ("resnet20", "extra_tout_define", lambda p: sub_tcl(p, "-verilog_define TOUT_T32 \\\n",
                                                             "-verilog_define TOUT_T32 \\\n    -verilog_define TOUT_T16 \\\n")),
        ("vgg16", "wt_buf_define", lambda p: sub_tcl(p, first_define(p, r"WT_BUF_LOG2_OVR=\d+"),
                                                     "WT_BUF_LOG2_OVR=%d" % (int(first_define(p, r"WT_BUF_LOG2_OVR=\d+").split("=")[1]) - 1))),
        ("vgg16", "rd512_header", lambda p: sub_file(p, "rtl/defines/acc_rd512.vh", "`define CONV_WT_RD_DW 512", "`define CONV_WT_RD_DW 256")),
        ("resnet50", "tier_flags_header", lambda p: sub_file(p, "rtl/defines/acc_tier_flags.vh", "`define MATRIX_TOUT_T32", "`define MATRIX_TOUT_T16")),
        ("resnet50", "conv_defines_header", lambda p: sub_file(p, "rtl/op_convint8/core/CONV_defines.vh", "`define ACC_SRAM_AW 20", "`define ACC_SRAM_AW 19")),
        ("vit_small", "tout_define", lambda p: sub_tcl(p, "-verilog_define %s" % first_define(p, r"TOUT_T\d+"), "-verilog_define TOUT_T8")),
        ("gpt2_small", "top_defines_header", lambda p: sub_file(p, "rtl/defines/TOP_defines.vh", "`define AXI_BURST_LEN", "`define AXI_BURST_LEN_X")),
    ]
    for (m, lab, fn) in tampers:
        pristine = os.path.join(work, "gen", m)
        p = os.path.join(tdir, "%s_%s" % (m, lab))
        shutil.copytree(pristine, p)
        err = None
        try:
            fn(p)
        except AssertionError as e:
            err = "tamper target not found: %s" % (e,)
        v = {"check_contracts_verify": bool(check_contracts.verify(p)),
             "regenerate_and_diff": regen_diff(p, pristine),
             "bnb_pick_vs_header": pick_vs_header(p, m),
             "no_check": False}
        base_ok = {"check_contracts_verify_pristine": not check_contracts.verify(pristine)}
        hdr.append({"model": m, "tamper": lab, "error": err, "detected": v, **base_ok})
        print("tamper", m, lab, err, v, flush=True)
    hd = dict((k, sum(1 for h in hdr if h["detected"][k])) for k in ("check_contracts_verify", "regenerate_and_diff",
                                                                     "bnb_pick_vs_header", "no_check"))
    R["faults_rtl_headers"] = src("measured_run", n=len(hdr), detected=hd, cases=hdr,
                                  detectors={"check_contracts_verify": "scripts/check_contracts.verify (contract defines in "
                                             "build_stage2.tcl, contract recomputed byte for byte)",
                                             "regenerate_and_diff": "regenerate the same layer table and compare the "
                                             "-verilog_define set and the sha256 of the parameter headers",
                                             "bnb_pick_vs_header": "TOUT_T/TIN_T defines and the 512-bit conv read define "
                                             "against the B&B-certified pick",
                                             "no_check": "accept everything"})
    R["meta"]["wall_s"] = src("measured_run", value=round(time.time() - t_start, 1))
    wfile(out_json, json.dumps(R, ensure_ascii=False, indent=1) + "\n")
    print("wrote", out_json)
    return 0


if __name__ == "__main__":
    import os as _os, sys as _sys
    _sys.path.insert(0, _os.path.join(_os.path.dirname(_os.path.dirname(_os.path.dirname(_os.path.abspath(__file__)))), "scripts"))
    import aivado_io
    aivado_io.usage_if_help(__doc__, __file__)   # -h / --help:只印用法,不开跑
    sys.exit(main(sys.argv[1:]))
