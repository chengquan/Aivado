#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""check_second_gen.py —— 第二个生成器上的前提登记表,和 Aivado 自己的那份分开查。主案例是 FlexiGen
(KULeuven-MICAS/snax_cluster b999090b 的 VersaCore 空间阵列),另有一个先做的 hls4ml 1.3.1 Dense 层。

    python scripts/check_second_gen.py

FlexiGen:
  · Lean:`lake build flexigenprem`(`#check_flexigen_cover` / `#gen_flexigen_admissible`)要过,
    `lake exe flexigenprem [--cover|--sound]` == 入库的 formal/secondgen/flexigen_premise{s,_cover,_sound}.json;
  · formal/secondgen/flexigen_versacore.py 的扫描 == flexigen_sweep.json(FlexiGen 接受而登记表拒绝的全是 Dw > Cw);
  · flexigen_results.json(在 FlexiGen 自己的 sbt 工程里跑出来的,这里不重跑):展开网格上 FlexiGen 的 require 和转写逐个相同,
    C 16 位 / D 32 位的 hjson 能解析、展开;chiseltest(treadle 和 Verilator)里 Cw < Dw 的那例输出错、其余对;
  · flexigen_shipped.json(snax_cluster 自带的 VersaCore 配置)重新按登记表求值,判定不变;
  · 第 65 条的对照记录(flexigen_compare.json:断言 / 随机差分 / 登记表;flexigen_evolution.json:定理演化场景),
    只核对记录的一致性,sbt 和 Lean 场景不在这里重跑(见 check_flexigen_compare);
  · 第 73 条的作业层记录(flexigen_job.json:运行期前提的 chiseltest / 随机差分;flexigen_contract.json:每份自带配置的合同),
    同样只核对一致性(见 check_flexigen_job)。
hls4ml:

  · Lean:`lake build hls4mlprem` 时 formal/AivadoFormal/SecondGen/Hls4mlPremises.lean 的 `#check_hls4ml_cover`
    (假设完备性)和 `#gen_hls4ml_admissible`(生成并交内核检查 Admissible_T / registry_sound)要过;
    `lake exe hls4mlprem [--cover|--sound]` 的输出必须和入库的 formal/secondgen/hls4ml_premise{s,_cover,_sound}.json 逐字相同。
  · 扫描 + hls4ml 自己的 RF 选择步骤(set_closest_reuse_factor)对登记表:formal/secondgen/hls4ml_dense.py 重新跑一遍(纯 Python,不需要 hls4ml),结果必须等于入库的 sweep_results.json;
    另外核对两条和定理对应的数:hls4ml 接受的 RF 登记表一个不拒(定理 hls_valid_rf_fold),登记表接受的 RF 模拟全对。
  · formal/secondgen/csim_results.json(hls4ml 真的 C-sim,hls4ml_csim.py 在装了 hls4ml 的环境里跑出来,这里不重跑)
    的几条结论还成立:RF 检查的转写和真的函数逐项相同、accum 推断的转写相同、缺省 accum 的 C-sim 结果错。
FINN(p7-finn 分支的移植,2026-12-16 带进来):`lake build finnprem` 要过(`#check_finn_cover` / `#gen_finn_admissible`),
  `lake exe finnprem [--cover|--sound]` == 入库的 formal/secondgen/finn/finn_premise{s,_cover,_sound}.json;移植验证
  (formal/secondgen/finn/portval/)要装 FINN,这里不重跑。
