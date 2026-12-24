#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""assurance_contract.py —— 每个生成工程一份「保证合同」(改进清单 §22 第 44 条)。

    python models/assurance_contract.py models/nets/resnet20.json      # 按 DSE 的选择印这个模型的合同(JSON)
    python models/assurance_contract.py --md models/nets/resnet20.json # 印给人看的那份

每条生成路径(gui/export_project.export:aivado generate / GUI 导出 / 手工画布 / shell write_project;
models/dse_to_build.write_model_record:有模型时再按层表重写一遍)在工程目录里写
  assurance_contract.json  机器读的合同
  assurance_contract.md    一页给人看的
把这个设计用到的每一条性质分成五类,**分类只由登记表的保证人种类推出来,没有逐个设计手写的字**:
  proven_static     被保护的定理 + 谓词在生成时对这个设计求值为真(保证人 static / dse / elab,premise_check 查过);
                    「证明」的意思是**在参数提取成立的前提下**:Lean 定理 Admissible.*(内核检查,名字写在每一项里)由
                    RegistryOK + 列出的剩余假设推出定理结论,而「premise_check 求值的环境就是这个设计的」只测过(trust:py_params)
  enforced_runtime  硬件起跑检查:不合法的调用置 STATUS.err、不起跑(拒绝集合 formal/cosim/run_refuse.sh 等)
  tested_only       只有 co-sim 监视器 / 固件生成保证(定理讲的是 Lean 模型,和 RTL / 固件的对应靠测试)
  reported_only     只在运行时上报(STATUS.berr),不阻止
  assumed           环境假设、信任边界:被保护定理里归为 env / trust 的假设(models/premise_cover.json,Lean 生成),
                    没有模型时层表那几项(要等有模型的生成路径才查),以及四条固定的信任边界(Lean 模型 ≡ RTL 没有证明、
                    Python 取参数是测试不是证明、综合工具、平台按 AXI 协议工作)
一项性质有几个保证人时取最强的那一类(谓词求值过的才算 proven_static)。
登记表 models/premises.json、完备性报告 models/premise_cover.json 都是 Lean 印出来的(scripts/check_premises.py 逐字比对)。
check_all 的 contracts 一项(scripts/check_contracts.py):每份交付清单的合同能从清单的模型重现、两次生成逐字相同,
等于入库的 models/contracts/<清单>.json。
第 2 版(改进清单 §22 第 50 条)起合同可以单独复核,不只是一张状态表:它带三份 Lean 输出(premises / premise_cover /
premise_sound)的内容哈希、导出参数和层表的哈希、求值过的每个(作用域, 环境);`python scripts/check_contracts.py --verify <工程>`
用工程自己的参数重算并逐字比对(见那个脚本的 verify())。
第 3 版(改进清单第 67 条,2026-12-10)多两节:
  selection_assurance  DSE 选择的保证级别(models/selection_cert.assurance_of):cost-checked(A 级,Lean 重算每一项代价)/
                       trusted-cost(B 级,定义域、合法性、选择规则 Lean 查,列出的代价项信任 Python,带条数和 sha256)/
                       none(没有选择证书:GUI / 硬件导出、--fixed-hw,写明原因);默认生成路径不跑 Lean,级别是按候选表判的,
                       严格模式(--strict-assurance)下另有 selection_check = Lean 检查器的结论,两者必须一致
  cosim                设计里每个算子实例的档 / 模式在冻结提交 frozen-1210 上协同仿真过没有、哪些作业(models/cosim_coverage.py,
                       表 models/cosim_coverage.json 由冻结回归记录生成);没仿真过的列在 not_cosimulated
