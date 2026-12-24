#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""test_perop_tiers.py —— 逐算子档位(改进清单 33)的断言:导出端定档规则 / 生成器 / DSE 联合搜索。

三块,都不跑仿真、不碰 Vivado:
  A. gui/export_project.resolve_tiers(GUI 导出和这里共用一份):全都一样走纯全局档、不传 per-op Tout;
     混合档时不同于全局档的算子才传 Tout,每个有 Tin 旋钮的算子都显式传 Tin;depthwise 不能单独定档;
     Tin 不在 [Tout, 2·Tout] 拦下;matrix ≠ elem / INT8 一族不同档给提示(不拦)。
  B. src/operator/top/gen_acc_top.py:混合档生成的顶层里 elem 例化带 .TOUT(8)、ACC_DW 取最宽算子
     (ACC_DW_TIER 与 override 宽度取大);档位不在 4/8/16/32/64 或 Tin 越界直接报错;无 override 时没有 ACC_DW_TIER。
  C. models/dse.py 的逐算子搜索:面积模型对整加速器 OOC 误差 ≤ 0.5%;
     只有一个版式域的模型(严格约束下)联合 == 一个档(帕累托前沿相同);
     两个域的合成模型(INT8 CNN + FP16 transformer)联合严格更快 —— 证据表的两头各钉一个点。
  D. 导出器(2026-12-10 抽取差分 F1):给了 --defines 的画布,build_stage2.tcl 和 run_sim.sh 带同一套档位宏;defines 里和画布冲突的
     档位宏拒绝、一个文件都不写(命令行退出码 1);每个 models/nets/*.json 的 DSE 导出都不冲突、一个档位宏都不补。
  E. 导出器(F3):只有 depthwise、没有 conv 家族算子时,导出的 rtl/ 里每个 `include 都找得到,CONV_defines.vh 恰好一份。
  F. DSE / generate(F7):钉 rd 不钉 gemm_rows 时不落到 RTL 故意展开失败的 GEMM 两行;钉了 rd=256 + gemm_rows=2 在导出之前拒绝。

退出码:0 = 全过;1 = 有断言失败(逐条打印)。
"""
import contextlib
import glob
import io
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
for p in ("gui", "models", os.path.join("src", "operator", "top"), "scripts"):
    sys.path.insert(0, os.path.join(ROOT, p))

FAILS = []


def check(cond, what):
    print(("  ok    " if cond else "  FAIL  ") + what)
    if not cond:
        FAILS.append(what)


def part_a():
    print("A. resolve_tiers")
    from export_project import resolve_tiers
    keys = ["conv", "convint8", "elem", "matrix", "pool"]
    tier, pt, tin, err, notes = resolve_tiers(keys, {k: 16 for k in keys}, {})
    check((tier, pt, err) == (16, {}, []), "uniform 16 -> global 16, no per-op Tout, no error")
    tier, pt, tin, err, _ = resolve_tiers(keys, {k: 32 for k in keys}, {"convint8": 32, "conv": 64})
    check(tier == 32 and pt == {} and tin == {"conv": 64}, "uniform 32 -> Tin=32 dropped (default), Tin=64 kept")
    t = {"conv": 32, "convint8": 32, "pool": 32, "matrix": 16, "elem": 8}
    tier, pt, tin, err, notes = resolve_tiers(keys, t, {"conv": 32})
    check(tier == 32 and err == [], "mixed: global tier = INT8 anchor (32), no error")
    check(pt == {"matrix": 16, "elem": 8}, "mixed: only ops off the global tier get a per-op Tout (%s)" % pt)
    check(tin == {"conv": 32, "convint8": 32},
          "mixed: every op with a Tin knob (conv / convint8 / convdw) gets an explicit Tin (%s)" % tin)
    check(any("elem" in n and "matrix" in n for n in notes), "mixed: matrix != elem gives a note")
    _, _, _, err, _ = resolve_tiers(["convint8", "depthwise", "elem"], {"convint8": 32, "depthwise": 16, "elem": 16}, {})
    check(len(err) == 1, "depthwise off the global tier -> error")
    _, _, _, err, _ = resolve_tiers(["convint8", "elem"], {"convint8": 16, "elem": 8}, {"convint8": 64})
    check(len(err) == 1, "Tin=64 with Tout=16 -> error")
    _, _, _, err, notes = resolve_tiers(["convint8", "pool"], {"convint8": 32, "pool": 16}, {})
    check(err == [] and any("INT8" in n for n in notes), "INT8 family on two tiers -> note, not an error")


def part_b():
    print("B. gen_acc_top")
    import gen_acc_top as g
    ops = g.ops_from_keys(["conv", "elem", "matrix", "pool"], tout_map={"conv": 32, "elem": 8}, tin_map={"conv": 32})
    v = g.gen(ops, "aivado_acc_flat")
    check("localparam integer ACC_DW_TIER" in v, "mixed top declares ACC_DW_TIER")
    check("ACC_DW = (ACC_DW_TIER > 512) ? ACC_DW_TIER : 512" in v, "ACC_DW = max(global, widest override 16*32)")
    check("elem_group #(.M_AXI_ID_WIDTH(M_AXI_ID_WIDTH),.M_AXI_DATA_WIDTH(128),.ELEM_TOUT(8)" in v,
          "elem_group instance gets .ELEM_TOUT(8) on a 128-bit port")
    check(".M_AXI_DATA_WIDTH(512),.PREC(\"FP16_INT4\"),.TOUT(32)" in v, "conv_shell instance gets .TOUT(32) on a 512-bit port")
    plain = g.gen(g.ops_from_keys(["conv", "elem", "matrix", "pool"]), "aivado_acc_flat")
    check("ACC_DW_TIER" not in plain and "localparam integer ACC_DW =" in plain,
          "no overrides -> plain ACC_DW (delivered tops unchanged)")
    for bad, what in (({"tout_map": {"elem": 12}}, "Tout 12 rejected"),
                      ({"tout_map": {"conv": 16}, "tin_map": {"conv": 64}}, "Tin 64 with Tout 16 rejected")):
        try:
            g.ops_from_keys(["conv", "elem"], **bad)
            check(False, what)
        except ValueError:
            check(True, what)


def part_c():
    print("C. DSE per-op search")
    import dse
    for n, meas, s, e in dse.perop_area_check():
        check(abs(e) <= 0.5, "area model %s: %+.2f%% vs whole-accelerator OOC" % (n, e))

    def net(name):
        with io.open(os.path.join(ROOT, "models", "nets", name + ".json"), encoding="utf-8") as f:
            return json.load(f)
    for name in ("resnet20", "deit_small"):
        r = dse.perop_search(net(name))
        key = lambda fr: [(x["area"]["luteq"], x["obj"]["value"]) for x in fr]
        same = key(r["front_uniform"]) == key(r["front_joint"])
        check(len(r["domains"]) == 1 and same, "%s (one layout domain): joint == uniform, same Pareto front" % name)
    layers = net("resnet50")["layers"] + net("tiny_transformer")["layers"]
    r = dse.perop_search({"name": "hyb_r50_tiny", "layers": [dict(L) for L in layers]})
    u, j = r["best_uniform"], r["best_joint"]
    check(len(r["domains"]) == 2 and j["obj"]["value"] < 0.9 * u["obj"]["value"],
          "hyb_r50_tiny (two domains): joint >10%% faster under ZCU102 budget (%.0f vs %.0f)"
          % (j["obj"]["value"], u["obj"]["value"]))


#   档位宏:全局 / 私有的 Tout、Tin、pool 档(TOP_defines.vh、CONV_defines.vh、acc_tier_flags.vh、POOL_defines.vh 认的那几族)
_TIER_RE = re.compile(r"(?:(?:CI8_|CV_)?TIN_T|(?:(?:MATRIX|MX|EL|CI8|CV)_)?TOUT_T|POOL_T)\d+$")


def _stage2_tier(dest):
    t = io.open(os.path.join(dest, "fpga", "zcu102", "scripts", "build_stage2.tcl"), encoding="utf-8").read()
    return {m for m in re.findall(r"-verilog_define\s+(\S+)", t) if _TIER_RE.match(m)}


def _runsim_tier(dest):
    t = io.open(os.path.join(dest, "run_sim.sh"), encoding="utf-8").read()
    return {m for m in re.findall(r"\+define\+([A-Za-z0-9_=']+)", t) if _TIER_RE.match(m)}


def part_d():
    """F1(2026-12-10 抽取差分):给了 --defines 时 build_stage2.tcl 以前只拿 defines,画布的阵列档只进 run_sim.sh(bit 是 Tout 8)。"""
    print("D. export: canvas tier macros reach build_stage2.tcl when --defines is given (F1)")
    import export_project as ep
    d = tempfile.mkdtemp(prefix="tier_defs_")
    try:
        #   (keys, 全局档, per-op Tout, per-op Tin, defines):defines 里都没有档位宏 —— 修之前三个工程的 bit 都是缺省 Tout 8
        cases = [(["convint8", "pool"], 32, {}, {"convint8": 64}, ["WT_BUF_LOG2_OVR=21"]),
                 (["convint8", "pool"], 32, {}, {}, ["DRAM_WIDE"]),
                 (["conv", "matrix", "elem"], 16, {"elem": 8}, {"conv": 32}, ["DRAM_WIDE"])]
        for i, (keys, tier, ot, oi, defs) in enumerate(cases):
            dest = os.path.join(d, "c%d" % i)
            with contextlib.redirect_stdout(io.StringIO()):
                ep.export(keys, dest, tout_tier=tier, op_tout=ot, op_tin=oi, dram_dw=256, defines=defs)
            s2, rs = _stage2_tier(dest), _runsim_tier(dest)
            if "pool" not in keys:      # 没有 pool 时板级脚本原有的 POOL_T8 留着(没人读),run_sim.sh 不写
                s2 = {m for m in s2 if not m.startswith("POOL_T")}
            check(s2 == rs and "TOUT_T%d" % tier in s2,
                  "%s Tout %d + --defines %s: build_stage2.tcl and run_sim.sh carry the same tier macros (%s / %s)"
                  % ("+".join(keys), tier, ",".join(defs), " ".join(sorted(s2)), " ".join(sorted(rs))))
        #   和画布冲突的档位宏:拒绝,一个文件都不写(不让它悄悄顶掉画布那一档、合同跟着错)
        for keys, tier, ot, oi, defs in ((["convint8", "pool"], 32, {}, {}, ["TOUT_T16"]),
                                         (["convint8", "pool"], 32, {}, {"convint8": 64}, ["TIN_T32"]),
                                         (["convint8", "pool"], 16, {"pool": 32}, {}, ["POOL_T8"]),
                                         (["matrix", "elem"], 16, {}, {}, ["MATRIX_TOUT_T32"])):
            dest = os.path.join(d, "bad")
            try:
                ep.export(keys, dest, tout_tier=tier, op_tout=ot, op_tin=oi, dram_dw=256, defines=defs)
                check(False, "conflicting %s on Tout %d refused" % (defs, tier))
            except ValueError as e:     # TierConflictError(ValueError 的子类);定理前提的 PremiseError 不算
                check(type(e).__name__ == "TierConflictError" and defs[0].split("=")[0] in str(e) and not os.path.exists(dest),
                      "conflicting %s on Tout %d %s: refused, nothing written" % (defs, tier, oi or ot or ""))
        #   不冲突的不拒:Tout 16 的画布不写全局 Tin,defines 给的 TIN_T32 仿真和 bit 都拿到;同档的照收
        check(ep.stage2_tier_conflicts(["convint8", "pool"], 16, {}, {"convint8": 32}, ["TIN_T32", "CI8_TIN_T32", "TOUT_T16", "POOL_T16"]) == []
              and ep.stage2_tier_conflicts(["matrix", "elem"], 16, {}, {}, ["TOUT_T16", "MATRIX_TOUT_T16", "EL_TOUT_T16", "POOL_T8"]) == [],
              "same-tier / canvas-silent tier macros in the defines are accepted")
        #   命令行:退出码 1、没有异常栈
        r = subprocess.run([sys.executable, os.path.join(ROOT, "gui", "export_project.py"), "--keys", "convint8,pool", "--tout-tier", "32",
                            "--defines", "TOUT_T16", "--dest", os.path.join(d, "cli")], capture_output=True, encoding="utf-8",
                           errors="replace", env=dict(os.environ, PYTHONIOENCODING="utf-8"))
        check(r.returncode == 1 and "Traceback" not in r.stderr and "TOUT_T16" in r.stderr and not os.path.exists(os.path.join(d, "cli")),
              "CLI: conflicting tier macro -> exit 1, no traceback, nothing written")
        #   DSE / generate 的 defines 本来就和画布同档:每个规格都不冲突、一个档位宏都不补(交付的工程逐字不变)
        import dse_to_build
        bad = []
        for f in sorted(glob.glob(os.path.join(ROOT, "models", "nets", "*.json"))):
            m = json.load(io.open(f, encoding="utf-8"))
            try:
                with contextlib.redirect_stdout(io.StringIO()):
                    kw = dse_to_build.export_kwargs(m)
            except Exception:           # noqa: BLE001  导不出来的规格(test_premise_check 管)
                continue
            if kw["tout_tier"] not in (8, 16, 32):
                continue
            conf = ep.stage2_tier_conflicts(kw["keys"], kw["tout_tier"], {}, kw["op_tin"], kw["defines"])
            have = {x.split("=", 1)[0] for x in kw["defines"]}
            add = [x for x in ep._canvas_tier_macros(kw["keys"], kw["tout_tier"], {}, kw["op_tin"]) if x not in have]
            if conf or add:
                bad.append("%s: conflicts %s, would add %s" % (os.path.basename(f), conf, add))
        check(not bad, "every models/nets/*.json DSE export: no tier conflict, nothing added (%s)" % "; ".join(bad))
    finally:
        shutil.rmtree(d, ignore_errors=True)


def part_e():
    """F3:只有 depthwise、没有 conv 家族算子时,导出器以前不拷 CONV_defines.vh(depthwise 的 RTL 和生成的顶层都 include 它)。"""
    print("E. export: depthwise without a conv-family operator (F3)")
    import export_project as ep
    d = tempfile.mkdtemp(prefix="dw_only_")
    try:
        for keys in (["depthwise", "pool"], ["depthwise"], ["convint8", "depthwise", "pool"], ["depthwise", "convint8"]):
            dest = os.path.join(d, "_".join(keys))
            with contextlib.redirect_stdout(io.StringIO()):
                ep.export(keys, dest, dram_dw=256)
            have, need = {}, set()
            for root, _, files in os.walk(os.path.join(dest, "rtl")):
                for fn in files:
                    have.setdefault(fn, []).append(os.path.join(root, fn))
                    if fn.endswith((".v", ".sv", ".vh")):
                        for inc in re.findall(r'^\s*`include\s+"([^"]+)"', io.open(os.path.join(root, fn), encoding="utf-8",
                                                                                     errors="replace").read(), re.M):
                            need.add(os.path.basename(inc))
            miss = sorted(n for n in need if n not in have)
            check(not miss and len(have.get("CONV_defines.vh", [])) == 1,
                  "%s: every `include resolves in the exported rtl/ (missing %s), CONV_defines.vh exactly once (%d)"
                  % ("+".join(keys), miss or "none", len(have.get("CONV_defines.vh", []))))
    finally:
        shutil.rmtree(d, ignore_errors=True)


def part_f():
    """F7:--fixed-hw 钉了 rd 而没钉 gemm_rows 时,DSE 以前在 Tout 8 选 GEMM 一拍两行(本树没有 RTL),宏 GEMM_WT_RD_DW=256 展开失败。"""
    print("F. DSE / generate: GEMM rows never land on a combination the RTL refuses (F7)")
    import dse_to_build

    def net(name):
        with io.open(os.path.join(ROOT, "models", "nets", name + ".json"), encoding="utf-8") as f:
            return json.load(f)
    with contextlib.redirect_stdout(io.StringIO()):
        kw = dse_to_build.export_kwargs(net("gemma3_270m"), {"Tout": 8, "Tin": 8, "buf": 262144, "rd": 256})
    check(not any(x.startswith("GEMM_WT_RD_DW") for x in kw["defines"]),
          "gemma3_270m --fixed-hw Tout=8,Tin=8,buf=256K,rd=256: native GEMM intake, no bare GEMM_WT_RD_DW")
    try:
        with contextlib.redirect_stdout(io.StringIO()):
            dse_to_build.export_kwargs(net("gpt2_small"), {"Tout": 16, "rd": 256, "gemm_rows": 2})
        check(False, "gpt2_small pinned rd=256,gemm_rows=2 refused")
    except dse_to_build.FixedHwError as e:
        check("ACC_GEMM_WT_RD512" in str(e), "gpt2_small pinned rd=256,gemm_rows=2: refused before export, says why")


def main():
    try:
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    except (AttributeError, ValueError):
        pass
    part_a()
    part_b()
    part_c()
    part_d()
    part_e()
    part_f()
    print("test_perop_tiers: %s (%d failed)" % ("PASS" if not FAILS else "FAIL", len(FAILS)))
    return 1 if FAILS else 0


if __name__ == "__main__":
    import aivado_io
    aivado_io.usage_if_help(__doc__, __file__)   # -h / --help:只印用法,不开跑
    sys.exit(main())
