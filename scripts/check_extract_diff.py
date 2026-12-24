#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""check_extract_diff.py —— 「Python 抽参数环境」(信任边界 trust:py_params)的差分检查(改进清单第 66 条)。

    python scripts/check_extract_diff.py            # 快档(check_all 用,< 60 s):见下「快档」
    python scripts/check_extract_diff.py --full     # 全量:全部清单 + DSE 候选域 + 随机生成的配置,逐个生成工程、Verilator 展开、Lean 求值;
                                                    #   写 models/extract_diff_snapshot.json(快档的第二来源快照)
    python scripts/check_extract_diff.py --inject tin_plus1   # 负对照:运行时往 Python 抽取里注入一个错(只 monkeypatch,不改文件),
                                                    #   必须 FAIL;--inject all 逐个跑全部注入
    python scripts/check_extract_diff.py --full --n-random 300 --jobs 3

被测的(Python,信任边界):models/premise_check.py 的 effective_hw / hw_envs / layer_envs / _deployed(从导出参数、构建宏、层表
  算出每个作用域的参数环境)和 _run / eval_pred(按 models/premises.json 求值登记表的谓词)。生成路径、GUI 导出、DSE 候选域都走它们。

第二来源(都不经过 premise_check 的任何代码):
  ① RTL:把生成工程(或交付 bit 的构建入口)的加速器平铺顶层交给 Verilator 展开(scripts/extract_diff_elab.sh,宏 = build_stage2.tcl /
     入口 tcl 的 -verilog_define 原样),读每个算子例化**展开后的参数** —— 硬件真正拿到的值:
       op:array  tout = conv_shell.TOUT / matrix_group.MATRIX_TOUT / elem_group.ELEM_TOUT / convdw_shell.CONVINT8_TOUT,
                 pw = 算子口位宽 M_AXI_DATA_WIDTH /(2·tout),
                 dram_dw = 板级顶层的 DRAM 口(build_ps_common.tcl 同一条规则:TS_WIDE 256 / TS_DW64 64 / 都没有 128);
       op:conv   tout、tin = conv_shell.TIN;
       hw:mx     kmax = mx_shell.KMAX、mx_rows = ROWS、has_e5m2 = WT_FMT_SET 第 9 位;
       layer:conv 的硬件部分 tout、tin、wt_bits = conv_top.WT_DW、wt_buf = conv_buf 的实际容量
                 WT_BRAM_NUM·SINGLE_WT_BRAM_DEPTH·WT_DW·TIN / 8 字节(不是 2^WT_BUF_LOG2BITS 换算)。
  ② 固件:交付清单烧的那份固件(sdk/baremetal/examples/<名>.c,清单 firmware_build 那条命令的 -D 宏)里的层表和硬件宏:
       层表 (cin, k) / depthwise 的 k(生成的 ResNet-50 / MobileNetV2 固件的 L_t 表、VGG-16 的 CV 表),C8_TIN / C8_TOUT / C8_WTDW /
       WT_CACHE_BYTES。比 layer:conv 的 cin / ky / kx(部署的形状:im2col、fc)和硬件部分。
  ③ Lean:`lake exe premeval`(formal/PremEvalMain.lean)用登记表**自己的** Lean 谓词(Premise.allEntries,不是 JSON 那份)
     对每个环境求 P.eval,和 Python 的 eval_pred 逐项比;Python 环境和第二来源构造的环境都求。

配置(全量):
  · 部署清单:每份有层表的(check_recipe_vs_deploy 的 SPEC_ALIAS / SPEC_EXTRA / SPEC_FIXED)按 CLI generate 的路径
    (dse_to_build.export_kwargs → premise_check.check_export → gui/export_project.py 命令行)生成工程 → ①;
    每份清单的交付 bit(清单 bit_build 的入口 tcl)→ ①(bit 就是 DSE recipe 的那些逐项比;不是的列出差别);CNN 清单 → ②;
  · DSE 候选域:7 个工作负载(论文 6 个 + ResNet-50,另加 MobileNetV2)unified_best 求值过的每个候选的登记表环境
    (dse_candidate_violations,截获 _run)→ ③;INT8 卷积候选的每个不同硬件 (Tout, Tin, 缓存, 权重位宽) 用 generate --fixed-hw 生成 → ①;
  · 随机:N 个随机的导出器命令行(gui/export_project.py:算子集、档位、per-op Tout / Tin、缓存、DRAM 宽、构建宏)和
    随机的 generate <层表> --fixed-hw;导出成功的 → ①,被拒的只进 ③。

快档(check_all):有层表的清单里 9 份(各家族一份)+ 快照里全部随机导出器配置的 Python 抽取当场重算,和快照里的第二来源值比;
  Python 环境当场交 Lean 求值(premeval 已编好时;没有就比快照里记的 Lean 结论,印出来);交付 bit 现场 Verilator 展开一颗
  (第二来源本身还能跑);现场展开的那颗宏集不在快照里时只印说明(要重跑 --full);全量那次交给 Lean 的全部不同的 (登记项, 环境)
  也用 Python 的 eval_pred 当场重算再和 Lean 比(快档自己的环境碰不到某些谓词的边界)。

它查不出什么(写进 docs/rtl-cleanup/2026-12-10-loto-extract.md):
  · 两边都错:第二来源的 RTL 参数本身错了(那是 RTL 的事,有 co-sim / Lean 的 RTL 证明管);
  · call:* 作用域(一次调用的寄存器值)不由 Python 抽取,不在这里;
  · 变换器的层形状(layer:mx 的 k / n)没有固件第二来源(固件的维度在生成的 layout.h 里,没解析),只有 RTL 的 kmax 和 Lean 求值;
  · ResNet-20 的交付固件 acc_r20pack.c 的层表是手写的(通道补到 32),只比硬件宏;
  · 快档的第二来源是全量那次的快照(RTL 改了以后要重跑 --full,快照的键只认宏集和顶层文件名)。
