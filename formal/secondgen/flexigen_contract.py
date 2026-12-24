#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""flexigen_contract.py —— FlexiGen VersaCore 每份集群配置一份「保证合同」(改进清单第 73 条,外部审稿 v1222 M4)。

和 Aivado 的 models/assurance_contract.py 同一种分类,只读 Lean 印出来的三份 JSON(flexigen_premises / _premise_cover /
_premise_sound)和 flexigen_shipped.json(每个(数据类型组, 空间形状)的环境,flexigen_versacore.py --shipped 取的):
  proven_static        生成期的登记项(作用域 versacore:shape,有谓词):对这份配置的每个形状求值为真;
                       对应 Admissible.* 定理(内核检查)在 RegistryOK 加列出的剩余假设下推出被保护定理的结论
  runtime_obligations  作业的登记项(作用域 versacore:job,没有静态谓词):在 Admissible.job_correct 里是 entry 类的
                       剩余假设,**合同把它们交给驱动**:每一条给出 Lean 里的假设、文字、FlexiGen 里有没有保证人、
                       保证人的种类(fsm = 只在仿真里 assert / firmware = 某个软件流程避开了它 / 没有)
  assumed              剩余的 scope / quant 假设(定义域)和信任边界
保证人种类 → 类,同 assurance_contract.KIND_CLASS:fsm_monitor / firmware → tested_only,没有保证人 → assumed。

    python formal/secondgen/flexigen_contract.py            # 印 formal/secondgen/flexigen_contract.json 的内容
    python formal/secondgen/flexigen_contract.py --md <cfg> # 一份配置给人看的