"""
import hashlib
import json
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
if HERE not in sys.path:
    sys.path.insert(0, HERE)
import premise_check as pc  # noqa: E402
import cosim_coverage  # noqa: E402

COVER_PATH = os.path.join(HERE, "premise_cover.json")
SOUND_PATH = os.path.join(HERE, "premise_sound.json")
#   合同引用的三份 Lean 输出(内容哈希写进合同;check_contracts.py --verify 核对)
PROVENANCE_FILES = ("premises.json", "premise_cover.json", "premise_sound.json")
PROOF_CONDITION = {
    "en": "proven given the parameter extraction: the Lean theorem Admissible.* (kernel-checked) derives the protected "
          "theorem's conclusion from RegistryOK on the configuration environment plus the listed residual hypotheses; "
          "that the environment premise_check evaluated is this design's (Python extraction and evaluation) is tested, "
          "not proved (trust:py_params)",
    "zh": "在参数提取成立的前提下证明:Lean 定理 Admissible.*(内核检查)由配置环境上的 RegistryOK 加列出的剩余假设推出被保护定理的结论;"
          "premise_check 求值的环境就是这个设计的(Python 取参数、求值)是测试过的,不是证明(trust:py_params)"}
CLASSES = ("proven_static", "enforced_runtime", "tested_only", "reported_only", "assumed")
#   保证人种类 → 合同的类(static / dse / elab 只有在谓词对这个设计求值过时才算 proven_static,见 classify)
KIND_CLASS = {"start_check": "enforced_runtime", "fsm_monitor": "tested_only", "firmware": "tested_only",
              "runtime": "reported_only"}
STATIC_KINDS = ("static", "dse", "elab")
#   作用域 → 这个作用域的性质在哪些算子在场时适用(None = 每个设计都适用:SoC 的互联、MCIF、运行时上报)
SCOPE_OPS = {"op:array": tuple(pc.ARRAY_PW), "op:conv": pc.CONV_OPS, "layer:conv": pc.INT8_CONV_OPS,
             "data": pc.INT8_CONV_OPS, "layer:dw": ("convdw", "depthwise"), "call:dw": ("convdw", "depthwise"),
             "hw:mx": ("mx",), "layer:mx": ("mx",), "call:mx": ("mx",), "call:gemm": ("matrix",),
             "call:nest": ("matrix", "elem"), "fsm": None, "runtime": None, "soc": None}
LAYER_SCOPES = ("layer:conv", "layer:dw", "layer:mx")

_COVER = None
_SOUND = None


def load_cover():
    global _COVER
    if _COVER is None:
        with open(COVER_PATH, encoding="utf-8") as f:
            _COVER = json.load(f)
    return _COVER


def load_sound():
    global _SOUND
    if _SOUND is None:
        with open(SOUND_PATH, encoding="utf-8") as f:
            _SOUND = json.load(f)
    return _SOUND


def file_sha256(path):
    """文本文件的内容哈希(换行统一成 LF,和入库的一致)。"""
    with open(path, "rb") as f:
        return hashlib.sha256(f.read().replace(b"\r\n", b"\n")).hexdigest()


def provenance():
    return dict([(n, file_sha256(os.path.join(HERE, n))) for n in PROVENANCE_FILES] +
                [("aggregate_theorem", load_sound()["summary"]["aggregate"])])


def model_sha256(model):
    """层表的内容哈希(规范化的 JSON;工程里的 model/net.json 读回来是同一个 dict)。"""
    if model is None:
        return None
    return hashlib.sha256(json.dumps(model, ensure_ascii=False, sort_keys=True, separators=(",", ":")).encode("utf-8")).hexdigest()


def _applies(scope, keys):
    ops = SCOPE_OPS.get(scope, None)
    return ops is None or any(k in keys for k in ops)


def _hyps_of(theorems):
    """这些定理的假设(premise_cover.json),按类收:assumed(env / trust)、entry(靠别的登记项)、domain(quant / scope)、
    discharged(lemma / theorem / struct)。「库里的定理」一类消掉的假设,那条定理自己的假设也算进来(和 Lean 那边的闭包一样)。"""
    cov = {t["name"]: t for t in load_cover()["theorems"]}
    out = {"discharged": 0, "domain": 0, "entries": [], "assumed": []}
    todo, seen = list(theorems), set()
    while todo:
        t = todo.pop(0)
        if t in seen:
            continue
        seen.add(t)
        for h in (cov.get(t) or {}).get("hyps", []):
            c = h["class"]
            if c == "theorem":
                todo.append(h["ref"])
            if c in ("lemma", "theorem", "struct"):
                out["discharged"] += 1
            elif c in ("quant", "scope"):
                out["domain"] += 1
            elif c == "entry":
                if h["ref"] not in out["entries"]:
                    out["entries"].append(h["ref"])
            else:
                out["assumed"].append({"theorem": t, "hyp": h["name"], "type": h["type"], "kind": c, "why": h["why"]})
    return out


def classify(pr, checked_here):
    """这一项性质在这个设计里属于哪一类。checked_here = 谓词对这个设计求值过(全部为真,否则根本不导出)。"""
    kinds = [g["kind"] for g in pr["guards"]]
    if pr.get("pred") is not None and checked_here and any(k in STATIC_KINDS for k in kinds):
        return "proven_static"
    for c in CLASSES[1:4]:
        if any(KIND_CLASS.get(k) == c for k in kinds):
            return c
    return "assumed"


def build(res, selection_check=None, selection_assurance=None):
    """premise_check.Result(带 hw / model)→ 合同(dict,键的次序固定,不含时间戳:同样的输入逐字相同)。
    selection_check:严格模式(--strict-assurance)下 Lean 检查器对 DSE 选择证书的结论(models/selection_cert.check_summary);
    缺省 None(合同里没有这个键)。
    selection_assurance:DSE 选择的保证级别(selection_cert.assurance_of / no_certificate);缺省 None = 硬件导出(没有模型、
    没有选择证书)。"""
    import selection_cert
    if selection_assurance is None:
        selection_assurance = selection_cert.no_certificate("hardware-only")
    reg = pc.load_registry()
    cov = load_cover()
    hw = res.hw or {"keys": []}
    keys = list(hw.get("keys") or [])
    lemmas = {e["id"]: [l["name"] for l in e["lemmas"]] for e in cov["entries"]}
    adm = {t["theorem"]: t["admissible"] for t in load_sound()["theorems"]}
    where = {}
    for pid, w in res.checked:
        where.setdefault(pid, [])
        if w not in where[pid]:
            where[pid].append(w)
    groups = {c: [] for c in CLASSES}
    na = []
    assumed_hyps = []
    for pr in reg["premises"]:
        if not _applies(pr["scope"], keys):
            na.append(pr["id"])
            continue
        if pr["scope"] in LAYER_SCOPES and res.model is not None and pr["id"] not in where:
            na.append(pr["id"])           # 有模型,但模型里没有这种层
            continue
        cls = classify(pr, pr["id"] in where)
        hy = _hyps_of(pr["theorems"])
        hy["entries"] = [e for e in hy["entries"] if e != pr["id"]]       # 定理的假设就是这一项本身时不算「靠别的项」
        item = {"id": pr["id"], "en": pr["en"], "zh": pr["zh"], "scope": pr["scope"],
                "predicate": pr.get("pred_text"),
                "checked_at": where.get(pr["id"], []),
                "theorems": pr["theorems"],
                "connection_lemmas": lemmas.get(pr["id"], []),
                "admissible_theorems": [adm[t] for t in pr["theorems"] if t in adm],
                "guards": [{"kind": g["kind"], "ref": g["ref"]} for g in pr["guards"]],
                "hypotheses": {"discharged": hy["discharged"], "domain": hy["domain"],
                               "via_entries": hy["entries"], "assumed": len(hy["assumed"])},
                "gap": pr.get("gap", "")}
        if cls == "proven_static":
            item["proof_condition"] = PROOF_CONDITION["en"]
        if pr["scope"] in LAYER_SCOPES and res.model is None:
            item["not_evaluated"] = ("layer-level premise: evaluated only when the export has a model (generate / DSE); "
                                     "this export had none, so it falls back to its run-time guard, if any")
        groups[cls].append(item)
        for a in hy["assumed"]:
            key = (a["theorem"], a["hyp"])
            if key not in [(x["theorem"], x["hyp"]) for x in assumed_hyps]:
                assumed_hyps.append(dict(a, for_property=pr["id"]))
    groups["assumed"] = groups["assumed"] + [dict(a, id="hyp:%s#%s" % (a["theorem"], a["hyp"])) for a in assumed_hyps] + \
        [{"id": "trust:" + t["id"], "kind": "trust_boundary", "en": t["en"], "zh": t["zh"]} for t in cov["trust_boundary"]]
    unv = [{"operator": k, "status": st} for k, st, _ in res.custom]
    design = {"operators": keys, "tout": hw.get("tout", {}), "tin": hw.get("tin", {}), "dram_dw": hw.get("dram_dw"),
              "rd_bits": hw.get("rd_bits"), "conv_wt_buf_bytes": hw.get("wt_buf", {}), "mx": hw.get("mx"),
              "model": (res.model or {}).get("name") if res.model is not None else None,
              "custom_operators": unv}
    inputs = dict(res.inputs or {}, model_sha256=model_sha256(res.model),
                  model_file=("model/net.json" if res.model is not None else None))
    head = {"generator": "models/assurance_contract.py from models/premises.json + models/premise_cover.json + "
                         "models/premise_sound.json (all printed by Lean); do not edit",
            "version": 3,
            "provenance": provenance(),
            "verify": "python scripts/check_contracts.py --verify <this project directory>",
            "design": design,
            "selection_assurance": selection_assurance}
    if selection_check is not None:
        head["selection_check"] = selection_check
    head["cosim"] = cosim_coverage.status(design, (res.inputs or {}).get("defines") or [])
    return dict(head, **{
            "inputs": inputs,
            "admissibility": {
                "definition": "Admissible envs := forall (s, e) in envs, RegistryOK [s] e "
                              "(formal/AivadoFormal/PremiseSound.lean; admissibleB_sound: Lean's own evaluator implies it)",
                "evaluated_by": "models/premise_check.py (Python evaluator and environment extraction: tested against Lean, "
                                "not proved; trust:py_params)",
                "envs": [[sc, w, env] for sc, w, env in res.envs]},
            "summary": dict([(c, len(groups[c])) for c in CLASSES] + [("not_applicable", len(na))]),
            "registry": {"entries": cov["summary"]["entries"], "theorems": cov["summary"]["theorems"],
                         "hypotheses": cov["summary"]["hypotheses"], "by_class": cov["summary"]["by_class"],
                         "admissible_theorems": load_sound()["summary"]["admissible_theorems"]},
            "classes": groups,
            "not_applicable": na})


def to_json(contract):
    return json.dumps(contract, ensure_ascii=False, indent=1) + "\n"


CLASS_TITLE = {"proven_static": "Proven given the parameter extraction (tested) + checked statically / "
                                 "在参数提取(测试过)成立的前提下证明 + 生成时静态查过",
               "enforced_runtime": "Enforced at run time (start-check refusal) / 起跑检查拒绝",
               "tested_only": "Tested only (co-sim monitor / firmware generator) / 只有测试(监视器 / 固件生成)",
               "reported_only": "Reported only (STATUS.berr) / 只上报",
               "assumed": "Assumed (environment, trust boundary) / 假设(环境、信任边界)"}


def to_md(c):
    d = c["design"]
    out = ["# Assurance contract / 保证合同", "",
           "> Generated by `models/assurance_contract.py` from the premise registry (`models/premises.json`), the "
           "hypothesis-completeness report (`models/premise_cover.json`) and the kernel-checked admissibility theorems "
           "(`models/premise_sound.json`), all printed by Lean. Do not edit. Machine-readable copy: "
           "`assurance_contract.json`; re-derive and compare it with `python scripts/check_contracts.py --verify <this directory>`.", "",
           "- registry content hashes (sha256) / 登记表内容哈希: %s" % ", ".join(
               "%s %s" % (k, v[:16]) for k, v in c["provenance"].items() if k.endswith(".json")),
           "- operators / 算子: %s" % ", ".join(d["operators"]),
           "- Tout: %s; Tin: %s; DRAM_DW: %s; read path / 读通路: %s" % (
               json.dumps(d["tout"]), json.dumps(d["tin"]), d["dram_dw"], d["rd_bits"]),
           ]
    if d.get("mx"):
        out.append("- MX: %s" % json.dumps(d["mx"]))
    out.append("- model / 模型: %s" % (d["model"] or "(none: hardware-only export / 没有模型)"))
    sa = c.get("selection_assurance") or {}
    out += ["", "## DSE selection assurance / DSE 选择的保证级别: %s" % sa.get("name", "-"), ""]
    if sa.get("level") == "none":
        out.append("- %s" % sa.get("why", ""))
    elif sa:
        out += ["- level / 级别: **%s** — %s" % (sa["level"], sa["meaning"]),
                "- certificate / 证书: `%s`, candidate table `%s` sha256 `%s` (%d candidates)" % (
                    sa["certificate"], sa["table_file"], sa["table_sha256"], sa["candidates"]),
                "- re-derived by Lean / Lean 重算: %s" % "; ".join(sa["re_derived_by_lean"])]
        for t in sa["trusted_cost_terms"]:
            out.append("- trusted cost term / 信任的代价项: %s, %d of %d records (%s; %s, sha256 `%s`)" % (
                t["term"], t["records"], t["of"], t["why"], t["columns"], t["sha256"]))
        for t in sa["trusted_tables"]:
            out.append("- trusted input / 信任的输入: %s (rows %s, sha256 `%s`)" % (t["table"], t["rows"], t["sha256"]))
    sc = c.get("selection_check")
    if sc:
        out += ["", "## DSE selection check / DSE 选择的独立检查 (--strict-assurance)", "",
                "- verdict / 结论: **%s**, level %s; checker `%s`, version sha256 `%s`" % (
                    sc["status"], sc["level"], sc["checker"], sc["checker_version_sha256"]),
                "- candidate table sha256: `%s` (`selection_certificate.json`, `model/selection_table.txt`)" % sc["table_sha256"]]
    elif sa.get("level") in ("cost-checked", "trusted-cost"):
        out.append("- Lean checker not run on this path (level predicted from the table); `python models/selection_cert.py "
                   "--verify <this directory>` runs it / 这条路径没跑 Lean 检查器(级别按候选表判)")
    cs = c.get("cosim") or {}
    if cs:
        out += ["", "## Co-simulation status per operator instance / 每个算子实例的协同仿真状态 (frozen commit %s)" % (
                    cs["frozen"]["commit"][:8]), "",
                "*%s*" % cs["key"], "", "| instance | tier / mode | status | jobs |", "|---|---|---|---|"]
        for it in cs["instances"]:
            tier = ", ".join("%s=%s" % kv for kv in it["tier"].items())
            if it["status"] == "co-simulated":
                jobs = ", ".join(it["jobs"][:6]) + (" …(%d)" % len(it["jobs"]) if len(it["jobs"]) > 6 else "")
            else:
                jobs = "nearest: " + "; ".join("%s differ (%s)" % ("/".join(n["differs_in"]), ", ".join(n["jobs"][:2]))
                                               for n in it["nearest"][:2])
            out.append("| %s | %s | %s | %s |" % (it["operator"], tier, it["status"], jobs))
        if cs["not_cosimulated"]:
            out += ["", "**Not co-simulated on the frozen commit / 没有协同仿真过:** " + "; ".join(cs["not_cosimulated"])]
        if cs["build_macros_not_in_key"]:
            out.append("")
            out.append("Build macros outside the tier key / 不进键的构建宏: %s" % ", ".join(cs["build_macros_not_in_key"]))
    r = c["registry"]
    out += ["", "Registry: %d entries; %d theorems with %d hypotheses, every one classified by Lean "
                "(`#check_premise_cover`): %s." % (r["entries"], r["theorems"], r["hypotheses"],
                                                   ", ".join("%s %d" % kv for kv in r["by_class"].items())), "",
            "| class | count |", "|---|---|"]
    for k in CLASSES + ("not_applicable",):
        out.append("| %s | %d |" % (k, c["summary"][k]))
    for cls in CLASSES:
        out += ["", "## " + CLASS_TITLE[cls], ""]
        if not c["classes"][cls]:
            out.append("(none / 无)")
        for it in c["classes"][cls]:
            if cls == "proven_static" and it is c["classes"][cls][0]:
                out.append("*%s*" % PROOF_CONDITION["en"])
                out.append("")
            if it["id"].startswith("trust:"):
                out.append("- `%s` %s / %s" % (it["id"], it["en"], it["zh"]))
            elif it["id"].startswith("hyp:"):
                out.append("- `%s` (%s, for `%s`): `%s` — %s" % (it["id"], it["kind"], it["for_property"], it["type"], it["why"]))
            else:
                g = "; ".join("%s: %s" % (x["kind"], x["ref"]) for x in it["guards"])
                if it["checked_at"]:
                    extra = " — checked at %d place(s)" % len(it["checked_at"])
                else:
                    extra = " — not evaluated (no model in this export)" if it.get("not_evaluated") else ""
                h = it["hypotheses"]
                adm = (" Lean: %s." % ", ".join("`%s`" % a for a in it["admissible_theorems"])) if cls == "proven_static" else ""
                out.append("- `%s` %s%s. Theorems: %s. Hypotheses: %d discharged, %d domain, %d assumed%s.%s Guards: %s" % (
                    it["id"], it["en"], extra, ", ".join("`%s`" % t for t in it["theorems"]), h["discharged"], h["domain"],
                    h["assumed"], (", via " + ", ".join("`%s`" % e for e in h["via_entries"])) if h["via_entries"] else "", adm, g))
    out += ["", "Not applicable to this design / 不适用: %s" % (", ".join("`%s`" % i for i in c["not_applicable"]) or "-"), ""]
    return "\n".join(out)


def write(dest, res, selection_check=None, selection_assurance=None):
    """把合同写进导出目录(两份文件)。返回合同 dict。"""
    c = build(res, selection_check, selection_assurance)
    with open(os.path.join(dest, "assurance_contract.json"), "w", encoding="utf-8", newline="\n") as f:
        f.write(to_json(c))
    with open(os.path.join(dest, "assurance_contract.md"), "w", encoding="utf-8", newline="\n") as f:
        f.write(to_md(c))
    return c


def contract_for_model(model, fixed=None):
    """有模型的生成路径(generate / shell write_project)写的那一份:DSE 的选择 + 层表。"""
    import dse_to_build
    kw = dse_to_build.export_kwargs(model, fixed)
    res = pc.check_export(model=model, **kw)
    if not res.ok:
        raise pc.PremiseError(res.message())
    import selection_cert
    if fixed:
        sa = selection_cert.no_certificate("fixed-hw")
    else:
        text, sel = selection_cert.build(model)
        sa = selection_cert.assurance_of(text, sel)
    return build(res, selection_assurance=sa)


def main(argv):
    try:
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    except (AttributeError, ValueError):
        pass
    md = "--md" in argv
    args = [a for a in argv if a != "--md"]
    if not args:
        print(__doc__)
        return 2
    import dse
    for a in args:
        m = dse._load_spec(dse.resolve_net_arg(a), "layer table", expect=None)
        c = contract_for_model(m)
        sys.stdout.write(to_md(c) if md else to_json(c))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
