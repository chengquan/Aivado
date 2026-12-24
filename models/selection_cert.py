#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""selection_cert.py —— DSE 的选择证书和它的独立检查(改进清单 §22 第 51 条:DSE → 证书 → 独立检查 → 生成)。

    python models/selection_cert.py <层表|名字> [输出目录]     # 写证书(不查);给了 --check 再跑 Lean 检查器
    python models/selection_cert.py <层表|名字> --check        # 写到临时目录并检查,印 Lean 的报告
    python models/selection_cert.py <工程目录> --verify          # 已生成的工程:表的哈希对得上证书,再交给 Lean 检查器

每次由 DSE 选硬件的生成(`aivado generate`,没钉 --fixed-hw)都在工程里写:
  selection_certificate.json   证书:候选表的 sha256、选中的记录、δ、平台登记表(models/platform_rd.json)的 sha256、
                               生成用的阵列 / 缓存 / 读通路;严格模式下还有 Lean 检查器的结论和检查器的版本哈希
  model/selection_table.txt    候选表(Lean 读的文本;格式见 formal/DseCertMain.lean)
写的内容不含时间戳,同样的输入逐字相同。

检查器是 Lean 编出来的 `lake exe dsecert`(formal/DseCertMain.lean,定理在 formal/AivadoFormal/DseCert.lean):
**自己枚举**形式化的定义域(Tout 档 × Tin × 缓存 × 精度方案 × 读通路),要求表里的键逐条等于它;**自己算**目标值、
C_LUTeq、预算、合法性,要求表里的逐项相等;在自己算的记录上**重做**两段选择、pick_rd、生成用的阵列和缓存。
信任的只有:层表(L 行)、精度方案的提取(K / KM 行)、目标种类(O 行)、板子预算(B 行)、MX 档表(W 行)。

两级保证(2026-12-10,改进清单第 67 条;名字 LEVELS 在证书、保证合同、命令行输出、文档里一样):
  cost-checked  (A 级)Lean 重算每一项代价(目标值、C_LUTeq、预算)、定义域、合法性、选择、生成的阵列 / 缓存;
  trusted-cost  (B 级)定义域(含 MX 档)、合法性、登记表、选择规则、pick_rd、生成的阵列 / 缓存由 Lean 查;Lean 没建模的
                代价项 —— MX 档记录的目标值 / 预算 / C_LUTeq,请求目标(Qwen 的 prefill + decode)下的目标值 —— 信任 Python,
                合同(assurance_contract.json 的 selection_assurance)逐项列出这些项、条数和 sha256(assurance_of)。
哪一级由候选表决定(层全建模、目标 = 层表走一遍、没有 MX 档记录 → cost-checked),Python 这边(assurance_of)和 Lean
检查器(VERDICT 行的 level=)各判一次,check_strict_assurance.py 核对两边一致。

