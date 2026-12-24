#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""check_strict_assurance.py —— DSE 选择证书 + Lean 独立检查器(严格模式)在交付清单上跑一遍,外加反向对照(改进清单 §22 第 51 条)。

    python scripts/check_strict_assurance.py           # check_all 的 strict-assurance
    python scripts/check_strict_assurance.py --quick   # 不跑端到端的 generate(省二三十秒)

① 每份交付清单(models/deploy/*.json,和 scripts/check_contracts.py 同一张对照表;研究用的变体跳过)的模型:
   models/selection_cert.py 写候选表,`lake exe dsecert` 检查,全部必须 PASS。保证分两级(名字到处一样):
   cost-checked(A 级:Lean 重算每一项代价、预算、合法性和选择)—— 严格模式缺省只收这一级;
   trusted-cost(B 级:Lean 查定义域(含 MX 档)、合法性、选择规则;没建模的代价项(MX 档记录的代价、请求目标的目标值)
   取表里的,合同逐项列出和 sha256)—— `--strict-assurance=trusted-cost` 才收。
   Python 一侧预言的级别和信任条数(selection_cert.assurance_of,写进合同的那份)必须和 Lean 印的逐份相同。
② 反向对照(都在 full 的模型上,每一条都必须被查出来 = FAIL):
   删掉一条合法候选、加一条假的、改一条建了模的代价(目标值 / C_LUTeq / INT4 权重档的目标值)、翻一个合法性标记、
   改声称的选择、改生成用的缓存、改登记表里的 δ。
③ trusted-cost 的表(Qwen 的请求目标、GPT-2 的 MX 方案):改信任的代价项(Qwen 任一条的目标值、GPT-2 MX 档记录的
   目标值 / 预算标记)—— **查不出来**(level = trusted-cost,合同里写明信任了这些),照实印出来;
   同一份表上 B 级查的东西必须查得出来:删一个定义域点、加一个定义域外的点、翻 MX 档的标定(W 行)、翻 MX 记录的读口、
   改 GPT-2 不用 MX 的记录的目标值(层表全建模,Lean 重算)、翻合法性标记。
   另有一条(2026-12-10,审稿意见 P01):把登记表 `conv.wt_group` 拒掉的点(VGG-16 32×64、64 KB 缓存、int4w:
   512 通道的一组 73,728 B ≥ 65,536 B)照样子插回表里 —— 必须被查出来,而且报的是登记表(registry:),不只是「表里多出」。
⑤ 候选域(Python 一侧):VGG-16 的 unified_best 不再有违反 `conv.wt_group` 的记录 —— 32×64 + 64 KB(int8 / int4w)、
   32×64 + 128 KB + int8(147,456 B ≥ 131,072 B)在 refused 里、不在 recs 里;32×64 + 128 KB + int4w(打包后 73,728 B)
   仍在候选域里;全部记录在登记表 layer:conv 各项上求值都为真。
④ 端到端:`aivado generate resnet20 … --strict-assurance` 生成、证书和保证合同里有检查结论(level = cost-checked)、
   `--verify` 重查通过、`check_contracts.py --verify` 过(改候选表报 ⑥);
   `aivado generate gpt2_small … --strict-assurance` 拒绝(只到 trusted-cost),目标目录里什么都没写;
   `… --strict-assurance=trusted-cost` 生成,合同 level = trusted-cost、列出信任的代价项,`check_contracts.py --verify` 过。
没有 WSL / lake → 退出 2(SKIP)。
"""
import json
import os
import shutil
import subprocess
import sys
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(ROOT, "models"))
sys.path.insert(0, os.path.join(ROOT, "scripts"))


def _lines(text):
    return text.rstrip("\n").split("\n")


def _join(ls):
    return "\n".join(ls) + "\n"


def _x(ls):
    """X 行 → (行号, 字段列表)。字段:0 序号 1 Tout 2 Tin 3 缓存 4 方案 5 档 6 用MX 7 MX读口 8 平台 9 GEMM 10 卷积
    11 目标值 12 C_LUTeq×4 13 预算 14 放不下 15 标定 16 格式 17 selectable 18 sel_all"""
    return [(i, l.split()[1:]) for i, l in enumerate(ls) if l.startswith("X ")]


def _set(ls, i, f, val):
    w = ls[i].split()
    w[1 + f] = str(val)
    ls[i] = " ".join(w)


def _claim(ls):
    a = next(l for l in ls if l.startswith("A ")).split()
    return int(a[1]), int(a[2])


def controls(text_full, text_w4, text_unmod_req, text_unmod_mx):
    """反向对照:[(名字, 改过的表, 期望 FAIL?)]。"""
    out = []
    ls0 = _lines(text_full)
    best, _ = _claim(ls0)
    xs = _x(ls0)
    legal = [(i, f) for i, f in xs if f[17] == "1" and int(f[0]) != best]
    illegal = [(i, f) for i, f in xs if f[17] == "0" and f[13] == "1" and f[14] == "0"]
    #   1 删一条合法候选(没被选中的)
    ls = list(ls0)
    del ls[legal[0][0]]
    out.append(("drop a legal candidate (#%s)" % legal[0][1][0], _join(ls), True))
    #   2 加一条假的:定义域外的缓存档(2 MB),目标值 1 拍,声称选它
    ls = list(ls0)
    f = list(legal[0][1])
    f[0], f[3], f[11] = str(len(xs)), "2097152", "1"
    last = max(i for i, _ in xs)
    ls.insert(last + 1, "X " + " ".join(f))
    ai = next(i for i, l in enumerate(ls) if l.startswith("A "))
    ls[ai] = "A %d %d" % (len(xs), len(xs))
    out.append(("add a fake candidate outside the domain (2 MB buffer, 1 cycle, claimed as the choice)", _join(ls), True))
    #   3 改建了模的代价
    ls = list(ls0)
    _set(ls, legal[1][0], 11, int(legal[1][1][11]) + 1)
    out.append(("modeled cost: objective value of #%s + 1 cycle" % legal[1][1][0], _join(ls), True))
    ls = list(ls0)
    lq = next((i, f) for i, f in legal if f[12] != "-1")          # C_LUTeq 有数的一条(-1 = 没标定,记成无穷大)
    _set(ls, lq[0], 12, int(lq[1][12]) - 4)
    out.append(("modeled cost: C_LUTeq of #%s - 1 LUT" % lq[1][0], _join(ls), True))
    ls = list(ls0)
    ci = next(i for i, f in xs if int(f[0]) == best)
    _set(ls, ci, 11, int(_x(ls0)[[j for j, (i, _f) in enumerate(xs) if i == ci][0]][1][11]) * 2)
    out.append(("modeled cost: the chosen record's objective value x 2 (choice claim unchanged)", _join(ls), True))
    #   INT4 权重档(VGG-16 的 int4w 方案)
    lw = _lines(text_w4)
    xw = [(i, f) for i, f in _x(lw) if f[4] == "1"]
    _set(lw, xw[0][0], 11, int(xw[0][1][11]) - 1)
    out.append(("modeled cost: an int4w (W4A8) record's objective value - 1 cycle (VGG-16)", _join(lw), True))
    #   4 翻合法性标记
    ls = list(ls0)
    _set(ls, illegal[0][0], 17, 1)
    out.append(("legality flag: selectable 0 -> 1 on #%s (read path %s/%s/%s)" % (
        illegal[0][1][0], illegal[0][1][8], illegal[0][1][9], illegal[0][1][10]), _join(ls), True))
    ls = list(ls0)
    _set(ls, legal[0][0], 13, 0)
    out.append(("budget flag: fits 1 -> 0 on #%s" % legal[0][1][0], _join(ls), True))
    #   5 改声称的选择 / 生成用的缓存 / 登记表
    ls = list(ls0)
    ls[next(i for i, l in enumerate(ls) if l.startswith("A "))] = "A %s %s" % (legal[0][1][0], legal[0][1][0])
    out.append(("claimed choice replaced by another legal record", _join(ls), True))
    ls = list(ls0)
    ui = next(i for i, l in enumerate(ls) if l.startswith("U "))
    u = ls[ui].split()
    u[3] = "1048576" if u[3] != "1048576" else "524288"
    ls[ui] = " ".join(u)
    out.append(("build buffer in the certificate changed", _join(ls), True))
    ls = [l.replace("R mg=0.03 ", "R mg=0.05 ") if l.startswith("R ") else l for l in ls0]
    out.append(("platform registry: delta 0.03 -> 0.05", _join(ls), True))
    #   登记表拒掉的点插回去(VGG-16:32×64、128 KB、int4w 的一条照抄,缓存改成 64 KB —— conv.wt_group 不满足)
    lw = _lines(text_w4)
    xw = _x(lw)
    w4 = next(int(l.split()[1]) for l in lw if l.startswith("K ") and "4" in l.split()[3:])     # int4w 方案的号
    src = next((i, f) for i, f in xw if f[1:5] == ["32", "64", "131072", str(w4)])
    f = list(src[1])
    f[0], f[3] = str(len(xw)), "65536"
    lw.insert(max(i for i, _ in xw) + 1, "X " + " ".join(f))
    out.append(("registry: re-insert a conv.wt_group-refused point (VGG-16 32x64, 64 KB, int4w)", _join(lw), True))
    #   6 trusted-cost 的表:信任的代价项查不出来(照实说,合同里写明了);B 级查的东西照样查得出来
    for tag, t in (("Qwen2.5-0.5B, request objective", text_unmod_req), ("GPT-2, MX precision plan", text_unmod_mx)):
        lu0 = _lines(t)
        bu, _ = _claim(lu0)
        xu = _x(lu0)
        mxr = [(i, f) for i, f in xu if f[5] != "-1"]
        plain = [(i, f) for i, f in xu if f[5] == "-1" and int(f[0]) != bu and f[17] == "1"]
        req = tag.startswith("Qwen")
        #   信任的:Qwen 任一条的目标值;两份表 MX 档记录的目标值、预算标记
        tv = plain[0] if req else mxr[0]
        lu = list(lu0)
        _set(lu, tv[0], 11, int(tv[1][11]) + 12345)
        out.append(("TRUSTED cost (%s): objective value of %s#%s + 12345 cycles" % (tag, "" if req else "MX-tier record ",
                                                                                     tv[1][0]), _join(lu), False))
        if req:
            lu = list(lu0)
            ci = next(i for i, f in xu if int(f[0]) == bu)
            _set(lu, ci, 11, int(next(f for i, f in xu if i == ci)[11]) * 9 // 10)
            out.append(("TRUSTED cost (%s): the chosen record 10%% cheaper" % tag, _join(lu), False))
        lu = list(lu0)
        _set(lu, mxr[0][0], 13, 1 - int(mxr[0][1][13]))
        #   改成「放不下」时,合法性两列(selectable / sel_all)跟着改成 0:前后自洽的篡改才是在测「预算标记是信任项」。
        #     不跟着改,Lean 从预算标记重推合法性会对不上 —— 查出来的是合法性不自洽,不是预算本身(2026-12-16:mx_tiers 修了以后
        #     第一条 MX 记录成了 8×8 下可选的那条,这个对照就这样被顺带查出来)
        if int(mxr[0][1][13]) == 1:
            _set(lu, mxr[0][0], 17, 0)
            _set(lu, mxr[0][0], 18, 0)
        out.append(("TRUSTED cost (%s): budget flag of MX-tier record #%s flipped" % (tag, mxr[0][1][0]), _join(lu), False))
        #   B 级查的
        lu = list(lu0)
        del lu[plain[1][0]]
        out.append(("trusted-cost domain (%s): drop candidate #%s" % (tag, plain[1][1][0]), _join(lu), True))
        lu = list(lu0)
        f = list(plain[1][1])
        f[0], f[3] = str(len(xu)), "2097152"
        lu.insert(max(i for i, _ in xu) + 1, "X " + " ".join(f))
        out.append(("trusted-cost domain (%s): add a point outside the domain (2 MB buffer)" % tag, _join(lu), True))
        lu = list(lu0)
        wi = next(i for i, l in enumerate(lu) if l.startswith("W ") and l.split()[1] == mxr[0][1][5])
        w = lu[wi].split()
        w[4] = "0" if w[4] == "1" else "1"
        lu[wi] = " ".join(w)
        out.append(("trusted-cost MX tier (%s): calibration flag of tier %s flipped in the tier table" % (tag, w[1]),
                    _join(lu), True))
        lu = list(lu0)
        _set(lu, mxr[0][0], 7, 512 if mxr[0][1][7] == "256" else 256)
        out.append(("trusted-cost MX tier (%s): read port of MX record #%s flipped" % (tag, mxr[0][1][0]), _join(lu), True))
        if not req:
            lu = list(lu0)
            _set(lu, plain[2][0], 11, int(plain[2][1][11]) + 1)
            out.append(("trusted-cost re-derived (%s): objective value of non-MX record #%s + 1 cycle" % (tag, plain[2][1][0]),
                        _join(lu), True))
        ill = [(i, f) for i, f in xu if f[17] == "0" and f[13] == "1" and f[14] == "0" and f[15] == "1" and f[16] == "1"]
        if ill:
            lu = list(lu0)
            _set(lu, ill[0][0], 17, 1)
            out.append(("trusted-cost legality flag (%s): selectable 0 -> 1 on #%s" % (tag, ill[0][1][0]), _join(lu), True))
    return out


def domain_negative(vgg):
    """⑤:VGG-16(交付清单的规格,两个精度方案 int8 / int4w)的候选域。返回问题列表。"""
    import contextlib
    import io
    import dse
    import premise_check as pc
    with contextlib.redirect_stdout(io.StringIO()):
        ub = dse.unified_best(vgg, [{"layer": l} for l in vgg["layers"]])
    plan = ub["precision"]
    ci = {(c["assign"] or {}).get("conv", "int8"): i for i, c in enumerate(plan["cands"])}
    keys = {(r["tout"], r["tin"], r["buf"], plan["cands"].index(r["cand"])) for r in ub["recs"]}
    ref = {(x["tout"], x["tin"], x["buf"], x["cand"]): x["ids"] for x in ub["refused"]}
    probs = []
    for k, want_in in (((32, 64, 65536, ci["int8"]), False), ((32, 64, 65536, ci["int4w"]), False),
                       ((32, 64, 131072, ci["int8"]), False), ((32, 64, 131072, ci["int4w"]), True)):
        if (k in keys) != want_in or (not want_in and "conv.wt_group" not in ref.get(k, [])):
            probs.append("⑤ 候选域:%r 应该%s候选域里" % (k, "在" if want_in else "不在(refused 里记 conv.wt_group)"))
    ev = dse._Evaluator(vgg, dse.objective_of(vgg))
    nv = sum(1 for r in ub["recs"] if pc.dse_candidate_violations(
        vgg, r["tout"], r["tin"], r["buf"], dse.cand_wt_bits(vgg, ev, r["cand"]["assign"])))
    if nv:
        probs.append("⑤ 候选域:%d 条记录违反登记表 layer:conv" % nv)
    print("⑤ 候选域(Python):VGG-16 %d 条记录、%d 个点被登记表拒掉(conv.wt_group);32×64 + 64 KB 和 128 KB + int8 不在、"
          "128 KB + int4w 在;记录违反 layer:conv 的 %d 条 —— %s" % (len(ub["recs"]), len(ref), nv, "对" if not probs else "不对"))
    return probs


def main():
    try:
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    except (AttributeError, ValueError):
        pass
    quick = "--quick" in sys.argv[1:]
    import check_contracts as cc
    import selection_cert as sc
    #   ① 交付清单
    specs, names = [], []
    for name, spec, why in cc.manifests():
        if spec is None:
            continue
        k = json.dumps(spec, sort_keys=True)
        for j, s in enumerate(specs):
            if s == k:
                names[j].append(name)
                break
        else:
            specs.append(k)
            names.append([name])
    texts = [sc.build(json.loads(k))[0] for k in specs]
    by = {n[0]: t for n, t in zip(names, texts)}
    ctl = controls(by["resnet20"], by["vgg16"], by["qwen05b"], by["gpt2_small"])
    res = sc.check_texts(texts + [t for _, t, _ in ctl])
    if all(r["status"] == "unavailable" for r in res):
        print("SKIP: Lean 检查器不在(%s)" % res[0]["report"].splitlines()[0])
        return 2
    bad = []
    lev = {sc.LEVEL_A: [], sc.LEVEL_B: []}
    print("① 交付清单(%d 份,%d 个不同的模型规格)" % (sum(len(n) for n in names), len(specs)))
    for n, t, r in zip(names, texts, res[:len(specs)]):
        pr = sc.assurance_of(t, {"table_sha256": ""})
        tv = {x["term"]: x["records"] for x in pr["trusted_cost_terms"]}
        want = {"value": (tv.get("objective value", 0), pr["candidates"]),
                "area": (tv.get("budget flag and C_LUTeq of MX-tier records", 0), pr["candidates"])}
        lev.setdefault(r["level"], []).extend(n)
        print("   %-48s %-5s level=%-12s trusted value=%s area=%s" % (
            ", ".join(n), r["status"], r["level"], "%d/%d" % r["trusted_terms"]["value"] if r["trusted_terms"] else "?",
            "%d/%d" % r["trusted_terms"]["area"] if r["trusted_terms"] else "?"))
        if r["status"] != "pass":
            bad.append("%s: %s" % (n[0], r["report"][-800:]))
        if r["level"] != pr["level"] or r["trusted_terms"] != want:
            bad.append("%s: Lean level=%s trusted=%r,Python(assurance_of,写进合同的)level=%s trusted=%r" % (
                n[0], r["level"], r["trusted_terms"], pr["level"], want))
    print("   %s(A 级,严格模式缺省收):%d 份:%s" % (sc.LEVEL_A, len(lev[sc.LEVEL_A]), ", ".join(lev[sc.LEVEL_A])))
    print("   %s(B 级,--strict-assurance=trusted-cost 才收):%d 份:%s" % (sc.LEVEL_B, len(lev[sc.LEVEL_B]),
                                                                       ", ".join(lev[sc.LEVEL_B])))
    print("   Python 预言的级别和信任条数与 Lean 印的逐份相同:%s" % ("是" if not any("Python(assurance_of" in b for b in bad) else "否"))
    print("② ③ 反向对照")
    for (nm, _t, want_fail), r in zip(ctl, res[len(specs):]):
        caught = r["status"] == "fail"
        first = next((l.strip() for l in r["report"].splitlines() if l.startswith("  ✗")), "")
        if want_fail:
            print("   %-8s %s%s" % ("caught" if caught else "MISSED", nm, ("  [" + first[:110] + "]") if first else ""))
            if not caught:
                bad.append("对照没查出来:" + nm)
            elif nm.startswith("registry:") and not first.startswith("✗ registry:"):
                bad.append("登记表拒掉的点插回去,报的不是 registry:" + first)
        else:
            print("   %-10s %s (level=%s;合同里列为信任的代价项)" % ("caught" if caught else "NOT caught", nm, r["level"]))
            if caught or r["level"] != sc.LEVEL_B:
                bad.append("信任代价项的对照结果变了(文档要改):" + nm)
    #   ⑤ 候选域(Python 一侧):conv.wt_group 拒掉的点不在 unified_best 的记录里
    bad += domain_negative(json.loads(specs[[n[0] for n in names].index("vgg16")]))
    #   ④ 端到端
    if not quick:
        tmp = tempfile.mkdtemp(prefix="strict_gen_")
        try:
            d = os.path.join(tmp, "r20")
            r = subprocess.run([sys.executable, os.path.join(ROOT, "aivado.py"), "generate", "resnet20", d, "--strict-assurance"],
                               capture_output=True, text=True, encoding="utf-8", errors="replace")
            ok = r.returncode == 0 and os.path.exists(os.path.join(d, sc.CERT_NAME))
            if ok:
                cert = json.load(open(os.path.join(d, sc.CERT_NAME), encoding="utf-8"))
                con = json.load(open(os.path.join(d, "assurance_contract.json"), encoding="utf-8"))
                ok = ((cert.get("check") or {}).get("status") == "pass" and con.get("selection_check", {}).get("level") == sc.LEVEL_A
                      and con.get("selection_assurance", {}).get("level") == sc.LEVEL_A and sc.verify_project(d)[0])
            print("④ generate resnet20 --strict-assurance:%s(证书 check = pass、合同 selection_check、--verify 重查)"
                  % ("通过" if ok else "不对"))
            if not ok:
                bad.append("strict generate resnet20:\n" + (r.stdout + r.stderr)[-1500:])
            else:
                #   合同 v3 的复核(check_contracts.py --verify)也要过,并且改了候选表要报 ⑥
                import check_contracts
                probs = check_contracts.verify(d)
                with open(os.path.join(d, sc.TABLE_REL), "ab") as f:
                    f.write(b"\n")
                probs2 = check_contracts.verify(d)
                ok3 = not probs and any(p.startswith("⑥") for p in probs2)
                print("   check_contracts.py --verify:%s(严格模式的合同重算逐字相同;候选表改一个字节报 ⑥)"
                      % ("通过" if ok3 else "不对"))
                if not ok3:
                    bad.append("check_contracts --verify on the strict project: %r / after tamper %r" % (probs, probs2))
            d2 = os.path.join(tmp, "g2")
            r = subprocess.run([sys.executable, os.path.join(ROOT, "aivado.py"), "generate", "gpt2_small", d2, "--strict-assurance"],
                               capture_output=True, text=True, encoding="utf-8", errors="replace")
            ok2 = (r.returncode != 0 and not (os.path.isdir(d2) and os.listdir(d2))
                   and "--strict-assurance=trusted-cost" in (r.stdout + r.stderr))
            print("   generate gpt2_small --strict-assurance:%s(只到 trusted-cost;提示用 --strict-assurance=trusted-cost)"
                  % ("拒绝" if ok2 else "没拒绝 / 没提示"))
            if not ok2:
                bad.append("strict generate gpt2_small 没拒绝:\n" + (r.stdout + r.stderr)[-800:])
            r = subprocess.run([sys.executable, os.path.join(ROOT, "aivado.py"), "generate", "gpt2_small", d2,
                                "--strict-assurance=trusted-cost"],
                               capture_output=True, text=True, encoding="utf-8", errors="replace")
            ok4 = r.returncode == 0 and os.path.exists(os.path.join(d2, "assurance_contract.json"))
            if ok4:
                import check_contracts
                con = json.load(open(os.path.join(d2, "assurance_contract.json"), encoding="utf-8"))
                sa = con.get("selection_assurance", {})
                probs = check_contracts.verify(d2)
                ok4 = (con.get("selection_check", {}).get("level") == sc.LEVEL_B and sa.get("level") == sc.LEVEL_B
                       and len(sa.get("trusted_cost_terms") or []) == 2 and not probs)
            print("   generate gpt2_small --strict-assurance=trusted-cost:%s(合同 level = trusted-cost、两项信任的代价项带 sha256、"
                  "check_contracts.py --verify 过)" % ("通过" if ok4 else "不对"))
            if not ok4:
                bad.append("strict=trusted-cost generate gpt2_small:\n" + (r.stdout + r.stderr)[-1500:])
        finally:
            shutil.rmtree(tmp, ignore_errors=True)
    for b in bad:
        print("FAIL " + b)
    print("PASS" if not bad else "FAIL")
    return 0 if not bad else 1


if __name__ == "__main__":
    import aivado_io
    aivado_io.usage_if_help(__doc__, __file__)   # -h / --help:只印用法,不开跑
    sys.exit(main())
