#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""check_contracts.py [--write | --verify <工程目录>] —— 保证合同(assurance_contract.json)能重现(改进清单 §22 第 44、50、67 条)。

    python scripts/check_contracts.py                    # check_all 用
    python scripts/check_contracts.py --write            # 登记表 / 完备性报告 / DSE 变了之后:重写 models/contracts/*.json
    python scripts/check_contracts.py --verify <工程>    # 复核一个导出 / 生成的工程里的合同(见 verify())

对 models/deploy/*.json 的每一份交付清单:
  ① 找到它的模型(models/nets/<名>.json,清单和规格不同名时按 scripts/check_recipe_vs_deploy.py 的 SPEC_ALIAS / SPEC_EXTRA,
     和「DSE recipe == 烧的 bit」那一项同一张对照表;mx_selftest 是 MX 算子自测,烧的是 qwen05b_mx 那颗 bit,按它算);
  ② 按 `aivado generate` 那条路(models/assurance_contract.contract_for_model:DSE 的选择 + 层表)生成两次,两次逐字相同;
  ③ 等于入库的 models/contracts/<清单名>.json(DSE、登记表或完备性报告一变,这里就红,要 --write 重写并在提交里看 diff)。
清单 note 里写着「不是交付件」的(研究用的缓存 / 读通路变体)跳过,印出来。
合同里的分类只从登记表的保证人种类推出来(models/premises.json、models/premise_cover.json 都是 Lean 印的),没有逐个设计手写的字。
"""
import glob
import json
import os
import re
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(ROOT, "models"))
sys.path.insert(0, os.path.join(ROOT, "scripts"))
OUT = os.path.join(ROOT, "models", "contracts")
#   check_recipe_vs_deploy 跳过的那份:MX 算子自测烧的是 qwen05b_mx 那颗 bit(build_llm_mx_pso.tcl)
EXTRA_ALIAS = {"mx_selftest": ("qwen05b", {"weight_format": "mxint8"})}


def manifests():
    """[(清单名, 规格 dict 或 None, 跳过的原因)]。"""
    import check_recipe_vs_deploy as crd
    out = []
    for f in sorted(glob.glob(os.path.join(ROOT, "models", "deploy", "*.json"))):
        name = os.path.basename(f)[:-5]
        if name.startswith("check_"):
            continue
        man = json.load(open(f, encoding="utf-8"))
        if "不是交付件" in str(man.get("note", "")):
            out.append((name, None, "note 写着「不是交付件」"))
            continue
        base, extra = EXTRA_ALIAS.get(name, (crd.SPEC_ALIAS.get(name, name), crd.SPEC_EXTRA.get(name, {})))
        p = os.path.join(ROOT, "models", "nets", base + ".json")
        if not os.path.exists(p):
            out.append((name, None, "没有对应的 net 规格"))
            continue
        spec = json.load(open(p, encoding="utf-8"))
        spec.update(extra)
        out.append((name, spec, ""))
    return out


def _verify_selection(project, sc):
    """⑥ 严格模式(--strict-assurance)生成的工程,合同里多一段 selection_check(Lean 检查器对 DSE 选择证书的结论):
    它必须和 selection_certificate.json 的 check 逐项相同、候选表文件的 sha256 对得上、检查器版本 == 本仓库的
    (models/selection_cert.checker_version)、结论是 pass / full。这里不重跑 Lean;要重跑:
    python models/selection_cert.py --verify <工程>。"""
    import hashlib
    import selection_cert as scm
    probs = []
    cp = os.path.join(project, scm.CERT_NAME)
    if not os.path.isfile(cp):
        return ["⑥ 合同有 selection_check,工程里没有 %s" % scm.CERT_NAME]
    cert = json.load(open(cp, encoding="utf-8"))
    if cert.get("check") != sc:
        probs.append("⑥ 合同的 selection_check 和 %s 的 check 不一样" % scm.CERT_NAME)
    tp = os.path.join(project, cert.get("table_file") or scm.TABLE_REL)
    if not os.path.isfile(tp):
        probs.append("⑥ 工程里没有候选表 %s" % (cert.get("table_file") or scm.TABLE_REL))
    else:
        h = hashlib.sha256(open(tp, "rb").read()).hexdigest()
        if not (h == cert.get("table_sha256") == sc.get("table_sha256")):
            probs.append("⑥ 候选表的 sha256 和证书 / 合同记的不一样(表被换过)")
    if sc.get("checker_version_sha256") != scm.checker_version():
        probs.append("⑥ 检查器版本和本仓库的不一样(合同 %s…,仓库 %s…)" % (str(sc.get("checker_version_sha256"))[:16],
                                                                     scm.checker_version()[:16]))
    if sc.get("status") != "pass" or sc.get("level") not in scm.LEVELS:
        probs.append("⑥ selection_check 不是 pass / %s" % " | ".join(scm.LEVELS))
    return probs


def _selection_assurance(project, model):
    """工程自己的选择保证级别(合同 selection_assurance 一节,第 3 版):有模型、有选择证书 → 按工程里的候选表判
    (selection_cert.assurance_of;表的 sha256 先和证书对上);有模型、没证书 → --fixed-hw;没有模型 → 硬件导出。
    返回 (selection_assurance, 问题列表)。"""
    import hashlib
    import selection_cert as scm
    if model is None:
        return scm.no_certificate("hardware-only"), []
    cp = os.path.join(project, scm.CERT_NAME)
    if not os.path.isfile(cp):
        return scm.no_certificate("fixed-hw"), []
    cert = json.load(open(cp, encoding="utf-8"))
    tp = os.path.join(project, cert.get("table_file") or scm.TABLE_REL)
    if not os.path.isfile(tp):
        return None, ["⑦ 工程里有 %s,没有它说的候选表 %s" % (scm.CERT_NAME, cert.get("table_file"))]
    data = open(tp, "rb").read()
    if hashlib.sha256(data).hexdigest() != cert.get("table_sha256"):
        return None, ["⑦ 候选表的 sha256 和 %s 记的不一样" % scm.CERT_NAME]
    return scm.assurance_of(data.decode("utf-8"), cert), []


def verify(project):
    """复核一个工程里的合同。合同不是自己说了算的清单:
      ① 合同里记的三份 Lean 输出(premises / premise_cover / premise_sound)的内容哈希 == 本仓库的(否则合同是对别的登记表做的);
      ② 有模型时,工程里的 model/net.json 的哈希 == 合同记的(层表没被换过);
      ③ 合同记的构建 defines 都在工程自己的构建脚本(fpga/zcu102/scripts/build_stage2.tcl 的 -verilog_define)里;
      ④ 用合同记的导出参数 + 工程里的层表重新跑 premise_check(Python 求值,trust:py_params)和合同生成器,
         得到的 assurance_contract.json / .md 和工程里的逐字相同;
      ⑤ proven_static 的每一项都列了 Admissible.* 定理名,而且都在 models/premise_sound.json 里(内核检查过的那一批)。
      ⑥ 严格模式的工程(合同有 selection_check):和选择证书一致、候选表哈希对得上、检查器版本 == 本仓库的(见 _verify_selection),
         Lean 给的级别 == 合同 selection_assurance 的级别;
      ⑦ 第 3 版的 selection_assurance(保证级别、信任的代价项和 sha256)按工程里的候选表重算(_selection_assurance),
         cosim 一节按合同的 design + 构建宏和本仓库的 models/cosim_coverage.json 重算 —— 都在 ④ 的逐字比对里。
    返回问题列表(空 = 通过)。"""
    import assurance_contract as ac
    import premise_check as pc
    probs = []
    cp = os.path.join(project, "assurance_contract.json")
    if not os.path.isfile(cp):
        return ["%s 里没有 assurance_contract.json" % project]
    old = open(cp, encoding="utf-8").read().replace("\r\n", "\n")
    c = json.loads(old)
    if c.get("version", 1) < 3 or "inputs" not in c:
        return ["合同是旧版本(第 %s 版;第 3 版起有 selection_assurance / cosim),重新生成工程" % c.get("version", 1)]
    cur = ac.provenance()
    for k, v in c.get("provenance", {}).items():
        if cur.get(k) != v:
            probs.append("① %s 和本仓库的不一样(合同 %s…,仓库 %s…)" % (k, str(v)[:16], str(cur.get(k))[:16]))
    inp = c["inputs"]
    model = None
    if inp.get("model_file"):
        mp = os.path.join(project, inp["model_file"])
        if not os.path.isfile(mp):
            probs.append("② 合同说有层表 %s,工程里没有" % inp["model_file"])
        else:
            model = json.load(open(mp, encoding="utf-8"))
            if ac.model_sha256(model) != inp.get("model_sha256"):
                probs.append("② %s 的哈希和合同记的不一样(层表被换过)" % inp["model_file"])
    tcl = os.path.join(project, "fpga", "zcu102", "scripts", "build_stage2.tcl")
    if os.path.isfile(tcl):
        have = set(re.findall(r"-verilog_define\s+(\S+)", open(tcl, encoding="utf-8", errors="replace").read()))
        miss = [d for d in inp.get("defines", []) if d not in have]
        if miss:
            probs.append("③ 合同记的 defines 不在工程的 build_stage2.tcl 里:%s" % ", ".join(miss))
    kw = dict((k, inp.get(k)) for k in ("keys", "tout_tier", "op_tout", "op_tin", "op_buf", "dram_dw", "defines", "rd_bits"))
    res = pc.check_export(model=model, **kw)
    if not res.ok:
        probs.append("④ 这组参数不满足登记表:\n" + res.message())
    sc = c.get("selection_check")
    if sc is not None:
        probs += _verify_selection(project, sc)
    sa, p7 = _selection_assurance(project, model)
    probs += p7
    if sc is not None and sa is not None and sc.get("level") != sa.get("level"):
        probs.append("⑥ Lean 给的级别 %s 和按候选表判的 %s 不一样" % (sc.get("level"), sa.get("level")))
    new = ac.to_json(ac.build(res, sc, sa if sa is not None else c.get("selection_assurance")))
    if new != old:
        a, b = old.splitlines(), new.splitlines()
        i = next((k for k in range(min(len(a), len(b))) if a[k] != b[k]), min(len(a), len(b)))
        probs.append("④ 重算的合同和工程里的不一样(第 %d 行:工程 %r / 重算 %r)" % (i + 1, a[i][:80] if i < len(a) else "",
                                                                       b[i][:80] if i < len(b) else ""))
    mdp = os.path.join(project, "assurance_contract.md")
    if os.path.isfile(mdp) and open(mdp, encoding="utf-8").read().replace("\r\n", "\n") != ac.to_md(json.loads(new)):
        probs.append("④ assurance_contract.md 和重算的不一样")
    known = {t["admissible"] for t in ac.load_sound()["theorems"]}
    for it in c["classes"].get("proven_static", []):
        if not it.get("admissible_theorems"):
            probs.append("⑤ %s 是 proven_static,但没有 Admissible 定理名" % it["id"])
        for a in it.get("admissible_theorems", []):
            if a not in known:
                probs.append("⑤ %s 的 %s 不在 models/premise_sound.json 里" % (it["id"], a))
    return probs


def main():
    try:
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    except (AttributeError, ValueError):
        pass
    if "--verify" in sys.argv[1:]:
        args = sys.argv[sys.argv.index("--verify") + 1:]
        if not args:
            print("用法:python scripts/check_contracts.py --verify <工程目录> [...]")
            return 2
        nbad = 0
        for d in args:
            probs = verify(d)
            for p in probs:
                print("  ★" + p)
            print("%s:%s" % (d, "FAIL (%d)" % len(probs) if probs else "PASS:合同可以从这个工程自己的参数重算出来,逐字相同"))
            nbad += bool(probs)
        return 1 if nbad else 0
    write = "--write" in sys.argv[1:]
    import assurance_contract as ac
    os.makedirs(OUT, exist_ok=True)
    bad, n, skipped, made = [], 0, [], set()
    for name, spec, why in manifests():
        if spec is None:
            skipped.append("%s(%s)" % (name, why))
            continue
        n += 1
        a = ac.to_json(ac.contract_for_model(json.loads(json.dumps(spec))))
        b = ac.to_json(ac.contract_for_model(json.loads(json.dumps(spec))))
        if a != b:
            bad.append("%s:两次生成不一样" % name)
        path = os.path.join(OUT, name + ".json")
        made.add(os.path.basename(path))
        c = json.loads(a)
        line = "%-20s %s  | %s  cosim %s" % (name, "  ".join("%s %d" % (k, v) for k, v in c["summary"].items()),
                                            c["selection_assurance"]["level"],
                                            "all" if c["cosim"]["all_cosimulated"] else
                                            "MISSING %d" % len(c["cosim"]["not_cosimulated"]))
        if write:
            with open(path, "w", encoding="utf-8", newline="\n") as f:
                f.write(a)
            print("写 " + line)
            continue
        old = open(path, encoding="utf-8").read().replace("\r\n", "\n") if os.path.exists(path) else None
        if old != a:
            bad.append("%s:和入库的 models/contracts/%s.json 不一样(%s)。重写:python scripts/check_contracts.py --write"
                       % (name, name, "文件不在" if old is None else "内容变了"))
        print(line)
    stale = sorted(set(os.listdir(OUT)) - made)
    for s in stale:
        if write:
            os.remove(os.path.join(OUT, s))
            print("删掉过时的 models/contracts/%s" % s)
        else:
            bad.append("models/contracts/%s 没有对应的交付清单" % s)
    print("跳过 %d 份:%s" % (len(skipped), ", ".join(skipped) or "-"))
    for b in bad:
        print("  ★" + b)
    if bad:
        print("FAIL (%d)" % len(bad))
        return 1
    print("PASS:%d 份交付清单的保证合同%s" % (n, "已重写" if write else "都能重现、两次生成逐字相同、等于入库的那份"))
    return 0


if __name__ == "__main__":
    import aivado_io
    aivado_io.usage_if_help(__doc__, __file__)   # -h / --help:只印用法,不开跑
    sys.exit(main())