Lean 在 WSL 里(和 check_premises.py 一样);没有时只做扫描那部分,结果印 SKIP(退出 2)。
"""
import json
import os
import shutil
import subprocess
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
FORMAL = os.path.join(ROOT, "formal")
SG = os.path.join(FORMAL, "secondgen")
OUTS = tuple((exe, a, "%s_%s.json" % (stem, f)) for exe, stem in (("hls4mlprem", "hls4ml"), ("flexigenprem", "flexigen"),
                                                                   ("finnprem", "finn/finn"))
             for a, f in (("", "premises"), ("--cover", "premise_cover"), ("--sound", "premise_sound")))
SEP = "=====second-gen-sep====="


def _posix(p):
    if os.name != "nt":
        return p
    p = os.path.abspath(p)
    return "/mnt/" + p[0].lower() + p[2:].replace("\\", "/")


def _norm(s):
    return s.replace("\r\n", "\n").strip("\r\n") + "\n"


def lean():
    if os.name == "nt" and not shutil.which("wsl"):
        return "skip", "没有 WSL"
    if os.name != "nt" and not shutil.which("bash"):
        return "skip", "没有 bash"
    runs = (" && echo '%s' && " % SEP).join("lake exe %s %s" % (exe, a) for exe, a, _ in OUTS)
    script = ("source ~/.elan/env 2>/dev/null; cd '%s' || exit 1; command -v lake >/dev/null || exit 42; "
              "lake build hls4mlprem flexigenprem finnprem >/tmp/hls4mlprem_build.$$ 2>&1 || { grep -E '^error' -A8 /tmp/hls4mlprem_build.$$ "
              "| head -40; rm -f /tmp/hls4mlprem_build.$$; exit 43; }; rm -f /tmp/hls4mlprem_build.$$; %s"
              % (_posix(FORMAL), runs))
    run = (["wsl", "-e", "bash", "-lc", script] if os.name == "nt" else ["bash", "-lc", script])
    r = subprocess.run(run, capture_output=True, encoding="utf-8", errors="replace")
    if r.returncode == 42:
        return "skip", "找不到 lake"
    if r.returncode != 0:
        return "fail", "lake build / exe hls4mlprem / flexigenprem 失败(退出码 %d):\n%s%s" % (r.returncode, r.stdout[-3000:], r.stderr[-2000:])
    parts = r.stdout.split(SEP)
    if len(parts) != len(OUTS):
        return "fail", "lake exe hls4mlprem / flexigenprem 输出段数不对"
    return "ok", parts


def check_flexigen():
    sys.path.insert(0, SG)
    import flexigen_versacore as fv
    bad = 0
    res = {"registry": "formal/secondgen/flexigen_premises.json", "sweep": fv.sweep()}
    want = json.load(open(os.path.join(SG, "flexigen_sweep.json"), encoding="utf-8"))
    if json.loads(json.dumps(res)) != want:
        print("FAIL: flexigen_versacore.py 的扫描和 formal/secondgen/flexigen_sweep.json 不一样"
              "(重新生成:python formal/secondgen/flexigen_versacore.py --json > formal/secondgen/flexigen_sweep.json)")
        bad += 1
    c, s = res["sweep"]["counts"], res["sweep"]["simulation"]
    if set(c["tool_acc_reg_rej_by"]) - {"versacore.acc_width"} or s["registry_accept_wrong"]:
        print("FAIL: FlexiGen 接受、登记表拒绝的里有 acc_width 以外的原因,或登记表接受的模拟出错 %s" % c)
        bad += 1
    print("FlexiGen 扫描:%d 个配置,FlexiGen 接受 %d,登记表接受 %d,FlexiGen 接受而登记表拒绝 %d(Dw > Cw;模拟 %d 个错 %d 个),"
          "登记表接受而 FlexiGen 拒绝 %d(乘法器数不是 2 的幂)"
          % (c["configs"], c["tool_accept"], c["registry_accept"], c["tool_acc_reg_rej"], s["tool_acc_reg_rej_sim"],
             s["tool_acc_reg_rej_wrong"], c["tool_rej_reg_acc"]))
    fr = json.load(open(os.path.join(SG, "flexigen_results.json"), encoding="utf-8"))
    g = fv.elab_grid_rows(fr["elab_grid"])
    probs = []
    if g["transcription_differs"] or g["configs"] == 0:
        probs.append("展开网格:转写和 FlexiGen 的 require 不一致 %s" % g)
    if not fr.get("hjson_c16_d32"):
        probs.append("没有 C 16 / D 32 的 hjson 展开记录")
    tests = fr["array_tests"]
    for t in tests:
        if t["match"] != (t["dw"] <= t["cw"] or t["case"].endswith("nonneg")):
            probs.append("chiseltest %s/%s 的结果和登记表的判定对不上" % (t["backend"], t["case"]))
    if {t["backend"] for t in tests} != {"treadle", "verilator"}:
        probs.append("chiseltest 记录缺后端 %s" % sorted({t["backend"] for t in tests}))
    shipped = json.load(open(os.path.join(SG, "flexigen_shipped.json"), encoding="utf-8"))
    for r in shipped:
        mu, ku, nu = r["shape"]
        if fv.check(fv.env_of(mu, ku, nu, r["p"], r["c_w"], r["d_w"], r.get("s_cd"), r.get("d_arr"))) != r["registry"]:
            probs.append("交付配置 %s 的登记表判定变了" % r["cfg"])
    for p in probs:
        print("FAIL: FlexiGen:" + p)
    if not probs:
        print("FlexiGen(%s):展开网格 %d 个配置 FlexiGen 接受 %d、转写逐个相同,其中登记表拒绝 %d;chiseltest %d 例和判定一致;"
              "自带配置 %d 个形状全过" % (fr["flexigen"]["commit"][:8], g["configs"], g["flexigen_accept"],
                                    g["flexigen_accept_registry_reject"], len(tests), len(shipped)))
    return bad + len(probs) + check_flexigen_compare() + check_flexigen_job()


def check_flexigen_compare():
    """改进清单第 65 条的两份记录(不重跑 sbt / Lean,约 1 s):
    flexigen_compare.json —— 断言计数重算相同;chiseltest 的每次模拟输出 == Lean 同义的 Python 模型;登记表接受的模拟没有错的;
    typical 空间(Cw = Dw)一个错都没有;flexigen_evolution.json —— 每个演化场景的编译结果和期望相同。"""
    import flexigen_compare as fc
    probs = []
    cmp_ = json.load(open(os.path.join(SG, "flexigen_compare.json"), encoding="utf-8"))
    st, ch = cmp_["static"], cmp_["chiseltest"]
    if fc.assertion_counts() != st["assertions"]:
        probs.append("断言计数和 flexigen_compare.py 重算的不同")
    if ch["model_equals_chiseltest"] != ch["simulations"] or ch["model_differs"]:
        probs.append("chiseltest 输出和模型不一致 %s" % ch["model_differs"][:3])
    if ch["registry_accepted_and_wrong"] or ch["per_space"]["typical"]["wrong"]:
        probs.append("登记表接受的模拟出错 %d 次 / typical 空间出错 %d 次"
                     % (ch["registry_accepted_and_wrong"], ch["per_space"]["typical"]["wrong"]))
    evo = json.load(open(os.path.join(SG, "flexigen_evolution.json"), encoding="utf-8"))
    off = [s["id"] for s in evo["scenarios"] if not s["as_expected"]]
    if off or len(evo["scenarios"]) < 9:
        probs.append("演化场景结果和期望不同:%s" % off)
    for p in probs:
        print("FAIL: FlexiGen 对照(第 65 条):" + p)
    if not probs:
        ps = ch["per_space"]
        print("FlexiGen 对照:chiseltest %d 次模拟 == 模型;随机差分在 hw / forge 空间平均 %s / %s 次模拟发现(20 个种子里 %d / %d 个),"
              "typical 空间 %d 个;演化场景 %d 个全按期望" % (
                  ch["simulations"], ps["hw"]["sims_to_detect_mean"], ps["forge"]["sims_to_detect_mean"],
                  ps["hw"]["seeds_detected"], ps["forge"]["seeds_detected"], ps["typical"]["seeds_detected"],
                  len(evo["scenarios"])))
    return len(probs)


def check_flexigen_job():
    """改进清单第 73 条(作业层的运行期前提)的记录,不重跑 sbt(约 1 s):
    flexigen_job.json —— 每个后端 chiseltest 的每个作业 == Lean 同义的 Python 模型;登记表(含运行期义务)接受的作业没有错的;
    typical 空间一个错都没有;FlexiGen 的展开结果(ACCEPT / REJECT)和 versacore.d_serial 的判定相同;FlexiGen 检查表、展开期望重算相同。
    flexigen_contract.json —— 按入库的 Lean 输出和 flexigen_shipped.json 重算相同。"""
    import flexigen_job as fj
    import flexigen_contract as fcon
    probs = []
    job = json.load(open(os.path.join(SG, "flexigen_job.json"), encoding="utf-8"))
    for be, b in job["backends"].items():
        if b["model_equal"] != b["jobs"] or b["model_differs"]:
            probs.append("%s:chiseltest 和模型不一致 %s" % (be, b["model_differs"][:3]))
        if b["accepted_wrong"]:
            probs.append("%s:登记表接受的作业出错 %d 次" % (be, b["accepted_wrong"]))
    for be, sp in job["random"].items():
        t = sp.get("typical")
        if t and t["never"] != t["sessions"]:
            probs.append("%s:typical 空间出错" % be)
    for sid, e in job["elab"].items():
        if (e["flexigen"] == "ACCEPT") != e["registry_accepts"]:
            probs.append("展开 %s:FlexiGen %s,登记表 %s" % (sid, e["flexigen"], e["registry_accepts"]))
    ok, _, _ = fj.check()
    if not ok:
        probs.append("flexigen_job.py 的检查表 / 展开期望和 flexigen_job.json 不同(重跑 analyze)")
    want = json.load(open(os.path.join(SG, "flexigen_contract.json"), encoding="utf-8"))
    if json.loads(json.dumps(fcon.all_contracts(), ensure_ascii=False)) != want:
        probs.append("flexigen_contract.json 和重算的不同(python formal/secondgen/flexigen_contract.py > formal/secondgen/flexigen_contract.json)")
    for p in probs:
        print("FAIL: FlexiGen 作业层(第 73 条):" + p)
    if not probs:
        tr = job["backends"].get("treadle", {})
        mc = job["static"]["monte_carlo"]
        print("FlexiGen 作业层:treadle %d 个作业 == 模型(%s);展开 %d 例和 d_serial 判定相同;Monte Carlo api_zp0 空间 %d/%d 个种子发现,"
              "平均第 %s 个作业;合同 %d 份配置" % (
                  tr.get("jobs", 0), ", ".join("%s %d" % (k, v["jobs"]) for k, v in job["backends"].items() if k != "treadle"),
                  len(job["elab"]), mc["api_zp0"]["detected"], mc["api_zp0"]["seeds"], mc["api_zp0"].get("mean"),
                  len(want["contracts"])))
    return len(probs)


def main():
    try:
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    except (AttributeError, ValueError):
        pass
    bad = 0
    st, out = lean()
    if st == "fail":
        print("FAIL: " + out)
        bad += 1
    elif st == "ok":
        for (exe, arg, name), text in zip(OUTS, out):
            try:
                old = _norm(open(os.path.join(SG, name), encoding="utf-8").read())
            except OSError:
                old = ""
            if old != _norm(text):
                print("FAIL: formal/secondgen/%s 和 lake exe %s %s 的输出不一样" % (name, exe, arg))
                bad += 1
            else:
                print("formal/secondgen/%s == lake exe %s %s" % (name, exe, arg))
        for i in (1, 2, 4, 5):
            print("  %s: %s" % (OUTS[i][2], json.loads(out[i])["summary"]))
    bad += check_flexigen()
    sys.path.insert(0, SG)
    import hls4ml_dense as hd
    res = {"registry": "formal/secondgen/hls4ml_premises.json", "rf": hd.sweep_rf(), "accum": hd.sweep_acc(), "tool_selection": hd.tool_selection()}
    with open(os.path.join(SG, "sweep_results.json"), encoding="utf-8") as f:
        want = json.load(f)
    if json.loads(json.dumps(res)) != want:
        print("FAIL: hls4ml_dense.py 的扫描结果和 formal/secondgen/sweep_results.json 不一样"
              "(重新生成:python formal/secondgen/hls4ml_dense.py --json > formal/secondgen/sweep_results.json)")
        bad += 1
    else:
        print("formal/secondgen/sweep_results.json == hls4ml_dense.py 的扫描")
    c, s = res["rf"]["counts"], res["rf"]["simulation"]
    sel = res["tool_selection"]["counts"]
    if c["tool_acc_reg_rej"] != 0 or s["reg_accept_wrong"] != 0 or sel["chosen_registry_reject"] != 0:
        print("FAIL: hls4ml 接受、登记表拒绝的 RF 有 %d 个;登记表接受、模拟出错的 %d 个;hls4ml 选出、登记表拒绝的 %d 个(都应为 0)"
              % (c["tool_acc_reg_rej"], s["reg_accept_wrong"], sel["chosen_registry_reject"]))
        bad += 1
    print("  RF: %d 个配置,hls4ml 接受 %d,登记表接受 %d,C assert 放行而登记表拒绝 %d(模拟 %d 个全错:%d)"
          % (c["configs"], c["tool_accept"], c["registry_accept"], c["cassert_acc_reg_rej"],
             s["reg_reject_cassert_pass_wrong"] + s["reg_reject_cassert_pass_right"], s["reg_reject_cassert_pass_wrong"]))
    with open(os.path.join(SG, "csim_results.json"), encoding="utf-8") as f:
        cs = json.load(f)
    runs = {r["name"]: r for r in cs["runs"]}
    v = cs["validate_rf_transcription"]
    probs = []
    if v["different"] != 0 or v["compared"] != c["configs"]:
        probs.append("RF 检查的转写和真的 _validate_reuse_factor 不一致 %s" % v)
    if not all(r.get("infer_match") for n, r in runs.items() if n.startswith("infer_")):
        probs.append("accum 'auto' 推断的转写和 hls4ml 不一致")
    if runs["acc_default_model_gran"].get("match") is not False or runs["acc_auto_name_gran"].get("match") is not True:
        probs.append("缺省 accum 的 C-sim 复现不成立")
    if runs["l0_16x64_rf64_accum_default"].get("match") is not False or runs["l0_16x64_rf64_accum_auto"].get("match") is not True:
        probs.append("16→64 层缺省 / auto 累加器的 C-sim 复现不成立")
    w = cs["closest_rf_transcription"]
    if w["different"] != 0 or w["compared"] != c["configs"]:
        probs.append("RF 选择步骤(get_closest_reuse_factor)的转写和真的 hls4ml 不一致 %s" % w)
    if runs["rf_5_2_3_bypass1"].get("match") is not False or not runs["rf_2_3_3_bypass1"].get("aborted"):
        probs.append("RF 绕过检查的 C-sim 复现不成立")
    for p in probs:
        print("FAIL: formal/secondgen/csim_results.json:" + p)
    bad += len(probs)
    if not probs:
        print("formal/secondgen/csim_results.json(hls4ml %s C-sim):转写逐项相同 %d 个 RF、%d 个 accum 推断;复现的错误都在"
              % (cs["hls4ml_version"], v["compared"], sum(1 for n in runs if n.startswith("infer_"))))
    if bad:
        print("FAIL (%d)" % bad)
        return 1
    if st == "skip":
        print("SKIP: %s —— 扫描部分过了,没有重新生成 Lean 输出比对" % out)
        return 2
    print("PASS")
    return 0


if __name__ == "__main__":
    import aivado_io
    aivado_io.usage_if_help(__doc__, __file__)   # -h / --help:只印用法,不开跑
    sys.exit(main())