严格模式(`aivado generate … --strict-assurance[=LEVEL]`,LEVEL 缺省 cost-checked):先写候选表、跑检查器;检查不过、
级别低于要的、或者没有 Lean(WSL 里的 lake)就拒绝生成。缺省路径不跑检查器(合同里的级别是 Python 按表判的,
`lean_check` 写明没跑),生成的其余文件和以前逐字节相同。
"""
import contextlib
import hashlib
import io
import json
import os
import shutil
import subprocess
import sys
import tempfile
from fractions import Fraction

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
FORMAL = os.path.join(ROOT, "formal")
if HERE not in sys.path:
    sys.path.insert(0, HERE)
import dse  # noqa: E402

SCHEMA = "aivado-selection-certificate/1"
TABLE_REL = "model/selection_table.txt"
CERT_NAME = "selection_certificate.json"
#   检查器的版本哈希:这几份 Lean 源文件 + 工具链版本(改了任何一份,哈希就变)。2026-12-10 起加 Premises.lean:
#     候选域按登记表 layer:conv 那几项筛(DseCert.regOk 求值的是 Premise.registry 里的谓词),谓词改了检查器的结论就可能变
CHECKER_SOURCES = ("formal/lean-toolchain", "formal/lakefile.toml", "formal/DseCertMain.lean",
                   "formal/AivadoFormal/DseCert.lean", "formal/AivadoFormal/DseRd.lean", "formal/AivadoFormal/Dse.lean",
                   "formal/AivadoFormal/Premises.lean")


#   两级保证的名字(稳定:证书、合同、命令行输出、文档都用它们;Lean 检查器的 VERDICT 行 level= 也是这两个)
LEVEL_A = "cost-checked"
LEVEL_B = "trusted-cost"
LEVELS = (LEVEL_A, LEVEL_B)
LEVEL_TITLE = {LEVEL_A: "Level A (cost-checked)", LEVEL_B: "Level B (trusted-cost)", "none": "no selection certificate"}
LEVEL_MEANING = {
    LEVEL_A: "Lean re-derives every cost term (objective value, C_LUTeq, budget), the domain, legality, the selection "
             "and the build array / buffer from the trusted inputs listed under trusted_tables",
    LEVEL_B: "Lean checks domain completeness (including the MX tiers), legality, the registry premises, the selection "
             "rule, pick_rd and the build array / buffer; the cost terms listed under trusted_cost_terms are taken from "
             "Python's table without re-derivation (Lean has no model of them)",
    "none": "no DSE selection to certify"}
#   L 行里 Lean 建了模的种类(DseCert.layerOfRow:0-4 CNN,5-8 / 10 / 11 Transformer;9 = 没建模)
MODELED_ROWS = frozenset(("0", "1", "2", "3", "4", "5", "6", "7", "8", "10", "11"))
#   MX 档表的来源(W 行从它来;合同记它的 sha256)
MX_TIER_SOURCE = "models/precision_formats.json"


def _dump():
    sys.path.insert(0, os.path.join(FORMAL, "dse"))
    import dse_dump
    return dse_dump


def _sha(data):
    return hashlib.sha256(data).hexdigest()


def _file_sha(rel):
    with open(os.path.join(ROOT, rel), "rb") as f:
        return _sha(f.read().replace(b"\r\n", b"\n"))


def checker_version():
    """检查器的版本哈希(sha256 of 各源文件的 sha256,按 CHECKER_SOURCES 的次序)。"""
    return _sha("".join("%s %s\n" % (_file_sha(r), r) for r in CHECKER_SOURCES).encode())


def _capture_build(model):
    """跑一遍 build_config(model)(生成用的就是它),截下 pick_rd / pick_buffer 的每次调用。返回 (cfg, pick_rd 调用, 缓存)。"""
    import dse_to_build as d2b
    real_rd, real_buf = d2b.pick_rd, d2b.pick_buffer
    calls, bufs = [], []

    def spy_rd(m, tout, fixed=None, mx=None, tin=None):
        res = real_rd(m, tout, fixed, mx=mx, tin=tin)
        calls.append((tout, tin, mx is False, dict(res), json.dumps(m, sort_keys=True), bool(fixed)))
        return res

    def spy_buf(m, tout, tin, fixed=None, wt_bits=8):
        res = real_buf(m, tout, tin, fixed, wt_bits)
        bufs.append(int(res))
        return res

    d2b.pick_rd, d2b.pick_buffer = spy_rd, spy_buf
    try:
        with contextlib.redirect_stdout(io.StringIO()):
            cfg = d2b.build_config(model)
    finally:
        d2b.pick_rd, d2b.pick_buffer = real_rd, real_buf
    return cfg, calls, bufs


def _wtab(pinned, plan, obj):
    """W 行(MX 档表)的次序:unified_best 走的每个 Tout 上 dse.mx_tiers(Tout) 的每一档,依次编号。"""
    wtab = []
    if any(dse._assign_uses_mx(c["assign"]) for c in plan["cands"]):
        fit_touts, over = dse.tout_tiers(pinned)
        for t in list(fit_touts) + ([over] if (over and obj["table_token"]) else []):
            for pos, tr in enumerate(dse.mx_tiers(t)):
                wtab.append((t, pos, tr))
    return wtab


def build(model):
    """证书的两部分:(候选表文本, 证书 dict 的选择部分)。model = 生成用的层表(不钉硬件)。"""
    import dse_to_build as d2b
    dd = _dump()
    b = dd.b
    pinned = d2b.pin_conv_wt_fmt(model)          # build_config 先按层表钉的卷积权重格式收窄精度方案,pick / pick_rd 都看它
    cfg, calls, bufs = _capture_build(model)
    pkey = json.dumps(pinned, sort_keys=True)
    assert all(c[4] == pkey and not c[5] for c in calls), "pick_rd 拿到的不是同一个层表 / 钉了硬件"
    with contextlib.redirect_stdout(io.StringIO()):
        ub = dse.unified_best(pinned, [{"layer": l} for l in pinned["layers"]])
    recs = ub["recs"] if ub else []
    plan = dse.precision_plan(pinned)
    obj = dse.objective_of(pinned)
    L = pinned["layers"]
    ops = dse.rd_ops_present(pinned)
    prec = dse.model_precision(pinned)
    rows = [dd.registry_line(),
            "B %d %d %d" % (dse.ZCU102_LUT, dse.ZCU102_DSP, dse.ZCU102_BRAM_TILE),
            "M %s %d %d %d %d" % ((pinned.get("name") or "model").replace(" ", "_"), b(prec == "fp16"),
                                  b(any(l.get("depthwise") for l in L)), b(dse.tin_tunable(pinned)), len(L)),
            "I %d %d" % (b("gemm_wt" in ops), b("conv_wt" in ops)),
            "O %s" % obj["kind"]]
    rows += [dd.layer_row(l) for l in L]
    ev = dse._Evaluator(pinned, obj)
    for ci, c in enumerate(plan["cands"]):
        a = c["assign"]
        wbs = [dse.conv_wt_bits(a.get(ev.cls[i]) if (a and ev.cls[i]) else None, l) for i, l in enumerate(L)]
        rows.append("K %d %d %s" % (ci, b(dse._formats_area_ok(a)), " ".join(map(str, wbs))))
    #   KM 行(信任,和 K 行同一类:精度方案的提取):这个方案用不用 MX、平台总线(unified_best 的 DRAM_DW,不钉时 256)是不是 MX 要的宽度(engines.mx.bus_bits)、
    #     用到的 MX 格式。W 行(信任,MX 档表):unified_best 走的每个 Tout 上 dse.mx_tiers(tout) 的每一档,依次编号
    #     —— 序号、Tout、读口位宽、标定过没有、编进的格式(没写 = 不限)。X 行的「档」= W 行的序号(Lean 拿它枚举定义域)。
    mxbus = int(dse.precision_registry()["engines"]["mx"]["bus_bits"])
    for ci, c in enumerate(plan["cands"]):
        a = c["assign"]
        fm = sorted(set(v for v in (a or {}).values() if dse.is_mx_fmt(v)))
        rows.append("KM %d %d %d %s" % (ci, b(dse._assign_uses_mx(a)), b(256 == mxbus), ",".join(fm) or "-"))
    wtab = _wtab(pinned, plan, obj)   # [(Tout, 这一档在 mx_tiers(Tout) 里的位置, 档)]
    for gi, (t, pos, tr) in enumerate(wtab):
        rows.append("W %d %d %d %d %s" % (gi, t, int(tr.get("rd_dw") or 256), b(tr.get("calibrated")),
                                          ",".join(tr.get("formats") or []) or "-"))

    def tier_id(r):
        """记录的 MX 档(unified_best 给的是按方案估了面积的副本)→ W 行序号:同一 Tout 上估价后和它相同的那一档,必须唯一。"""
        if r["tier"] is None:
            return -1
        fm = sorted(set(v for v in r["cand"]["assign"].values() if dse.is_mx_fmt(v)))
        hit = [gi for gi, (t, _p, tr) in enumerate(wtab) if t == r["tout"] and dse.mx_tier_priced(tr, fm) == r["tier"]]
        assert len(hit) == 1, ("MX 档对不上 W 行", r["tout"], hit)
        return hit[0]
    for i, r in enumerate(recs):
        bits, gw, cw = dse.rd_key(r["rd"], r["tout"])
        t = r["tier"]
        tid = tier_id(r)
        ci = next(k for k, c in enumerate(plan["cands"]) if c["assign"] == r["cand"]["assign"])
        v = r["obj"]["value"]
        assert float(v) == int(v), v
        rows.append("X %d %d %d %d %d %d %d %d %d %d %d %d %d %d %d %d %d %d %d" % (
            i, r["tout"], r["tin"], r["buf"], ci, tid, b(t is not None), int(t.get("rd_dw") or 256) if t else 256,
            bits, gw, cw, int(v), dd.qn(r["luteq"]), b(r["budget"]["ok"]), b(r["over_tier"]),
            b(t is None or t.get("calibrated")), b(dse._formats_area_ok(r["cand"]["assign"])),
            b(r["selectable"]), b(r["sel_all"])))
    idx = lambda x: next((i for i, r in enumerate(recs) if r is x), -1)
    best = ub["best_rec"] if ub else None
    rows.append("A %d %d" % (idx(best), idx(ub["rd_best_all"]) if ub else -1))
    for (tout, tin, mxf, res, _k, _f) in calls:
        rows.append("Q %d %d %d %d %d %d" % ((tout, -1 if tin is None else tin, b(mxf)) + tuple(dse.rd_key(res, tout))))
    buf = bufs[-1] if (prec == "int8" and bufs) else 0
    rows.append("U %d %d %d" % (cfg["tout"], cfg["tin"], buf))
    text = "\n".join(rows) + "\n"
    mg = Fraction(str(dse.platform_registry()["min_gain"]["value"]))
    build_rd = dse.rd_key(calls[-1][3], calls[-1][0]) if calls else dse.rd_key(dse.RD_DEFAULT)
    sel = {"schema": SCHEMA,
           "model": pinned.get("name"),
           "board": dse.BOARD,
           "objective": obj["kind"],
           "delta": {"num": mg.numerator, "den": mg.denominator,
                     "rule": "narrowest legal read-path width b with T_b <= (1 + delta) * T_min"},
           "platform_registry_sha256": _file_sha("models/platform_rd.json"),
           "table_file": TABLE_REL,
           "table_sha256": _sha(text.encode("utf-8")),
           "candidates": len(recs),
           "chosen": None if best is None else {
               "index": idx(best), "tout": best["tout"], "tin": best["tin"], "buf": best["buf"],
               "precision": best["cand"]["assign"], "mx_tier": None if best["tier"] is None else best["tier"].get("name"),
               "read_path": dict(zip(("bits", "gemm_bits", "conv_bits"), dse.rd_key(best["rd"], best["tout"]))),
               "objective_value": int(best["obj"]["value"]), "luteq_x4": dd.qn(best["luteq"])},
           "build": {"tout": cfg["tout"], "tin": cfg["tin"], "conv_wt_buf_bytes": buf or None,
                     "read_path": dict(zip(("bits", "gemm_bits", "conv_bits"), build_rd))},
           "checker": "formal/DseCertMain.lean (lake exe dsecert); `check` is null when it was not run "
                      "(default generation path); python models/selection_cert.py --verify <project> runs it",
           "check": None}
    return text, sel


def to_json(sel):
    return json.dumps(sel, ensure_ascii=False, indent=1) + "\n"


def write(dest, text, sel):
    os.makedirs(os.path.join(dest, os.path.dirname(TABLE_REL)), exist_ok=True)
    with open(os.path.join(dest, TABLE_REL), "w", encoding="utf-8", newline="\n") as f:
        f.write(text)
    with open(os.path.join(dest, CERT_NAME), "w", encoding="utf-8", newline="\n") as f:
        f.write(to_json(sel))


def _posix(p):
    if os.name != "nt":
        return p
    p = os.path.abspath(p)
    return "/mnt/" + p[0].lower() + p[2:].replace("\\", "/")


def run_checker_many(table_paths):
    """跑 Lean 检查器(一次 WSL 调用查多份表)。每份返回 dict:status = pass / fail / unavailable,
    level = cost-checked / trusted-cost / None(LEVELS),trusted_terms = {"value": (信任的条数, 总数), "area": (…)},
    report(检查器印的全文),checker_version。
    没有 WSL / lake、或 formal/ 编不过,都是 unavailable(严格模式照样拒绝)。"""
    ver = checker_version()

    def una(why):
        return [{"status": "unavailable", "level": None, "trusted_terms": None, "report": why, "checker_version": ver}
                for _ in table_paths]
    if os.name == "nt" and not shutil.which("wsl"):
        return una("no WSL (the Lean toolchain lives in WSL)")
    if os.name != "nt" and not shutil.which("bash"):
        return una("no bash")
    mark = "=====DSECERT-NEXT====="
    runs = "; ".join("echo '%s'; .lake/build/bin/dsecert '%s'" % (mark, _posix(p)) for p in table_paths)
    script = ("source ~/.elan/env 2>/dev/null; cd '%s' || exit 41; command -v lake >/dev/null || exit 42; "
              "lake build dsecert >/tmp/dsecert_build.log 2>&1 || { tail -20 /tmp/dsecert_build.log; exit 43; }; %s"
              % (_posix(FORMAL), runs))
    run = (["wsl", "-e", "bash", "-lc", script] if os.name == "nt" else ["bash", "-lc", script])
    r = subprocess.run(run, capture_output=True, text=True, encoding="utf-8", errors="replace")
    out = ((r.stdout or "") + (r.stderr or "")).strip()
    if r.returncode in (41, 42, 43):
        return una({41: "formal/ not found", 42: "no lake (Lean 4 toolchain) in WSL",
                    43: "formal/ does not build"}[r.returncode] + "\n" + out)
    parts = out.split(mark)[1:]
    res = []
    for i in range(len(table_paths)):
        rep = parts[i].strip() if i < len(parts) else ""
        verdict = [l for l in rep.splitlines() if l.startswith("VERDICT ")]
        if not verdict:
            res.append({"status": "unavailable", "level": None, "trusted_terms": None,
                        "report": "checker printed no verdict\n" + rep, "checker_version": ver})
            continue
        v = verdict[-1].split()
        lvl = next((x.split("=", 1)[1] for x in v if x.startswith("level=")), None)
        tt = None
        tl = [l for l in rep.splitlines() if l.startswith("trusted-terms: ")]
        if tl:
            kv = dict(x.split("=", 1) for x in tl[-1].split("(")[0].split()[1:] if "=" in x)
            tt = {k: tuple(int(n) for n in kv[k].split("/")) for k in ("value", "area") if k in kv}
        res.append({"status": "pass" if v[1] == "PASS" else "fail", "level": lvl, "trusted_terms": tt, "report": rep,
                    "checker_version": ver})
    return res


def run_checker(table_path):
    return run_checker_many([table_path])[0]


def check_texts(texts):
    """几份候选表文本 → 各自的检查结论(写到临时目录,一次 WSL 调用)。"""
    tmp = tempfile.mkdtemp(prefix="selcert_")
    try:
        paths = []
        for i, t in enumerate(texts):
            p = os.path.join(tmp, "table_%d.txt" % i)
            with open(p, "w", encoding="utf-8", newline="\n") as f:
                f.write(t)
            paths.append(p)
        return run_checker_many(paths)
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


def check_model(model):
    """候选表 + 检查。返回 (text, sel, verdict)。"""
    text, sel = build(model)
    return text, sel, check_texts([text])[0]


def verify_project(dest):
    """已经生成的工程:证书里的表哈希 == 表文件,再把表交给检查器。返回 (ok, 说明)。"""
    with open(os.path.join(dest, CERT_NAME), encoding="utf-8") as f:
        sel = json.load(f)
    with open(os.path.join(dest, sel["table_file"]), "rb") as f:
        data = f.read()
    if _sha(data) != sel["table_sha256"]:
        return False, "table_sha256 does not match %s" % sel["table_file"]
    v = run_checker(os.path.join(dest, sel["table_file"]))
    return v["status"] == "pass", v["report"] + "\nstatus=%s level=%s" % (v["status"], v["level"])


def _rows(text, tag):
    return [l for l in text.splitlines() if l.split(" ", 1)[0] == tag]


def assurance_of(text, sel):
    """这份候选表能拿到哪一级保证(和 Lean 检查器同一条规矩,见 formal/DseCertMain.lean 的 modeled / DseCert.ownRec),
    以及 trusted-cost 时信任的每一项代价、条数和 sha256。写进保证合同的 selection_assurance(确定:只看表和证书)。
    trusted_cost_terms 的 sha256 = 信任的那几列按 X 行次序逐条一行(「序号 目标值」或「序号 C_LUTeq×4 预算」,LF 结尾)的 sha256,
    trusted_tables 的 sha256 = 表里那几种行原样(LF 结尾)的 sha256;合同的读者拿 model/selection_table.txt 就能复算。"""
    xs = [l.split()[1:] for l in _rows(text, "X")]
    o = (_rows(text, "O") or ["O ?"])[0].split()[1]
    layers_ok = all(l.split()[1] in MODELED_ROWS for l in _rows(text, "L"))
    mx = [f for f in xs if f[5] != "-1"]
    level = LEVEL_A if (layers_ok and o == "table" and not mx and _rows(text, "K")) else LEVEL_B
    sha_lines = lambda ls: _sha("".join(l + "\n" for l in ls).encode("utf-8"))
    terms = []
    if level == LEVEL_B:
        vt = xs if not (layers_ok and o == "table") else mx
        why = ("objective %r (prefill + gen_len x decode) has no Lean model" % o if o != "table" else
               "the layer table has rows Lean does not model" if not layers_ok else
               "MX-tier records: the MX projection cost (dse.mx_proj_cycles) has no Lean model")
        terms.append({"term": "objective value", "records": len(vt), "of": len(xs), "why": why,
                      "columns": "X field 11 (objective value)",
                      "sha256": sha_lines("%s %s" % (f[0], f[11]) for f in vt)})
        if mx:
            terms.append({"term": "budget flag and C_LUTeq of MX-tier records", "records": len(mx), "of": len(xs),
                          "why": "they include the MX tier area (MX tier table / format-library estimate), which Lean "
                                 "takes from Python", "columns": "X fields 12 (C_LUTeq x4) and 13 (budget flag)",
                          "sha256": sha_lines("%s %s %s" % (f[0], f[12], f[13]) for f in mx)})
    tables = [{"table": "layer table", "rows": "L", "n": len(_rows(text, "L")), "source": "model/net.json (formal/dse/dse_dump.layer_row)",
               "sha256": sha_lines(_rows(text, "L"))},
              {"table": "precision plan", "rows": "K, KM", "n": len(_rows(text, "K")),
               "source": "dse.precision_plan (per-layer weight bits, format-area flags, MX formats)",
               "sha256": sha_lines(_rows(text, "K") + _rows(text, "KM"))},
              {"table": "objective kind", "rows": "O", "value": o, "sha256": sha_lines(_rows(text, "O"))},
              {"table": "board budget", "rows": "B", "sha256": sha_lines(_rows(text, "B"))}]
    if _rows(text, "W"):
        tables.append({"table": "MX tier table", "rows": "W", "n": len(_rows(text, "W")),
                       "source": "dse.mx_tiers over the Tout tiers (%s)" % MX_TIER_SOURCE,
                       "sha256": sha_lines(_rows(text, "W")), "source_sha256": _file_sha(MX_TIER_SOURCE)})
    re_derived = (["domain (Tout tiers x Tin x buffer x precision candidate x read path)", "objective value", "C_LUTeq",
                   "budget incl. read-path area", "over-tier flag", "read-path legality", "registry premises (layer:conv)",
                   "two-stage selection", "pick_rd", "build array and buffer"] if level == LEVEL_A else
                  ["domain incl. MX tiers (DseCert.domainX)", "read-path legality", "registry premises (layer:conv)",
                   "MX tier read port and calibration flags", "over-tier flag", "two-stage selection (on Lean's records)",
                   "pick_rd", "build array and buffer"] +
                  ["budget and C_LUTeq of non-MX records (%d)" % (len(xs) - len(mx))] +
                  (["objective value of non-MX records (%d)" % (len(xs) - len(mx))] if (layers_ok and o == "table") else []))
    return {"level": level, "name": LEVEL_TITLE[level], "meaning": LEVEL_MEANING[level],
            "certificate": CERT_NAME, "table_file": sel.get("table_file", TABLE_REL), "table_sha256": sel["table_sha256"],
            "candidates": len(xs), "re_derived_by_lean": re_derived, "trusted_cost_terms": terms, "trusted_tables": tables}


def no_certificate(why):
    """没有选择证书的工程(合同 selection_assurance 的 level = none):why = hardware-only / fixed-hw。"""
    text = {"hardware-only": "no selection certificate (GUI export or gui/export_project.py: hardware-only export, the "
                             "design comes from a canvas, not from a DSE selection over a model)",
            "fixed-hw": "no selection certificate (--fixed-hw: the hardware was pinned by the user, not selected by the DSE)"}[why]
    return {"level": "none", "name": LEVEL_TITLE["none"], "meaning": LEVEL_MEANING["none"], "why": text,
            "certificate": None}


def check_summary(verdict, sel):
    """写进证书 / 保证合同的检查结论(不含报告全文里的路径)。re_derived / trusted 取 assurance_of(和合同同一份)。"""
    rep = verdict["report"].splitlines()
    keep = [l for l in rep if l.startswith(("dsecert:", "registry:", "domain:", "re-derived:", "trusted-terms:", "selection",
                                           "pick_rd:", "build:", "VERDICT", "  ✗"))]
    return {"status": verdict["status"], "level": verdict["level"],
            "checker": "lake exe dsecert (formal/DseCertMain.lean; theorems formal/AivadoFormal/DseCert.lean)",
            "checker_version_sha256": verdict["checker_version"],
            "table_sha256": sel["table_sha256"],
            "trusted_terms": None if verdict.get("trusted_terms") is None else
            {k: list(v) for k, v in sorted(verdict["trusted_terms"].items())},
            "report": keep}


# ---------------------------------------------------------------------------------------------------------------
#   分支定界(B&B)模式(`python aivado.py dse … --dse-mode bnb`;Lean 侧 formal/DseBnbMain.lean + formal/AivadoFormal/DseBnb.lean)
#     同一张候选表(上面的 build)+ 三样依赖:RTL 版本哈希(H 行)、静态规则(RULE 行)、冲突割(CUT 行,已知时序不过的配置)。
#     dsebnb 自己搜索、出证书、用证明过的检查器查证书,再和整张表的穷举比一次;有旧证书时只重算变了的部分。
#     缺省的 DSE 路径不走这里,输出不变。
BNB_FAILURES = "models/dse_timing_failures.json"
BNB_FULL = 1 << 30            # 盒子里「这根轴不限」的上界
BNB_AXES = ("tout", "tin", "buf", "cand", "tier", "rd_bits", "rd_gemm", "rd_conv")


def rtl_hash():
    """RTL 版本哈希:src/ 下每个文件(换行统一成 LF)的 sha256,按相对路径排序后再 sha256。前 16 位够用。"""
    base = os.path.join(ROOT, "src")
    items = []
    for d, _ds, fs in os.walk(base):
        for f in fs:
            p = os.path.join(d, f)
            with open(p, "rb") as fh:
                items.append("%s %s\n" % (_sha(fh.read().replace(b"\r\n", b"\n")), os.path.relpath(p, base).replace("\\", "/")))
    return _sha("".join(sorted(items)).encode())[:16]


def bnb_box(**iv):
    """8 根轴的盒子(半开区间);没给的轴不限。iv 的值:整数 v(= [v, v+1))或 (lo, hi)。"""
    out = []
    for a in BNB_AXES:
        v = iv.get(a)
        lo, hi = (0, BNB_FULL) if v is None else ((v, v + 1) if isinstance(v, int) else v)
        out += [lo, hi]
    return out


def timing_failures():
    with open(os.path.join(ROOT, BNB_FAILURES), encoding="utf-8") as f:
        return json.load(f)["failures"]


def failure_cuts(model):
    """这张层表适用的冲突割:[(名字, 盒子)]。MX 档按 (Tout, 行数, 读口位宽, 格式) 对到 W 行序号(tierCode = 序号 + 1)。"""
    import dse_to_build as d2b
    pinned = d2b.pin_conv_wt_fmt(model)
    wt = _wtab(pinned, dse.precision_plan(pinned), dse.objective_of(pinned))
    cuts = []
    for fl in timing_failures():
        if pinned.get("name") not in fl["models"]:
            continue
        hit = [gi for gi, (t, _p, tr) in enumerate(wt)
               if t == fl["tout"] and tr.get("rows") == fl["mx_rows"] and int(tr.get("rd_dw") or 256) == fl["mx_rd_dw"]
               and list(tr.get("formats") or []) == fl["mx_formats"]]
        for gi in hit:
            cuts.append((fl["name"], bnb_box(tout=fl["tout"], tin=fl["tin"], tier=gi + 1)))
    return cuts


def bnb_input(text, rtl, rules=(), cuts=()):
    """dsebnb 的输入 = 候选表 + H / RULE / CUT 行。"""
    extra = ["H %s" % rtl]
    extra += ["RULE %s %s" % (n, " ".join(map(str, b))) for n, b in rules]
    extra += ["CUT %s %s" % (n, " ".join(map(str, b))) for n, b in cuts]
    return text + "\n".join(extra) + "\n"


def parse_bnb(rep):
    """dsebnb 的输出:每行 `名字: k=v …` → {名字: {k: v}};VERDICT 行 → d["VERDICT"]。"""
    d = {}
    for line in rep.splitlines():
        if line.startswith("VERDICT "):
            w = line.split()
            d["VERDICT"] = {"verdict": w[1], **dict(x.split("=", 1) for x in w[2:] if "=" in x)}
            continue
        head, sep, rest = line.partition(": ")
        if sep and " " not in head:
            d[head] = dict(x.split("=", 1) for x in rest.split() if "=" in x)
            d[head]["_"] = [x for x in rest.split() if "=" not in x]
    return d


def run_bnb_many(argvs):
    """一次 WSL 调用跑多次 dsebnb(先 lake build dsebnb)。argvs = 每次的参数(路径用 _posix 换好)。
    返回 [(全文, parse_bnb 的结果)];没有 WSL / lake 或编不过,返回 None 和原因。"""
    if os.name == "nt" and not shutil.which("wsl"):
        return None, "no WSL (the Lean toolchain lives in WSL)"
    mark = "=====DSEBNB-NEXT====="
    runs = "; ".join("echo '%s'; .lake/build/bin/dsebnb %s" % (mark, " ".join("'%s'" % a for a in av)) for av in argvs)
    lock = "if command -v flock >/dev/null; then flock /tmp/aivado_lake.lock lake build dsebnb; else lake build dsebnb; fi"
    script = ("source ~/.elan/env 2>/dev/null; cd '%s' || exit 41; command -v lake >/dev/null || exit 42; "
              "out=$( { %s; } 2>&1 ) || { echo \"$out\" | tail -20; exit 43; }; %s" % (_posix(FORMAL), lock, runs))
    #   命令行可能很长(一次跑上百次):写成脚本文件再交给 bash
    tmp = tempfile.mkdtemp(prefix="dsebnb_run_")
    try:
        sp = os.path.join(tmp, "run.sh")
        with open(sp, "w", encoding="utf-8", newline="\n") as f:
            f.write(script + "\n")
        run = (["wsl", "-e", "bash", "-l", _posix(sp)] if os.name == "nt" else ["bash", "-l", sp])
        r = subprocess.run(run, capture_output=True, text=True, encoding="utf-8", errors="replace")
    finally:
        shutil.rmtree(tmp, ignore_errors=True)
    out = ((r.stdout or "") + (r.stderr or ""))
    if r.returncode in (41, 42, 43):
        return None, {41: "formal/ not found", 42: "no lake in WSL", 43: "formal/ does not build"}[r.returncode] + "\n" + out
    parts = out.split(mark)[1:]
    return [(p.strip(), parse_bnb(p)) for p in parts], None


def bnb_select(model, rtl=None, with_cuts=True, rules=()):
    """B&B 选择(冷启动,整张表穷举对照)。返回 dict:default(build 的选择)、bnb(dsebnb 的选择)、cuts、报告。"""
    text, sel = build(model)
    cuts = failure_cuts(model) if with_cuts else []
    rtl = rtl or rtl_hash()
    tmp = tempfile.mkdtemp(prefix="dsebnb_")
    try:
        argvs = []
        for nm, cs in [("with_cuts", cuts)] + ([("no_cuts", [])] if cuts else []):
            p = os.path.join(tmp, nm + ".txt")
            with open(p, "w", encoding="utf-8", newline="\n") as f:
                f.write(bnb_input(text, rtl, rules, cs))
            argvs.append([_posix(p)])
        res, why = run_bnb_many(argvs)
    finally:
        shutil.rmtree(tmp, ignore_errors=True)
    out = {"default": sel["chosen"], "cuts": [n for n, _b in cuts], "error": why, "runs": res}
    return out


def bnb_lines(model):
    """dse.py --dse-mode bnb 的报告一节。"""
    r = bnb_select(model)
    lines = ["== 分支定界(--dse-mode bnb;formal/DseBnbMain.lean,定理在 formal/AivadoFormal/DseBnb.lean) =="]
    if r["runs"] is None:
        return lines + ["  没跑成:%s" % r["error"]]
    d = r["default"]
    lines.append("  缺省 DSE 的选择:第 %s 条  %s×%s  缓存 %s  读通路 %s  目标值 %s" % (
        d["index"], d["tout"], d["tin"], d["buf"], "/".join(str(v) for v in d["read_path"].values()), d["objective_value"]))
    names = ["加冲突割(%s)" % ", ".join(r["cuts"])] if r["cuts"] else ["不加冲突割(这张层表没有登记的时序失败)"]
    if r["cuts"]:
        names.append("不加冲突割")
    for nm, (_rep, p) in zip(names, r["runs"]):
        pk, cold, ex = p.get("pick", {}), p.get("cold", {}), p.get("exhaustive", {})
        dom = p.get("domain_enum", {})
        lines.append("  %s:第 %s 条  %s×%s  缓存 %s  方案 %s  MX 档(W 行)%s  读通路 %s  目标值 %s" % (
            nm, pk.get("idx"), pk.get("tout"), pk.get("tin"), pk.get("buf"), pk.get("cand"), pk.get("tier"),
            pk.get("rd"), pk.get("value")))
        lines.append("    证书 valid=%s  和整张表穷举同一个 = %s  和缺省同一个 = %s  定义域 %s 点  合法 %s  "
                     "搜索算了 %s 次单层代价、检查 %s 次(穷举 %s 次)" % (
                         cold.get("valid"), ex.get("exact_opt"), str(str(pk.get("idx")) == str(d["index"])).lower(),
                         dom.get("points"), cold.get("legal"), cold.get("search_evals"), cold.get("check_evals"),
                         ex.get("evals")))
    lines.append("  说明:冲突割来自 %s(已知时序不过的配置);RTL 版本哈希 = src/ 的内容哈希。" % BNB_FAILURES)
    return lines


def main(argv):
    try:
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    except (AttributeError, ValueError):
        pass
    args = [a for a in argv if not a.startswith("--")]
    if not args:
        print(__doc__)
        return 2
    if "--verify" in argv:
        ok, msg = verify_project(args[0])
        print(msg)
        return 0 if ok else 1
    m = dse._load_spec(dse.resolve_net_arg(args[0]), "layer table", expect=None)
    if "--check" in argv:
        _text, sel, v = check_model(m)
        print(v["report"])
        print("status=%s level=%s checker_version=%s" % (v["status"], v["level"], v["checker_version"][:16]))
        return 0 if v["status"] == "pass" else 1
    text, sel = build(m)
    if len(args) > 1:
        write(args[1], text, sel)
        print("写 %s 和 %s" % (os.path.join(args[1], CERT_NAME), os.path.join(args[1], TABLE_REL)))
    else:
        sys.stdout.write(text)
    return 0


if __name__ == "__main__":
    import os as _os, sys as _sys
    _sys.path.insert(0, _os.path.join(_os.path.dirname(_os.path.dirname(_os.path.abspath(__file__))), "scripts"))
    import aivado_io
    aivado_io.usage_if_help(__doc__, __file__)   # -h / --help:只印用法,不开跑
    sys.exit(main(sys.argv[1:]))