"""
import json
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import flexigen_versacore as fv  # noqa: E402

KIND_CLASS = {"fsm_monitor": "tested_only", "firmware": "tested_only", "start_check": "enforced_runtime",
              "runtime": "reported_only"}


def load(name):
    with open(os.path.join(HERE, name), encoding="utf-8") as f:
        return json.load(f)


def obligations():
    """作业层的义务:被保护定理里 entry 类的假设,按登记项分组。"""
    reg = {p["id"]: p for p in load("flexigen_premises.json")["premises"]}
    cov = load("flexigen_premise_cover.json")
    adm = {t["theorem"]: t["admissible"] for t in load("flexigen_premise_sound.json")["theorems"]}
    out = []
    for t in cov["theorems"]:
        for h in t["hyps"]:
            if h["class"] != "entry":
                continue
            p = reg[h["ref"]]
            kinds = [g["kind"] for g in p["guards"]]
            cls = next((KIND_CLASS[k] for k in kinds if k in KIND_CLASS), "assumed")
            out.append({"id": p["id"], "theorem": t["name"], "admissible": adm.get(t["name"]),
                        "lean_hypothesis": "%s : %s" % (h["name"], h["type"]), "en": p["en"], "zh": p["zh"],
                        "guards": [{"kind": g["kind"], "ref": g["ref"]} for g in p["guards"]], "class": cls,
                        "breaks": p.get("breaks", []), "gap": p.get("gap", "")})
    return out


def contract(cfg_name, rows):
    reg = load("flexigen_premises.json")["premises"]
    cov = load("flexigen_premise_cover.json")
    sound = load("flexigen_premise_sound.json")
    adm = {t["theorem"]: t for t in sound["theorems"]}
    lemmas = {e["id"]: [l["name"] for l in e["lemmas"]] for e in cov["entries"]}
    static = []
    for p in reg:
        if p["pred"] is None:
            continue
        where = [r for r in rows if r["types"][0] == "SInt"]
        fails = [r["shape"] for r in where
                 if p["id"] in fv.check(fv.env_of(*r["shape"], r["p"], r["c_w"], r["d_w"], r["s_cd"], r["d_arr"]))]
        static.append({"id": p["id"], "predicate": p.get("pred_text"), "holds": not fails, "fails_at": fails,
                       "checked_at": [[r["group"]] + r["shape"] for r in where], "theorems": p["theorems"],
                       "connection_lemmas": lemmas.get(p["id"], []),
                       "admissible": [adm[t]["admissible"] for t in p["theorems"] if t in adm],
                       "guards": [{"kind": g["kind"], "ref": g["ref"]} for g in p["guards"]]})
    resid = []
    for t in sound["theorems"]:
        for r in t["residuals"]:
            if r["class"] in ("scope", "quant"):
                resid.append({"theorem": t["theorem"], "class": r["class"], "type": r["type"], "why": r["why"]})
    floats = sorted({r["group"] for r in rows if r["types"][0] != "SInt"})
    return {"cfg": cfg_name,
            "design": {"groups": sorted({r["group"] for r in rows}), "shapes": [[r["group"]] + r["shape"] for r in rows],
                       "float_groups_outside_model": floats},
            "proven_static": static,
            "runtime_obligations": obligations(),
            "assumed": {"domain": resid,
                        "trust_boundary": [{"id": "trust:" + t["id"], "en": t["en"]} for t in cov["trust_boundary"]]},
            "summary": {"proven_static": sum(1 for s in static if s["holds"]),
                        "runtime_obligations": len(obligations()),
                        "runtime_obligations_by_class": _count([o["class"] for o in obligations()]),
                        "assumed_domain": len(resid), "trust_boundary": len(cov["trust_boundary"])}}


def _count(xs):
    out = {}
    for x in xs:
        out[x] = out.get(x, 0) + 1
    return dict(sorted(out.items()))


def all_contracts():
    rows = load("flexigen_shipped.json")
    by = {}
    for r in rows:
        by.setdefault(r["cfg"], []).append(r)
    return {"generator": "formal/secondgen/flexigen_contract.py from flexigen_premises / _premise_cover / _premise_sound "
                         "(printed by Lean) + flexigen_shipped.json; do not edit",
            "registry": {k: v for k, v in load("flexigen_premise_cover.json")["summary"].items()
                         if k in ("entries", "theorems", "hypotheses", "by_class")},
            "residuals": load("flexigen_premise_sound.json")["summary"],
            "contracts": [contract(c, rs) for c, rs in sorted(by.items())]}


def markdown(c):
    out = ["# FlexiGen VersaCore assurance contract: %s" % c["cfg"], "",
           "## Proven at generation time (registry predicates evaluated on every integer shape)", ""]
    for s in c["proven_static"]:
        out.append("- %s: %s on %d shapes; theorems %s; guards %s" % (
            s["id"], "holds" if s["holds"] else "FAILS at %s" % s["fails_at"], len(s["checked_at"]),
            ", ".join(t.split(".")[-1] for t in s["theorems"]), "; ".join(g["kind"] for g in s["guards"]) or "none"))
    out += ["", "## Run-time obligations on the driver (residual hypotheses of Admissible.job_correct)", ""]
    for o in c["runtime_obligations"]:
        out.append("- %s [%s]: %s (Lean: `%s`); FlexiGen guard: %s" % (
            o["id"], o["class"], o["en"], o["lean_hypothesis"],
            "; ".join("%s: %s" % (g["kind"], g["ref"]) for g in o["guards"]) or "none"))
    out += ["", "## Assumed", ""] + ["- %s (%s): %s" % (d["type"], d["class"], d["why"]) for d in c["assumed"]["domain"]] + \
        ["- %s: %s" % (t["id"], t["en"]) for t in c["assumed"]["trust_boundary"]]
    return "\n".join(out)


def main(argv):
    try:
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    except (AttributeError, ValueError):
        pass
    res = all_contracts()
    if argv and argv[0] == "--md":
        c = [x for x in res["contracts"] if x["cfg"] == argv[1]]
        if not c:
            print("no such cfg; have: %s" % [x["cfg"] for x in res["contracts"]])
            return 2
        print(markdown(c[0]))
        return 0
    print(json.dumps(res, ensure_ascii=False, indent=1))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