"""
import argparse
import collections
import concurrent.futures as cf
import contextlib
import glob
import hashlib
import io
import json
import os
import random
import re
import shutil
import subprocess
import sys
import tempfile
import time

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
for p in (os.path.join(ROOT, "models"), os.path.join(ROOT, "scripts"), os.path.join(ROOT, "gui")):
    if p not in sys.path:
        sys.path.insert(0, p)
os.environ.setdefault("DSE_RAW", "")
try:
    sys.stdout.reconfigure(encoding="utf-8", errors="replace")
except (AttributeError, ValueError):
    pass

import premise_check as pc  # noqa: E402

SNAP = os.path.join(ROOT, "models", "extract_diff_snapshot.json")
FORMAL = os.path.join(ROOT, "formal")
ELAB = os.path.join(ROOT, "scripts", "extract_diff_elab.sh")
PREMEVAL = os.path.join(FORMAL, ".lake", "build", "bin", "premeval")
#   论文的 6 个工作负载 + ResNet-50(+ MobileNetV2:唯一带 depthwise 的,候选域里有 layer:dw)
DSE_WORKLOADS = ["resnet20", "vgg16", "vit_small", "deit_small", "gpt2_small", "qwen05b", "resnet50", "mobilenetv2"]
#   快档当场重算的清单(每个家族一份:INT8 卷积 3 档阵列 / 融合 depthwise / FP16 矩阵 / MX 两种读口)
QUICK_MANIFESTS = ["resnet20", "vgg16", "vgg16_int8", "mobilenetv2", "gpt2_small", "gpt2_small_mx", "deit_small_mx256",
                   "qwen05b_mx", "tinystories"]
QUICK_LIVE_BIT = "vgg16"          # 快档现场展开的那颗交付 bit


def posix(p):
    if os.name != "nt":
        return p
    p = os.path.abspath(p)
    return "/mnt/" + p[0].lower() + p[2:].replace("\\", "/")


def wsl(cmd, timeout=900):
    run = ["wsl", "-e", "bash", "-lc", cmd] if os.name == "nt" else ["bash", "-lc", cmd]
    return subprocess.run(run, capture_output=True, encoding="utf-8", errors="replace", timeout=timeout)


# =====================================================================================================================
# 1. 截获 Python 抽取:premise_check._run 每次被调用时记下 (作用域, 在哪, 环境, 违反的登记项 id)
# =====================================================================================================================
_ORIG_RUN = pc._run
_CAP = []


def _spy_run(res, envs):
    envs = list(envs)
    n0 = len(res.violations)
    out = _ORIG_RUN(res, envs)
    if _CAP:
        bad = res.violations[n0:]
        for scope, where, env in envs:
            ids = sorted({pr["id"] for pr, _, e in bad if e is env})
            _CAP[-1].append((scope, str(where), dict(env), ids))
    return out


pc._run = _spy_run


@contextlib.contextmanager
def capture():
    _CAP.append([])
    try:
        yield _CAP[-1]
    finally:
        _CAP.pop()


def scope_preds():
    by = collections.defaultdict(list)
    for pr in pc.load_registry()["premises"]:
        if pr.get("pred") is not None:
            by[pr["scope"]].append(pr)
    return by


# =====================================================================================================================
# 2. 负对照:往 Python 抽取里注入一个错(运行时 monkeypatch,文件不动)
# =====================================================================================================================
INJECT = {
    "tin_plus1": "effective_hw:每个卷积算子的 Tin 多 1",
    "wtbuf_x2": "effective_hw:权重缓存按 log2 + 1 算(大一倍)",
    "wtbits_8": "effective_hw:INT4 权重档也报 8 位",
    "kmax_x2": "effective_hw:MX 的 KMAX 翻倍",
    "rows_minus1": "effective_hw:MX 行数少 1",
    "tout_tier": "effective_hw:per-op Tout 覆盖被忽略(全用全局档)",
    "deployed_noim2col": "_deployed:im2col 的层不把 cin 乘 ky·kx",
    "eval_lt_le": "eval_pred:严格小于 lt 按 ≤ 求值",
}


def apply_inject(name):
    if name in (None, "", "none"):
        return
    orig_hw = pc.effective_hw

    def hw_wrap(fn):
        def f(*a, **k):
            return fn(orig_hw(*a, **k))
        pc.effective_hw = f

    if name == "tin_plus1":
        def m(h):
            h["tin"] = {k: v + 1 for k, v in h["tin"].items()}
            return h
        hw_wrap(m)
    elif name == "wtbuf_x2":
        def m(h):
            h["wt_buf"] = {k: 2 * v for k, v in h["wt_buf"].items()}
            return h
        hw_wrap(m)
    elif name == "wtbits_8":
        def m(h):
            h["wt_bits"] = {k: 8 for k in h["wt_bits"]}
            return h
        hw_wrap(m)
    elif name == "kmax_x2":
        def m(h):
            if h.get("mx"):
                h["mx"]["kmax"] *= 2
            return h
        hw_wrap(m)
    elif name == "rows_minus1":
        def m(h):
            if h.get("mx"):
                h["mx"]["mx_rows"] -= 1
            return h
        hw_wrap(m)
    elif name == "tout_tier":
        def f(keys, tout_tier=8, op_tout=None, *a, **k):
            return orig_hw(keys, tout_tier, None, *a, **k)
        pc.effective_hw = f
    elif name == "deployed_noim2col":
        orig = pc._deployed

        def f(L):
            if L.get("im2col"):
                L = dict(L, ky=1, kx=1, im2col=False)
            return orig(L)
        pc._deployed = f
    elif name == "eval_lt_le":
        orig = pc.eval_pred

        def f(p, env):
            if p["op"] == "lt":
                a, b = (pc.eval_expr(x, env) for x in p["args"])
                return a <= b
            if p["op"] in ("and", "or", "imp"):
                x, y = p["args"]
                vx, vy = f(x, env), f(y, env)
                return (vx and vy) if p["op"] == "and" else (vx or vy) if p["op"] == "or" else ((not vx) or vy)
            return orig(p, env)
        pc.eval_pred = f
    else:
        raise SystemExit("unknown --inject %s (have: %s)" % (name, ", ".join(INJECT)))


# =====================================================================================================================
# 3. 第二来源 ①:Verilator 展开 → 每个算子例化的参数 → 环境
# =====================================================================================================================
def tcl_defs_of(text):
    return [m.group(1) for m in re.finditer(r"-verilog_define\s+([A-Za-z_][A-Za-z0-9_]*(?:=\S+)?)", text)]


def board_dram_dw(defs):
    """板级顶层的 DRAM 口位宽:fpga/zcu102_psddr/build_ps_common.tcl 的 ROM_DW 那条(TS_WIDE 256 / TS_DW64 64 / 都没有 128)。"""
    names = {d.split("=", 1)[0] for d in defs}
    return 256 if "TS_WIDE" in names else 64 if "TS_DW64" in names else 128


def elaborate(kind, arg, defs, tmpdir):
    """kind = 'gen'(arg = 导出目录)或 'repo'(arg = (FLAT, NO_CONV))。返回 extract_diff_params.py 的 dict,失败抛 RuntimeError。"""
    fd, dpath = tempfile.mkstemp(suffix=".defs", dir=tmpdir)
    with os.fdopen(fd, "w", newline="\n") as f:
        f.write("\n".join(defs) + "\n")
    out = dpath + ".json"
    if kind == "gen":
        cmd = "bash '%s' gen '%s' '%s' '%s'" % (posix(ELAB), posix(arg), posix(dpath), posix(out))
    else:
        flat, noconv = arg
        cmd = "bash '%s' repo '%s' '%s' %d '%s' '%s'" % (posix(ELAB), posix(ROOT), flat, int(noconv), posix(dpath), posix(out))
    r = wsl(cmd)
    txt = (r.stderr or "") + (r.stdout or "")
    #   同一类偶发还有「Cannot find file containing module: 'rtl/…/x.v'」(找不到的是 rtl.f 里列的文件本身;2026-12-10 exporter-fix
    #   重跑清单段时 vit_small 碰上一次,串行重跑过),一并重试
    transient = "MODMISSING" in txt or re.search(r"Cannot find file containing module: 'rtl/", txt)
    if (r.returncode != 0 or not os.path.exists(out)) and transient \
            and not re.search(r"module: '\w*(?:needs|not_supported)\w*'", txt):
        #   2026-12-10 全量跑:几个 Verilator 同时读刚写到 /mnt/c 的工程时偶尔报 MODMISSING(模块文件明明在),
        #   串行重跑全过。只对这一种失败重试一次;RTL 故意例化的报错模块(F5 的 *not_supported*、F7 那种 *_needs_*)和别的展开失败不重试
        r = wsl(cmd)
    try:
        if r.returncode != 0 or not os.path.exists(out):
            raise RuntimeError("elaboration failed (rc %d): %s" % (r.returncode, (r.stderr or r.stdout)[-600:]))
        return json.load(open(out, encoding="utf-8"))
    finally:
        for p in (dpath, out):
            if os.path.exists(p):
                os.remove(p)


def _ascii(v):
    try:
        return v.to_bytes((v.bit_length() + 7) // 8, "big").decode("ascii")
    except Exception:
        return None


def rtl_hw(params, defs):
    """展开后的参数 → {算子 key: {...}}(独立于 premise_check:只看例化名 / 模块名和参数)。"""
    ops = {}
    ddw = board_dram_dw(defs)
    for inst, c in params["cells"].items():
        mod, p = c["module"], c["params"]
        if mod == "conv_shell":
            key = "convint8" if _ascii(p.get("PREC", 0)) == "INT8" else "conv"
            tout, tin = p["TOUT"], p["TIN"]
        elif mod == "convdw_shell":
            key = "convdw"
            tout, tin = p.get("CONVINT8_TOUT"), p.get("CONVINT8_TIN")
        elif mod == "matrix_group":
            key, tout, tin = "matrix", p["MATRIX_TOUT"], None
        elif mod == "elem_group":
            key, tout, tin = "elem", p["ELEM_TOUT"], None
        elif mod == "mx_shell":
            ops["mx"] = {"kmax": p["KMAX"], "mx_rows": p["ROWS"], "has_e5m2": (p["WT_FMT_SET"] >> 9) & 1, "inst": inst}
            continue
        else:
            continue
        ent = {"inst": inst, "tout": tout, "dram_dw": ddw}
        mdw = p.get("M_AXI_DATA_WIDTH")
        if mdw and tout:
            ent["pw"] = mdw // (2 * tout)
            ent["pw_exact"] = (mdw % (2 * tout) == 0)
        if tin is not None:
            ent["tin"] = tin
        sub = c.get("sub") or {}
        bufs = sub.get("conv_buf") or []
        tops = sub.get("conv_top") or []
        if bufs:
            b = bufs[0]
            ent["wt_buf"] = b["WT_BRAM_NUM"] * b["SINGLE_WT_BRAM_DEPTH"] * b["WT_DW"] * b["TIN"] // 8
            ent["wt_buf_log2bits"] = (tops[0] if tops else b).get("WT_BUF_LOG2BITS")
        if tops:
            ent["wt_bits"] = tops[0]["WT_DW"]
        ops[key] = ent
    return ops


def rtl_envs(ops, layer_shapes):
    """RTL 的值拼成环境(作用域, 在哪, 环境);layer:conv 的形状部分用给的 [(层名, cin, ky, kx)](来自 Python 或固件)。"""
    out = []
    for key, e in sorted(ops.items()):
        if key == "mx":
            out.append(("hw:mx", "mx", {k: e[k] for k in ("kmax", "mx_rows", "has_e5m2")}))
            continue
        if "pw" in e:
            out.append(("op:array", key, {"tout": e["tout"], "pw": e["pw"], "dram_dw": e["dram_dw"]}))
        if "tin" in e:
            out.append(("op:conv", key, {"tout": e["tout"], "tin": e["tin"]}))
    cop = "convdw" if "convdw" in ops else ("convint8" if "convint8" in ops else None)
    if cop and layer_shapes and "wt_buf" in ops[cop]:
        e = ops[cop]
        for name, cin, ky, kx, wb in layer_shapes:
            out.append(("layer:conv", name, {"cin": cin, "ky": ky, "kx": kx, "tout": e["tout"], "tin": e["tin"],
                                             "wt_buf": e["wt_buf"], "wt_bits": wb if wb is not None else e["wt_bits"]}))
    return out


# ---- 已查清的差别(2026-12-10 全量跑出来的;详见 KNOWN_FINDINGS)。分类只看这次导出的**原始入参**和 RTL 宏的 `ifdef 顺序,
#      不调 premise_check:注入的抽取错误(Python 值不等于画布入参推出的值)照样算新的不一致。
KNOWN_FINDINGS = {
    "F2": "dram_dw:Python 用画布 / 命令行的值,板级 build_ps_common.tcl 按 TS_WIDE / TS_DW64 取 256 / 64、否则 128,"
          "run_sim.sh 在 need_wide 时把 32 抬到 128。现有档位 2·pw·tout ≤ 512 整除 256·dw(dw ∈ 32/64/128/256),"
          "array.read_half 不翻转(结论翻转检查照样在跑)",
    "F4": "conv 的全局 base_Tin:effective_hw 把 TIN_T* 和 CI8_TIN_T* 混成一个数(取最大的)给所有卷积算子;"
          "RTL 是分家的(conv_shell:PREC = INT8 读 CONV_I8_TIN ← CI8_TIN_T* 优先、否则 TIN_T*;FP 读 CONV_FP_TIN ← CV_TIN_T* 优先、"
          "否则 TIN_T*),同族多个时按 `ifdef 顺序 T8 > T32 > T64 > 缺省 16,不是取最大。只在 defines 里手写了不成对 / 多个 TIN 宏时出现"
          "(DSE 的 defines 总是成对的 TIN_T{x} + CI8_TIN_T{x})。没修:convdw 的 CI8_ARR_TIN 还牵涉头文件 include 顺序,没把握一次建模对",
    "F5": "MX 权重格式掩码:导出门禁收了 RTL 不支持的 MX_WT_FMT_SET(超出 WT_FMT_SUPPORTED),mx_shell 展开时故意例化不存在的模块"
          " fmt_set_not_supported_by_mx 报错。fail-closed(建不出 bit),登记表里没有格式掩码合法性这一条;没修(要加的是新规则,不是抽取)",
}
#   修掉的(分支 exporter-fix,2026-12-10):不再归类,再出现就算新的不一致(全量那次重跑过,见 docs/rtl-cleanup/2026-12-10-loto-extract.md §B3)
FIXED_FINDINGS = {
    "F1": "导出器:给了 --defines 时画布的档位宏只进 run_sim.sh、bit 是 Tout 8。现在 export_project 把画布的档位宏并进 build_stage2.tcl,"
          "defines 里和画布冲突的档位宏拒绝(TierConflictError)",
    "F3": "导出器:只有 depthwise 时没拷 CONV_defines.vh。现在 ops_builtin.json 的 depthwise export.headers 登记它,别的算子没带进来时单拷",
    "F7": "DSE:钉了 rd 没钉 gemm_rows 时在 Tout 8 选了 GEMM 两行(GEMM_WT_RD_DW=256,matrix_group.v 故意展开失败)。现在本树建不出来的组合"
          "只在让它建不出来的旋钮都钉住时才选(dse.rd_pins_needed);钉了 rd ≤ 256 + gemm_rows ≥ 2 在 export_kwargs 拒绝(unbuildable_defines)",
}


def inputs_of_argv(argv):
    """导出器命令行 → 原始入参(keys / tout_tier / op_tout / op_tin / dram_dw / defines)。"""
    if not argv:
        return None
    kv = dict(zip(argv[::2], argv[1::2]))
    return {"keys": [k.strip() for k in kv.get("--keys", "").split(",") if k.strip()],
            "tout_tier": int(kv.get("--tout-tier", 8)),
            "op_tout": {k: int(v) for k, v in json.loads(kv["--tout"]).items()} if "--tout" in kv else {},
            "op_tin": {k: int(v) for k, v in json.loads(kv["--tin"]).items()} if "--tin" in kv else {},
            "op_buf": json.loads(kv["--buf"]) if "--buf" in kv else {},
            "dram_dw": int(kv.get("--dram-dw", 32)),
            "defines": [d for d in kv.get("--defines", "").replace(" ", "").split(",") if d]}


def f4_python_tin(inp):
    """F4:effective_hw 给没有 per-op Tin 的卷积算子的全局 base_Tin(它的规则:所有 (CI8_)TIN_T* 里最大的)。没有这类宏 → None。"""
    if not inp:
        return None
    vals = [int(m.group(1)) for d in inp["defines"] for m in [re.match(r"(?:CI8_)?TIN_T(\d+)$", d.split("=", 1)[0])] if m]
    return max(vals) if vals else None


def known_diff(inp, scope, key, v, pv, rv):
    """一个变量值的差别是不是已查清的那几类 → 'F2' / 'F4' / None。"""
    if not inp:
        return None
    if v == "dram_dw" and pv == inp["dram_dw"]:
        return "F2"
    if v == "tin" and key in pc.CONV_OPS and key not in inp["op_tin"] and pv == f4_python_tin(inp):
        return "F4"
    return None


def verdict_flips(py_envs, rtl_env_list, label, inp=None, kout=None):
    """同一 (作用域, 在哪) 上:Python 环境的结论 vs 第二来源环境的结论。Python 过、第二来源不过 = 抽取让一个硬件上不成立的前提过了(✗);
    反过来 = Python 多拒了(说明)。返回 (比了几项, [✗], [说明])。"""
    by = scope_preds()
    rmap = {(s, w): e for s, w, e in rtl_env_list}
    n, bad, notes = 0, [], []
    for scope, where, env, viol in py_envs:
        e2 = rmap.get((scope, where))
        if e2 is None:
            continue
        for pr in by.get(scope, []):
            n += 1
            a, b = pr["id"] not in viol, bool(pc.eval_pred(pr["pred"], e2))
            if a and not b:
                cop = "convdw" if "convdw" in (inp or {}).get("keys", []) else "convint8"
                at = cop if scope == "layer:conv" else where
                f4 = (inp is not None and scope in ("op:conv", "layer:conv") and at not in inp["op_tin"]
                      and f4_python_tin(inp) is not None and env.get("tin") != e2.get("tin"))
                if kout is not None and f4:
                    kout.append("[%s] %s: 结论翻转 %s @%s:Python %s / 硬件 %s"
                                % ("F4", label, pr["id"], where, json.dumps(env, sort_keys=True), json.dumps(e2, sort_keys=True)))
                    continue
                bad.append("%s: 结论翻转 %s @%s:Python 环境 %s 满足,硬件拿到的 %s 不满足"
                           % (label, pr["id"], where, json.dumps(env, sort_keys=True), json.dumps(e2, sort_keys=True)))
            elif b and not a:
                notes.append("%s: %s @%s Python 判违反、硬件值满足(Python 多拒)" % (label, pr["id"], where))
    return n, bad, notes


HW_VARS = {"op:array": ("tout", "pw", "dram_dw"), "op:conv": ("tout", "tin"), "hw:mx": ("kmax", "mx_rows", "has_e5m2")}
LC_HW = ("tout", "tin", "wt_buf", "wt_bits")


def compare_hw(py_envs, ops, label, inp=None, kout=None):
    """Python 的硬件环境 vs RTL 的值。返回 (比了几个变量值, [不一致的说明])。
    inp(这次导出的原始入参,inputs_of_argv)+ kout(列表):已查清、登记在 KNOWN_FINDINGS 里的差别放进 kout,不算新的不一致。"""
    n, bad = 0, []

    def diff(scope, key, v, pv, rv, line):
        k = known_diff(inp, scope, key, v, pv, rv)
        if k and kout is not None:
            kout.append("[%s] %s" % (k, line))
        else:
            bad.append(line)
    py_keys = set()
    for scope, where, env, _ in py_envs:
        if scope in HW_VARS:
            key = where
            py_keys.add(key)
            e = ops.get(key)
            if e is None:
                bad.append("%s: Python 有 %s %s,RTL 里没有这个例化" % (label, scope, key))
                continue
            for v in HW_VARS[scope]:
                n += 1
                if env[v] != e.get(v):
                    diff(scope, key, v, env[v], e.get(v), "%s: %s %s.%s Python=%s RTL=%s" % (label, scope, key, v, env[v], e.get(v)))
        elif scope == "layer:conv":
            cop = "convdw" if "convdw" in ops else "convint8"
            e = ops.get(cop)
            if e is None:
                bad.append("%s: Python 有 layer:conv,RTL 里没有 INT8 卷积例化" % label)
                continue
            for v in LC_HW:
                n += 1
                if env[v] != e.get(v):
                    diff("layer:conv", cop, v, env[v], e.get(v), "%s: layer:conv %s.%s Python=%s RTL=%s" % (label, where, v, env[v], e.get(v)))
    #   RTL 里有、Python 没给环境的带阵列口的算子(漏查)
    for key in ops:
        if key != "mx" and key not in py_keys:
            bad.append("%s: RTL 有算子 %s,Python 没有给它 op:array / op:conv 环境" % (label, key))
        if key == "mx" and "mx" not in py_keys:
            bad.append("%s: RTL 有 MX 算子,Python 没有给 hw:mx 环境" % label)
    return n, sorted(set(bad))


# =====================================================================================================================
# 4. 第二来源 ②:交付固件的层表和硬件宏
# =====================================================================================================================
FW_DIR = os.path.join(ROOT, "sdk", "baremetal", "examples")


def _cdefine(txt, name):
    m = re.search(r"^\s*#\s*define\s+%s\s+(\d+)" % name, txt, re.M)
    return int(m.group(1)) if m else None


def firmware_of(manifest):
    """清单 → (固件 .c 路径, -D 宏 dict);不是 build_qwen.sh 那种命令的返回 None。"""
    cmd = str(manifest.get("firmware_build") or "").split("   ")[0]
    m = re.search(r"build_qwen\.sh\s+(\S+)\s+'([^']*)'", cmd)
    if not m:
        return None
    path = os.path.join(FW_DIR, m.group(1) + ".c")
    if not os.path.exists(path):
        return None
    defs = {}
    for d in re.findall(r"-D(\S+)", m.group(2)):
        k, _, v = d.partition("=")
        defs[k] = v or "1"
    return path, defs


def read_firmware(path, defs):
    """→ {"tin", "tout", "wt_bits", "wt_cache", "conv": [(cin, k)], "dw": [k], "table": 表的种类}。"""
    txt = io.open(path, encoding="utf-8", errors="replace").read()

    def macro(name):
        if name in defs:
            return int(defs[name], 0)
        return _cdefine(txt, name)
    out = {"tin": macro("C8_TIN"), "tout": macro("C8_TOUT"), "wt_bits": macro("C8_WTDW"), "wt_cache": macro("WT_CACHE_BYTES"),
           "conv": [], "dw": [], "table": None}
    m = re.search(r"typedef struct\s*\{([^}]*)\}\s*L_t;\s*static const L_t L\[\d+\]\s*=\s*\{(.*?)\};", txt, re.S)
    if m:
        fields = [f.strip() for f in re.split(r"[;,]", re.sub(r"\b(short|signed|char|int|unsigned)\b", " ", m.group(1)))
                  if f.strip()]
        rows = re.findall(r"\{([^{}]*)\}", m.group(2))
        for r in rows:
            vals = [int(x) for x in r.replace(" ", "").split(",") if x != ""]
            d = dict(zip(fields, vals))
            if d.get("type", 0) != 0:
                continue                     # ResNet 固件的 type 1 = 最大池化
            if d.get("dw"):
                out["dw"].append(d["k"])
            else:
                out["conv"].append((d["cin"], d["k"]))
        out["table"] = "L_t"
        return out
    m = re.search(r"static const int CV\[(\d+)\]\[3\]\s*=\s*\{(.*?)\};", txt, re.S)
    if m:
        for r in re.findall(r"\{\s*(\d+)\s*,\s*(\d+)\s*,\s*(\d+)\s*\}", m.group(2)):
            out["conv"].append((int(r[0]), 3))
        out["table"] = "CV(3x3)"
    return out


def compare_fw(py_envs, model, fw, label):
    """固件 vs Python:硬件宏(tin / tout / wt_bits;wt_cache ≤ wt_buf)和层形状的多重集(cin 按 Tin 补齐后比,补齐前不同的记 padded)。"""
    n, bad, notes = 0, [], []
    lc = [(w, e) for s, w, e, _ in py_envs if s == "layer:conv"]
    ldw = [(w, e) for s, w, e, _ in py_envs if s == "layer:dw"]
    if lc:
        e0 = lc[0][1]
        for v, fv in (("tin", fw["tin"]), ("tout", fw["tout"]), ("wt_bits", fw["wt_bits"])):
            if fv is None:
                continue
            n += 1
            if any(e[v] != fv for _, e in lc):
                bad.append("%s: layer:conv.%s Python=%s 固件=%s" % (label, v, sorted({e[v] for _, e in lc}), fv))
        if fw["wt_cache"] is not None:
            n += 1
            if fw["wt_cache"] > e0["wt_buf"]:
                bad.append("%s: 固件按 %d 字节切批,Python 的 wt_buf = %d(固件以为的缓存比硬件大)" % (label, fw["wt_cache"], e0["wt_buf"]))
            elif fw["wt_cache"] != e0["wt_buf"]:
                notes.append("%s: 固件切批 %d < wt_buf %d(允许:固件用小的切)" % (label, fw["wt_cache"], e0["wt_buf"]))
    if fw["table"]:
        types = {str(L.get("name") or "#%d" % i): L.get("type") for i, L in enumerate(model.get("layers") or [])}
        #   补齐用固件自己的 Tin(它按自己那颗 bit 的 C8_TIN 补);只比层形状(bit 不是 DSE recipe)时 tin 置空了,另给 pad_tin ——
        #   以前用 Python 的 Tin:vgg16_t32 的 bit 是 32×32、DSE recipe 是 64×32,首层固件补到 32,按 64 判就成了「32 不是 64 的倍数」
        tin = fw.get("pad_tin") or fw["tin"] or (lc[0][1]["tin"] if lc else 1)
        py = collections.Counter()
        py_pad = collections.Counter()
        for w, e in lc:
            if types.get(w) == "fc":
                continue                     # 固件的分类头不在层表里(单独的 FC 代码)
            if e["ky"] != e["kx"]:
                bad.append("%s: %s 不是方核 %dx%d" % (label, w, e["ky"], e["kx"]))
            py[(e["cin"], e["ky"])] += 1
            py_pad[(-(-e["cin"] // tin), e["ky"])] += 1
        fwc = collections.Counter(tuple(x) for x in fw["conv"])
        fwc_pad = collections.Counter((-(-c // tin), k) for c, k in fw["conv"])
        n += sum(py.values())
        #   补齐只认「固件写的是 cin 向上补到 Tin 的倍数」:固件这边多出来的 cin 都得是 Tin 的倍数(只按补齐后的块数比会放过
        #   im2col 的 27 vs 3 这种 —— 负对照 deployed_noim2col 就是这么漏的)
        pad_ok = all(c % tin == 0 for c, _ in (fwc - py))
        if py != fwc:
            if py_pad == fwc_pad and pad_ok:
                notes.append("%s: 层形状按 Tin 补齐后一致,补齐前不同的:Python %s / 固件 %s(固件表里写的是补齐后的通道数)"
                             % (label, dict(py - fwc), dict(fwc - py)))
            else:
                bad.append("%s: 卷积层 (cin, k) 多重集不同:只在 Python %s;只在固件 %s" % (label, dict(py - fwc), dict(fwc - py)))
        if fw["dw"] or ldw:
            n += len(ldw)
            if collections.Counter(e["ky"] for _, e in ldw) != collections.Counter(fw["dw"]):
                bad.append("%s: depthwise 核多重集不同:Python %s 固件 %s" % (label, sorted(e["ky"] for _, e in ldw), sorted(fw["dw"])))
    return n, bad, notes


def compare_fw_bit(fw, ops, label):
    """交付固件的硬件宏 vs 交付 bit 展开后的参数(不经过 Python):Tin / Tout / 权重位宽相等,固件切批 ≤ 硬件缓存。"""
    e = ops.get("convdw") or ops.get("convint8")
    if not e:
        return 0, ["%s: bit 里没有 INT8 卷积例化" % label]
    n, bad = 0, []
    for v, fv in (("tin", fw.get("tin")), ("tout", fw.get("tout")), ("wt_bits", fw.get("wt_bits"))):
        if fv is None:
            continue
        n += 1
        if e.get(v) != fv:
            bad.append("%s: %s 固件=%s bit=%s" % (label, v, fv, e.get(v)))
    if fw.get("wt_cache") is not None and "wt_buf" in e:
        n += 1
        if fw["wt_cache"] > e["wt_buf"]:
            bad.append("%s: 固件按 %d 字节切批,bit 的权重缓存只有 %d" % (label, fw["wt_cache"], e["wt_buf"]))
    return n, bad


# =====================================================================================================================
# 5. 第二来源 ③:Lean P.eval
# =====================================================================================================================
def lean_available(build=False):
    if os.path.exists(PREMEVAL):
        return True
    if not build:
        return False
    r = wsl("source ~/.elan/env 2>/dev/null; cd '%s' && lake build premeval 2>&1 | tail -3" % posix(FORMAL), timeout=3600)
    return os.path.exists(PREMEVAL)


def lean_eval(items, tmpdir):
    """items = [(id, env)] → ['1' / '0' / '?…'],顺序同输入。"""
    path = os.path.join(tmpdir, "premeval_items.json")
    with open(path, "w", encoding="utf-8", newline="\n") as f:
        json.dump({"items": [{"id": i, "env": e} for i, e in items]}, f)
    r = wsl("'%s' '%s'" % (posix(PREMEVAL), posix(path)), timeout=600)
    lines = [x for x in r.stdout.splitlines() if x.strip()]
    if r.returncode != 0 or not lines or lines[-1] != "#n=%d" % len(items):
        raise RuntimeError("premeval failed: rc %d %s" % (r.returncode, (r.stderr or "")[-400:]))
    return lines[:-1]


def verdict_items(py_envs, extra_envs=()):
    """每个 (环境, 登记项) 一项:Python 的结论(_run 记的违反集合;第二来源环境用 eval_pred 现算)。"""
    by = scope_preds()
    items = []
    for scope, where, env, viol in py_envs:
        for pr in by.get(scope, []):
            items.append({"src": "py", "id": pr["id"], "where": where, "env": env, "py": pr["id"] not in viol})
    for src, scope, where, env in extra_envs:
        for pr in by.get(scope, []):
            items.append({"src": src, "id": pr["id"], "where": where, "env": env, "py": bool(pc.eval_pred(pr["pred"], env))})
    return items


def _ekey(i, env):
    return i + "|" + json.dumps(env, sort_keys=True)


# =====================================================================================================================
# 6. 配置:清单 / DSE 候选域 / 随机
# =====================================================================================================================
def manifest_list():
    import check_recipe_vs_deploy as cr
    out = []
    for f in sorted(glob.glob(os.path.join(ROOT, "models", "deploy", "*.json"))):
        name = os.path.basename(f)[:-5]
        if name.startswith("check_"):
            continue
        m = json.load(io.open(f, encoding="utf-8"))
        spec_p = os.path.join(ROOT, "models", "nets", cr.SPEC_ALIAS.get(name, name) + ".json")
        out.append({"name": name, "manifest": m, "spec_path": spec_p if os.path.exists(spec_p) else None,
                    "extra": cr.SPEC_EXTRA.get(name, {}), "fixed": cr.SPEC_FIXED.get(name)})
    return out


def load_spec(path, extra=None):
    s = json.load(io.open(path, encoding="utf-8"))
    s.update(extra or {})
    return s


def python_generate_envs(spec, fixed):
    """CLI generate 的 Python 一侧:export_kwargs(DSE 选配置)+ check_export(有层表)。返回 (kw, 截获的环境)。"""
    import dse_to_build
    with contextlib.redirect_stdout(io.StringIO()):
        kw = dse_to_build.export_kwargs(spec, fixed)
    with capture() as cap:
        res = pc.check_export(model=spec, **kw)
    return kw, cap, res


def export_cli(argv, dest):
    """gui/export_project.py 的命令行(main 照原样解析 argv),在本进程里跑。返回 (成功?, 截获的导出器门禁环境, 说明)。"""
    import export_project
    old = sys.argv
    sys.argv = ["export_project.py"] + list(argv) + ["--dest", dest]
    buf_o, buf_e = io.StringIO(), io.StringIO()
    try:
        with capture() as cap, contextlib.redirect_stdout(buf_o), contextlib.redirect_stderr(buf_e):
            try:
                export_project.main()
                return True, cap, ""
            except SystemExit as e:
                return (e.code in (0, None)), cap, buf_e.getvalue()[-300:]
            except (ValueError, RuntimeError, KeyError, OSError) as e:
                return False, cap, "%s: %s" % (type(e).__name__, str(e)[:300])
    finally:
        sys.argv = old


def generate_argv(kw):
    """dse_to_build.generate_project 拼的那条 gui/export_project.py 命令(去掉解释器、脚本名和 --dest)。"""
    a = ["--keys", ",".join(kw["keys"]), "--tout-tier", str(kw["tout_tier"]), "--bus-dw", str(kw["bus_dw"]),
         "--dram-dw", str(kw["dram_dw"])]
    if kw["op_tin"]:
        a += ["--tin", json.dumps(kw["op_tin"])]
    a += ["--defines", ",".join(kw["defines"])]
    return a


def stage2_defs(dest):
    p = os.path.join(dest, "fpga", "zcu102", "scripts", "build_stage2.tcl")
    return tcl_defs_of(io.open(p, encoding="utf-8").read())


def runsim_dram_dw(dest):
    """仿真用的 DRAM 宽:run_sim.sh 的缺省 DRAM_DW 和 need_wide 时的自动提档。"""
    t = io.open(os.path.join(dest, "run_sim.sh"), encoding="utf-8").read()
    m = re.search(r'\[ -z "\$DRAM_DW" \] && DRAM_DW=(\d+)', t)
    w = re.search(r'if \[ "(\d)" = "1" \] && \[ "\$DRAM_DW" = "32" \]', t)
    d = int(m.group(1)) if m else None
    if d == 32 and w and w.group(1) == "1":
        d = 128
    return d


def layer_shapes_from(py_envs):
    return [(w, e["cin"], e["ky"], e["kx"], e["wt_bits"]) for s, w, e, _ in py_envs if s == "layer:conv"]


def random_export_argv(rng):
    """一条随机的导出器命令行(GUI 画布 / aivado shell 能给出的那些参数)。"""
    ops = ["convint8", "conv", "matrix", "elem", "pool", "depthwise", "convdw", "mx"]
    keys = rng.sample(ops, rng.randint(1, 4))
    if "convdw" in keys and "convint8" in keys and rng.random() < 0.7:
        keys.remove("convdw")
    tier = rng.choice([8, 16, 32])
    a = ["--keys", ",".join(keys), "--tout-tier", str(tier), "--bus-dw", str(rng.choice([128, 256])),
         "--dram-dw", str(rng.choice([32, 64, 128, 256]))]
    op_tout = {k: rng.choice([8, 16, 32]) for k in keys if k in ("convint8", "conv", "matrix", "elem") and rng.random() < 0.3}
    if op_tout:
        a += ["--tout", json.dumps(op_tout)]
    op_tin = {}
    for k in keys:
        if k in ("convint8", "conv", "convdw") and rng.random() < 0.6:
            t = op_tout.get(k, tier)
            op_tin[k] = rng.choice([t, 2 * t, t // 2 if t > 8 else 2 * t, 4 * t]) if rng.random() < 0.2 else rng.choice([t, 2 * t])
    if op_tin:
        a += ["--tin", json.dumps(op_tin)]
    buf = {}
    for k in keys:
        if k in ("convint8", "convdw") and rng.random() < 0.4:
            buf[k] = {"wt_buf_log2bits": rng.choice([17, 18, 19, 20, 21, 22, 23])}
        if k == "mx" and rng.random() < 0.6:
            b = {}
            if rng.random() < 0.6:
                b["mx_rows"] = rng.choice([1, 2, 4, 8])
            if rng.random() < 0.5:
                b["mx_kmax"] = rng.choice([2048, 4096, 8192, 16384, 32768, 1024, 65536])
            if b:
                buf[k] = b
    if buf:
        a += ["--buf", json.dumps(buf)]
    defs = []
    if rng.random() < 0.5:
        pool = ["WT_BUF_LOG2_OVR=%d" % rng.choice([18, 19, 20, 21, 22, 23]), "CONV_WT_FMT_SET=16'h0001", "CONV_WT_FMT_SET=16'h0002",
                "MX_KMAX=%d" % rng.choice([2048, 4096, 8192, 16384, 32768]), "MX_ROWS=%d" % rng.choice([1, 2, 4, 8]),
                "MX_WT_FMT_SET=16'h%04x" % rng.choice([0x0080, 0x0280, 0x1080, 0x3080, 0x0220]), "TS_WIDE",
                "CI8_TIN_T%d" % rng.choice([16, 32, 64]), "TIN_T%d" % rng.choice([16, 32, 64]), "DRAM_WIDE"]
        defs = rng.sample(pool, rng.randint(1, 4))
        a += ["--defines", ",".join(defs)]
    return a


def random_generate(rng, nets):
    net = rng.choice(nets)
    fx = {}
    if rng.random() < 0.8:
        fx["Tout"] = rng.choice([8, 16, 32])
        if rng.random() < 0.7:
            fx["Tin"] = rng.choice([fx["Tout"], 2 * fx["Tout"]])
    if rng.random() < 0.5:
        fx["buf"] = rng.choice([65536, 131072, 262144, 524288, 1048576])
    if rng.random() < 0.3:
        fx["rd"] = rng.choice([256, 512])
    extra = {}
    if rng.random() < 0.3:
        extra["weight_format"] = rng.choice(["int8", "int4", "dse"])
    return net, fx, extra


# =====================================================================================================================
# 7. 一个配置走一遍:Python 环境 + 生成 + 展开 + 比较
# =====================================================================================================================
class Run:
    def __init__(self, tmp, jobs):
        self.tmp = tmp
        self.pool = cf.ThreadPoolExecutor(max_workers=max(1, jobs))
        self.cfgs = []          # 每个配置一条记录
        self.futs = []

    def add(self, rec):
        self.cfgs.append(rec)
        return rec

    def elab_async(self, rec, kind, arg, defs, cleanup=None):
        def job():
            try:
                return elaborate(kind, arg, defs, self.tmp)
            finally:
                if cleanup:
                    shutil.rmtree(cleanup, ignore_errors=True)
        f = self.pool.submit(job)
        self.futs.append((rec, kind, f))
        return f


def bit_entry(manifest):
    import check_recipe_vs_deploy as cr
    ent = cr.manifest_entry(manifest)
    if not ent:
        return None
    txt = cr.tcl_text(ent)
    if txt is None:
        return None
    flat = re.search(r"^\s*set\s+FLAT\s+(aivado_acc_flat[A-Za-z_]*\.v)\s*$", txt, re.M)
    noconv = re.search(r"^\s*set\s+NO_CONV\s+(\d)", txt, re.M)
    return {"tcl": ent, "flat": flat.group(1) if flat else "aivado_acc_flat_pc.v", "noconv": int(noconv.group(1)) if noconv else 0,
            "defs": sorted(set(tcl_defs_of(txt)))}


def recipe_is_bit(spec, fixed, manifest):
    """DSE 推荐的入口就是清单烧的 bit 的入口、宏集相同(check_recipe_vs_deploy ①②)。"""
    import check_recipe_vs_deploy as cr
    import dse_to_build
    with contextlib.redirect_stdout(io.StringIO()):
        cfg = dse_to_build.build_config(spec, fixed)
    made = cr.tcl_writes_bit(cfg["recipe"])
    got = cr.tcl_defines(cfg["recipe"])
    return made == os.path.basename(manifest.get("bit") or "") and got == set(cfg["defines"])


# =====================================================================================================================
# 8. 主流程
# =====================================================================================================================
def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--full", action="store_true")
    ap.add_argument("--quick", action="store_true")
    ap.add_argument("--inject", default=None, help="负对照:%s;all = 逐个跑" % ", ".join(INJECT))
    ap.add_argument("--n-random", type=int, default=240, help="全量:随机导出器配置的个数")
    ap.add_argument("--n-generate", type=int, default=60, help="全量:随机 generate --fixed-hw 的个数")
    ap.add_argument("--jobs", type=int, default=3, help="并行的 Verilator 展开数(机器共享,别开大)")
    ap.add_argument("--seed", type=int, default=20261210)
    ap.add_argument("--no-write", action="store_true", help="全量不写快照")
    ap.add_argument("--sections", default="manifests,dse,random,generate", help="全量只跑这几段(调试用;写快照要全跑)")
    a = ap.parse_args()
    if a.inject == "all":
        rc = 0
        for nm in INJECT:
            r = subprocess.run([sys.executable, os.path.abspath(__file__), "--inject", nm] + (["--full"] if a.full else []),
                               capture_output=True, encoding="utf-8", errors="replace")
            last = [x for x in r.stdout.splitlines() if x.startswith("RESULT")]
            print("inject %-18s rc=%d  %s" % (nm, r.returncode, last[-1] if last else r.stdout[-300:]))
            rc |= 0 if r.returncode == 1 else 1
        print("RESULT 负对照:%s" % ("全部注入都被抓到(各自 FAIL)" if rc == 0 else "有注入没被抓到"))
        return rc
    apply_inject(a.inject)
    t0 = time.time()
    tmp = tempfile.mkdtemp(prefix="xdiff_")
    try:
        return (run_full if a.full else run_quick)(a, tmp, t0)
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


def _report(a, t0, stats, mism, notes, lean_mism, lean_state, extra_lines=(), known=()):
    print("=" * 100)
    for ln in extra_lines:
        print(ln)
    for k, v in stats.items():
        print("  %-58s %s" % (k, v))
    print("  Lean:%s" % lean_state)
    if notes:
        print("说明(不算不一致):")
        for n in notes[:40]:
            print("  · " + n)
        if len(notes) > 40:
            print("  · …… 另 %d 条" % (len(notes) - 40))
    known = sorted(set(known))
    if known:
        cnt = collections.Counter(k[1:3] for k in known)
        print("已查清的差别(KNOWN_FINDINGS,不算新的不一致):%s" % ", ".join("%s × %d" % kv for kv in sorted(cnt.items())))
        for fid in sorted(cnt):
            print("  [%s] %s" % (fid, KNOWN_FINDINGS[fid]))
            for k in [x for x in known if x[1:3] == fid][:6]:
                print("      · " + k[5:])
        if os.environ.get("XDIFF_ALL_KNOWN"):
            for k in known:
                print("  ~ " + k)
    bad = mism + lean_mism
    if bad:
        print("不一致(%d 条):" % len(bad))
        for b in bad[:300]:
            print("  ✗ " + b)
        if len(bad) > 300:
            print("  ✗ …… 另 %d 条" % (len(bad) - 300))
    print("RESULT %s(%.0f s%s)" % ("FAIL:%d 条不一致" % len(bad) if bad else "PASS", time.time() - t0,
                                  ";注入 %s" % a.inject if a.inject else ""))
    return 1 if bad else 0


def _lean_compare(items, tmp, lean_ok, cached=None):
    """→ (不一致列表, 比了几项, 状态说明)。cached = {键: '1'/'0'}(快照里的 Lean 结论)。"""
    if not items:
        return [], 0, "没有要求值的项", {}
    uniq = {}
    for it in items:
        uniq.setdefault(_ekey(it["id"], it["env"]), (it["id"], it["env"]))
    keys = list(uniq)
    got = {}
    state = ""
    if lean_ok:
        res = lean_eval([uniq[k] for k in keys], tmp)
        got = dict(zip(keys, res))
        state = "premeval 现场求值 %d 个不同的 (登记项, 环境)" % len(keys)
    elif cached is not None:
        got = {k: cached[k] for k in keys if k in cached}
        state = "premeval 没编,用快照里记的 Lean 结论 %d / %d 个(其余没比)" % (len(got), len(keys))
    else:
        return [], 0, "SKIP(premeval 没编、也没有快照)", {}
    bad = []
    n = 0
    for it in items:
        v = got.get(_ekey(it["id"], it["env"]))
        if v is None:
            continue
        n += 1
        if v not in ("0", "1"):
            bad.append("Lean %s @%s [%s]: %s" % (it["id"], it["where"], it["src"], v))
        elif (v == "1") != it["py"]:
            bad.append("Lean ≠ Python:%s @%s [%s] env=%s Lean=%s Python=%s"
                       % (it["id"], it["where"], it["src"], json.dumps(it["env"], sort_keys=True), v, int(it["py"])))
    return sorted(set(bad)), n, state + ";逐项比 %d 项" % n, got


def run_full(a, tmp, t0):
    import check_recipe_vs_deploy as cr  # noqa: F401
    import dse
    import dse_to_build
    rng = random.Random(a.seed)
    lean_ok = lean_available(build=True)
    run = Run(tmp, a.jobs)
    mism, notes, known = [], [], []
    stats = collections.Counter()
    snap = {"version": 1, "seed": a.seed, "manifests": {}, "bits": {}, "random": [], "lean": {}}
    all_items = []

    secs = set(a.sections.split(","))
    if secs != {"manifests", "dse", "random", "generate"}:
        a.no_write = True
    # ---- 部署清单 ----
    for mrec in (manifest_list() if "manifests" in secs else []):
        name, man = mrec["name"], mrec["manifest"]
        rec = {"label": "清单 " + name, "kind": "manifest", "name": name}
        if mrec["spec_path"]:
            spec = load_spec(mrec["spec_path"], mrec["extra"])
            kw, py, res = python_generate_envs(spec, mrec["fixed"])
            rec.update(py=py, kw=kw, spec=spec, inp=inputs_of_argv(generate_argv(kw)))
            stats["清单:有层表,按 CLI generate 抽环境"] += 1
            try:
                rec["recipe_is_bit"] = recipe_is_bit(spec, mrec["fixed"], man)
            except Exception as e:      # noqa: BLE001
                rec["recipe_is_bit"] = None
                notes.append("清单 %s:读不出 recipe(%s)" % (name, e))

            all_items += verdict_items(py)
            dest = os.path.join(tmp, "m_" + name)
            ok, gate, msg = export_cli(generate_argv(kw), dest)
            all_items += verdict_items(gate)
            if not ok:
                mism.append("清单 %s:导出失败 %s" % (name, msg))
            else:
                rec["stage2"] = stage2_defs(dest)
                rec["sim_dram"] = runsim_dram_dw(dest)
                rec["gen_fut"] = run.elab_async(rec, "gen", dest, rec["stage2"], cleanup=dest)
            fwi = firmware_of(man)
            if fwi and any(s == "layer:conv" for s, _, _, _ in py):
                fw = read_firmware(*fwi)
                rec["fw"] = fw
                rec["fw_name"] = os.path.basename(fwi[0])
                if rec.get("recipe_is_bit"):
                    #   清单的 bit 就是 DSE 的选择:固件(交付的那份)和 Python 的环境逐项比
                    n, b, nt = compare_fw(py, spec, fw, "清单 %s 固件 %s" % (name, rec["fw_name"]))
                    stats["固件 vs Python:比过的值 / 层"] += n
                    stats["固件 vs Python:清单数"] += 1
                    mism += b
                    notes += nt
                else:
                    #   bit 不是 DSE 的选择(check_recipe_vs_deploy 的 KNOWN_OK):只比层形状(和硬件档无关),硬件宏和交付 bit 的 RTL 比(见下)
                    n, b, nt = compare_fw(py, spec, dict(fw, tin=None, tout=None, wt_bits=None, wt_cache=None, pad_tin=fw["tin"]),
                                          "清单 %s 固件 %s" % (name, rec["fw_name"]))
                    stats["固件 vs Python(只比层形状):清单数"] += 1
                    stats["固件 vs Python:比过的值 / 层"] += n
                    mism += b
                    notes += nt
                if fw["table"]:
                    shp = [("fw#%d" % i, c, k, k, None) for i, (c, k) in enumerate(fw["conv"])]
                    rec["fw_shapes"] = shp
        else:
            stats["清单:没有层表(只展开交付 bit)"] += 1
            rec["py"] = None
        be = bit_entry(man)
        if be:
            rec["bit"] = be
            rec["bit_fut"] = run.elab_async(rec, "repo", (be["flat"], be["noconv"]), be["defs"])
        run.add(rec)

    # ---- DSE 候选域 ----
    hw_tuples = {}
    for wl in (DSE_WORKLOADS if "dse" in secs else []):
        spec = load_spec(os.path.join(ROOT, "models", "nets", wl + ".json"))
        with capture() as cap, contextlib.redirect_stdout(io.StringIO()):
            per = dse.explore(spec)
            ub = dse.unified_best(spec, per)
        envs = list(cap)
        stats["DSE 候选域:登记表环境(%s)" % wl] = len(envs)
        all_items += verdict_items(envs)
        refused = len(ub.get("refused") or []) if ub else 0
        stats["DSE 候选域:被登记表拒的候选(%s)" % wl] = refused
        if ub and dse.model_precision(spec) == "int8":
            ev = dse._Evaluator(spec, ub["objective"])
            wcache = {}
            for r in (ub.get("recs") or []):
                ak = json.dumps(r["cand"]["assign"], sort_keys=True)
                if ak not in wcache:
                    wcache[ak] = tuple(dse.cand_wt_bits(spec, ev, r["cand"]["assign"]))
                wbs = wcache[ak]
                fmt = "int4" if all(w == 4 for w in wbs if w) else ("int8" if all(w == 8 for w in wbs if w) else "mixed")
                hw_tuples.setdefault((r["tout"], r["tin"], r["buf"], fmt), wl)
    stats["DSE 候选域:INT8 卷积候选的不同硬件 (Tout, Tin, 缓存, 位宽)"] = len(hw_tuples)
    for (tout, tin, buf, fmt), wl in sorted(hw_tuples.items()):
        if fmt == "mixed" or tout not in (8, 16, 32):
            stats["DSE 候选域:没生成的硬件(混合位宽 / Tout 64 导不出)"] += 1
            continue
        spec = load_spec(os.path.join(ROOT, "models", "nets", wl + ".json"), {"weight_format": fmt})
        fixed = {"Tout": tout, "Tin": tin, "buf": buf}
        label = "DSE %s Tout%d Tin%d %dKB %s" % (wl, tout, tin, buf // 1024, fmt)
        try:
            kw, py, res = python_generate_envs(spec, fixed)
        except Exception as e:          # noqa: BLE001
            notes.append("%s:generate 拒绝(%s)" % (label, str(e).splitlines()[0][:120]))
            continue
        all_items += verdict_items(py)
        rec = run.add({"label": label, "kind": "dse", "py": py, "spec": spec, "inp": inputs_of_argv(generate_argv(kw))})
        if not res.ok:
            stats["DSE 候选域:生成路径拒绝"] += 1
            continue
        dest = os.path.join(tmp, "d_%d" % len(run.cfgs))
        ok, gate, msg = export_cli(generate_argv(kw), dest)
        all_items += verdict_items(gate)
        if ok:
            rec["stage2"] = stage2_defs(dest)
            rec["sim_dram"] = runsim_dram_dw(dest)
            rec["gen_fut"] = run.elab_async(rec, "gen", dest, rec["stage2"], cleanup=dest)
        else:
            mism.append("%s:导出失败 %s" % (label, msg))

    # ---- 随机:导出器命令行 ----
    for i in range(a.n_random if "random" in secs else 0):
        argv = random_export_argv(rng)
        dest = os.path.join(tmp, "r_%d" % i)
        ok, gate, msg = export_cli(argv, dest)
        all_items += verdict_items(gate)
        rec = run.add({"label": "随机导出 #%d %s" % (i, " ".join(argv)), "kind": "random", "argv": argv, "py": gate, "ok": ok,
                       "inp": inputs_of_argv(argv)})
        stats["随机导出器配置:%s" % ("导出" if ok else "被拒 / 出错")] += 1
        if ok:
            rec["stage2"] = stage2_defs(dest)
            rec["sim_dram"] = runsim_dram_dw(dest)
            rec["gen_fut"] = run.elab_async(rec, "gen", dest, rec["stage2"], cleanup=dest)
        else:
            shutil.rmtree(dest, ignore_errors=True)
            rec["why"] = msg.strip().splitlines()[0][:160] if msg.strip() else ""
    # ---- 随机:generate --fixed-hw ----
    nets = [os.path.basename(p)[:-5] for p in glob.glob(os.path.join(ROOT, "models", "nets", "*.json"))]
    for i in range(a.n_generate if "generate" in secs else 0):
        net, fx, extra = random_generate(rng, sorted(nets))
        label = "随机 generate %s %s %s" % (net, fx, extra)
        try:
            spec = load_spec(os.path.join(ROOT, "models", "nets", net + ".json"), extra)
            kw, py, res = python_generate_envs(spec, fx or None)
        except Exception as e:          # noqa: BLE001
            stats["随机 generate:DSE / 钉的硬件拒绝"] += 1
            notes.append("%s:%s" % (label, str(e).splitlines()[0][:100]))
            continue
        all_items += verdict_items(py)
        rec = run.add({"label": label, "kind": "gen", "py": py, "spec": spec, "inp": inputs_of_argv(generate_argv(kw))})
        if not res.ok:
            stats["随机 generate:登记表拒绝"] += 1
            continue
        if kw["tout_tier"] not in (8, 16, 32):
            stats["随机 generate:Tout 导不出"] += 1
            continue
        dest = os.path.join(tmp, "g_%d" % i)
        ok, gate, msg = export_cli(generate_argv(kw), dest)
        all_items += verdict_items(gate)
        stats["随机 generate:%s" % ("导出" if ok else "导出失败")] += 1
        if ok:
            rec["stage2"] = stage2_defs(dest)
            rec["sim_dram"] = runsim_dram_dw(dest)
            rec["gen_fut"] = run.elab_async(rec, "gen", dest, rec["stage2"], cleanup=dest)
        else:
            mism.append("%s:导出失败 %s" % (label, msg))

    # ---- 等展开,比 RTL ----
    print("等 %d 个 Verilator 展开……" % len(run.futs), flush=True)
    extra_envs = []
    for rec in run.cfgs:
        lab = rec["label"]
        if rec.get("gen_fut"):
            try:
                params = rec["gen_fut"].result()
            except Exception as e:      # noqa: BLE001
                if "fmt_set_not_supported_by_mx" in str(e):
                    known.append("[F5] %s:生成工程展开失败 %s" % (lab, str(e).splitlines()[-1][:120]))
                else:
                    mism.append("%s:生成工程展开失败 %s" % (lab, e))
                continue
            ops = rtl_hw(params, rec["stage2"])
            rec["rtl_gen"] = ops
            n, b = compare_hw(rec["py"], ops, lab + " [生成工程]", rec.get("inp"), known)
            stats["RTL(生成工程):展开的配置"] += 1
            stats["RTL(生成工程):比过的变量值"] += n
            mism += b
            #   仿真的 DRAM 宽和板级的不同时记下来(谓词看的是哪一个,见报告)
            sd = rec.get("sim_dram")
            for s, w, e, _ in rec["py"]:
                if s == "op:array":
                    stats["dram_dw:Python vs 板级 / 仿真 比过"] += 1
                    if sd is not None and sd != e["dram_dw"]:
                        notes.append("%s:%s 的 dram_dw Python=%d,板级=%d,run_sim.sh 缺省=%d"
                                     % (lab, w, e["dram_dw"], board_dram_dw(rec["stage2"]), sd))
            shapes = layer_shapes_from(rec["py"])
            renv = rtl_envs(ops, shapes)
            n, b, nt = verdict_flips(rec["py"], renv, lab + " [生成工程]", rec.get("inp"), known)
            stats["结论翻转:比过的 (登记项, 环境) 对"] += n
            mism += b
            notes += nt
            for s, w, e in renv:
                extra_envs.append(("rtl-gen", s, lab + ":" + w, e))
        if rec.get("bit_fut"):
            try:
                params = rec["bit_fut"].result()
            except Exception as e:      # noqa: BLE001
                mism.append("%s:交付 bit 展开失败 %s" % (lab, e))
                continue
            ops = rtl_hw(params, rec["bit"]["defs"])
            rec["rtl_bit"] = ops
            if rec.get("fw"):
                n, b = compare_fw_bit(rec["fw"], ops, "%s 固件 %s vs 交付 bit" % (lab, rec.get("fw_name")))
                stats["固件 vs 交付 bit 的 RTL:比过的值"] += n
                mism += b
            snap["bits"][bit_key(rec["bit"])] = ops
            stats["RTL(交付 bit):展开的入口"] += 1
            shapes = layer_shapes_from(rec["py"]) if rec.get("py") else []
            if rec.get("fw_shapes"):
                for s, w, e in rtl_envs(ops, [x[:4] + (rec["fw"]["wt_bits"],) for x in rec["fw_shapes"]]):
                    extra_envs.append(("fw+bit", s, lab + ":" + w, e))
            for s, w, e in rtl_envs(ops, shapes):
                extra_envs.append(("rtl-bit", s, lab + ":" + w, e))
            if rec.get("py") is not None and rec.get("recipe_is_bit"):
                n, b = compare_hw(rec["py"], ops, lab + " [交付 bit]")
                stats["RTL(交付 bit = DSE recipe):比过的变量值"] += n
                mism += b
            elif rec.get("py") is not None:
                n, b = compare_hw(rec["py"], ops, lab + " [交付 bit]")
                stats["RTL(交付 bit ≠ DSE recipe,差别只列出)"] += 1
                if b:
                    notes.append("%s:交付 bit 不是 DSE 的 recipe(check_recipe_vs_deploy 登记过),差别 %s" % (lab, "; ".join(x.split(": ", 1)[1] for x in b[:4])))
    run.pool.shutdown()

    # ---- Lean ----
    all_items += verdict_items([], extra_envs)
    lm, nl, lstate, got = _lean_compare(all_items, tmp, lean_ok) if lean_ok else ([], 0, "SKIP(premeval 编不出来)", {})
    stats["Lean vs Python:比过的 (登记项, 环境) 项"] = nl
    stats["  其中第二来源(RTL / 固件)构造的环境"] = sum(1 for it in all_items if it["src"] != "py")
    stats["  不同的 (登记项, 环境)"] = len({_ekey(it["id"], it["env"]) for it in all_items})
    stats["  Python 判为违反的项"] = sum(1 for it in all_items if not it["py"])

    # ---- 快照 ----
    if not a.inject and not a.no_write:
        for rec in run.cfgs:
            if rec["kind"] == "manifest":
                snap["manifests"][rec["name"]] = {"rtl_gen": rec.get("rtl_gen"), "stage2": rec.get("stage2"),
                                                  "bit": bit_key(rec["bit"]) if rec.get("bit") else None,
                                                  "recipe_is_bit": rec.get("recipe_is_bit"), "fw": rec.get("fw")}
            elif rec["kind"] == "random":
                snap["random"].append({"argv": rec["argv"], "ok": rec["ok"], "rtl_gen": rec.get("rtl_gen"),
                                       "stage2": rec.get("stage2")})
        snap["lean"] = {k: v for k, v in got.items()}
        with open(SNAP, "w", encoding="utf-8", newline="\n") as f:
            json.dump(snap, f, ensure_ascii=False, sort_keys=True, separators=(",", ":"))
            f.write("\n")
    return _report(a, t0, stats, sorted(set(mism)), notes, lm, lstate, known=known)


def bit_key(be):
    return "%s|%s|%d|%s" % (os.path.basename(be["tcl"]), be["flat"], be["noconv"],
                            hashlib.sha1("\n".join(be["defs"]).encode()).hexdigest()[:12])


def run_quick(a, tmp, t0):
    if not os.path.exists(SNAP):
        print("SKIP:没有快照 models/extract_diff_snapshot.json(先跑一次 --full)")
        return 2
    snap = json.load(io.open(SNAP, encoding="utf-8"))
    lean_ok = lean_available(build=False)
    mism, notes, known = [], [], []
    stats = collections.Counter()
    items = []
    mans = {m["name"]: m for m in manifest_list()}
    #   ① 清单(各家族一份):Python 当场重算,和快照的 RTL / 固件值比
    for name in QUICK_MANIFESTS:
        mrec, sm = mans.get(name), snap["manifests"].get(name)
        if not mrec or not sm or not mrec["spec_path"]:
            mism.append("快档清单 %s 不在快照 / 没有层表(重跑 --full)" % name)
            continue
        spec = load_spec(mrec["spec_path"], mrec["extra"])
        kw, py, res = python_generate_envs(spec, mrec["fixed"])
        items += verdict_items(py)
        stats["清单(当场抽环境)"] += 1
        if sm.get("rtl_gen"):
            n, b = compare_hw(py, sm["rtl_gen"], "清单 %s [生成工程,快照]" % name, inputs_of_argv(generate_argv(kw)), known)
            stats["RTL(生成工程,快照):比过的变量值"] += n
            mism += b
        if sm.get("fw"):
            fw = sm["fw"] if sm.get("recipe_is_bit") else dict(sm["fw"], tin=None, tout=None, wt_bits=None, wt_cache=None, pad_tin=sm["fw"]["tin"])
            n, b, _ = compare_fw(py, spec, fw, "清单 %s [固件,快照]" % name)
            stats["固件(快照):比过的值 / 层"] += n
            mism += b
        sb = snap["bits"].get(sm.get("bit") or "")
        if sb and sm.get("recipe_is_bit"):
            n, b = compare_hw(py, sb, "清单 %s [交付 bit,快照]" % name)
            stats["RTL(交付 bit,快照):比过的变量值"] += n
            mism += b
    #   ② 快照里的随机导出器配置:Python 门禁当场重算(只是 effective_hw + hw_envs,很快)
    for r in snap["random"]:
        with capture() as cap, contextlib.redirect_stdout(io.StringIO()):
            gate = _gate_only(r["argv"])
        if gate is None:
            continue
        items += verdict_items(cap)
        stats["随机导出器配置(当场抽环境)"] += 1
        if r.get("rtl_gen"):
            n, b = compare_hw(cap, r["rtl_gen"], "随机导出 %s [快照]" % " ".join(r["argv"]), inputs_of_argv(r["argv"]), known)
            stats["RTL(随机,快照):比过的变量值"] += n
            mism += b
    #   ③ 交付 bit 现场展开一颗:第二来源本身还能跑,且和快照一致(RTL / 宏改了会在这里显出来)
    mrec = mans.get(QUICK_LIVE_BIT)
    be = bit_entry(mrec["manifest"]) if mrec else None
    if be:
        key = bit_key(be)
        r = wsl("command -v verilator >/dev/null || ls /nix/store/*-verilator-5.*/bin/verilator >/dev/null 2>&1 && echo ok", 60)
        if "ok" in r.stdout:
            ops = rtl_hw(elaborate("repo", (be["flat"], be["noconv"]), be["defs"], tmp), be["defs"])
            stats["RTL(交付 bit,现场展开)"] = os.path.basename(be["tcl"])
            if key in snap["bits"] and _strip(snap["bits"][key]) != _strip(ops):
                mism.append("交付 bit %s 现场展开和快照不同:%s vs %s(RTL 改了?重跑 --full)" % (be["tcl"], ops, snap["bits"][key]))
            elif key not in snap["bits"]:
                notes.append("交付 bit %s 的宏集不在快照里(重跑 --full 更新)" % be["tcl"])
        else:
            notes.append("没有 Verilator:现场展开跳过")
    #   ④ 全量那次交给 Lean 的每个不同的 (登记项, 环境)(含 DSE 候选域、第二来源构造的环境):Python 的 eval_pred 当场重算,
    #     和 Lean 比(premeval 编好时现场求值,否则比快照里记的 Lean 结论)。快档自己那几份清单的环境碰不到某些谓词的边界
    #     (负对照 eval_lt_le 就是这么漏的),全量的 2,097 个碰得到
    by_id = {pr["id"]: pr for prs in scope_preds().values() for pr in prs}
    for k in sorted(snap.get("lean") or {}):
        pid, _, ej = k.partition("|")
        pr = by_id.get(pid)
        if pr is None:
            notes.append("快照的 Lean 项 %s 不在登记表里了(登记表改了?重跑 --full)" % pid)
            continue
        env = json.loads(ej)
        items.append({"src": "snap", "id": pid, "where": "全量快照", "env": env, "py": bool(pc.eval_pred(pr["pred"], env))})
        stats["全量快照的 (登记项, 环境):Python 当场重算"] += 1
    lm, nl, lstate, _ = _lean_compare(items, tmp, lean_ok, cached=snap.get("lean"))
    stats["Lean vs Python:比过的项"] = nl
    return _report(a, t0, stats, sorted(set(mism)), notes, lm, lstate, known=known)


def _strip(ops):
    return {k: {kk: vv for kk, vv in v.items() if kk != "inst"} for k, v in ops.items()}


def _gate_only(argv):
    """导出器命令行 → 只跑到定理前提门禁(和 export() 开头同一个调用:_premise_gate),不写文件。"""
    import export_project
    try:
        i = inputs_of_argv(argv)
        return export_project._premise_check_module().check_export(
            i["keys"], tout_tier=i["tout_tier"], op_tout=i["op_tout"] or None, op_tin=i["op_tin"] or None,
            op_buf=export_project.bufs_from_defines(i["keys"], i["defines"], i["op_buf"]), dram_dw=i["dram_dw"],
            defines=i["defines"], rd_bits=256)
    except (ValueError, KeyError):
        return None


if __name__ == "__main__":
    sys.exit(main())
