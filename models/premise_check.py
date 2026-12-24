#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""premise_check.py —— 定理前提登记表的检查器(改进清单第 31 / 34 项)。每条生成路径都调这一个模块。

登记表是 models/premises.json,由 Lean 生成(formal/AivadoFormal/Premises.lean → `lake exe premises`,
scripts/check_premises.py 重新生成并逐字比对),这里**不写任何一条前提**,只负责:
  1. 从一次导出 / 生成的参数(算子、Tout、Tin、DRAM 位宽、构建宏)和模型的层表算出每个作用域的参数环境;
  2. 用 JSON 里的谓词逐项求值(语义和 Lean 的 `P.eval` 一样:⌈a/b⌉ 在 b = 0 时为 0,a mod 0 = a);
  3. 不满足的拒绝,报错里写出是哪一条前提、它保护的定理、这里的参数值;
  4. 自定义算子:有 Lean 模型(spec 的 "formal" 块)才算有形式化保证;没有的只有显式写了
     "no_formal_guarantee": true 才收,并在 CLI / GUI / 导出工程的 README 里标出来;两样都没有的拒绝,列出要补什么。

调用的地方(各一个薄钩子):
  gui/export_project.py export()           —— 所有导出(aivado generate、GUI 导出、跳过 DSE 的手工画布、shell 的 write_project)
                                              都走它:在写任何文件之前 require_export(...)
  models/dse_to_build.py generate_project —— 有模型时再加层表那几项(layer:*)
  models/dse.py                            —— DSE 选完配置后同样查一遍(DSE 输出);候选域里先按 layer:conv 那几项筛
                                              (dse_candidate_violations,2026-12-10 起:conv.wt_group 以前只在选完之后查)
  gui/acc_win_export.py _export_params    —— GUI 在弹导出对话框之前把违反项列成「拦截导出的问题」
  gui/custom_ops.py validate()             —— 登记自定义算子时就查 formal / no_formal_guarantee

命令行:
  python models/premise_check.py --doc                 印 docs/定理前提登记表.md(scripts/check_premises.py --write 用)
  python models/premise_check.py models/nets/vgg16.json  对一个模型按 DSE 的选择查一遍
"""
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
REGISTRY_PATH = os.path.join(HERE, "premises.json")
if os.path.join(ROOT, "scripts") not in sys.path:
    sys.path.insert(0, os.path.join(ROOT, "scripts"))
from aivado_i18n import T  # noqa: E402

#   带阵列口、走 Dse.burst_exact 那条约束的算子和它的 pw(INT8 4、FP16 8;同 scripts/check_axi_param_consistency.py)
ARRAY_PW = {"convint8": 4, "convdw": 4, "conv": 8, "matrix": 8, "elem": 8}
CONV_OPS = ("convint8", "convdw", "conv")
INT8_CONV_OPS = ("convint8", "convdw")
MX_E5M2_BIT = 9                 # models/mx/mx_formats.py:MXFP8_E5M2
CONV_WT_INT4_MASK = 0x0001      # CONV_WT_FMT_SET = 16'h0001:INT8 卷积的 INT4 权重档(conv_top.v 的 WT_DW = 4);别的(缺省 16'h0002)= INT8
MX_KMAX_DEFAULT = 8192
MX_ROWS_DEFAULT = 1

_REG = None


class PremiseError(ValueError):
    """配置违反了某条定理前提(str(e) 是给用户看的整段话)。ValueError 的子类:导出器的调用方原来就接 ValueError。"""


def load_registry():
    global _REG
    if _REG is None:
        with open(REGISTRY_PATH, encoding="utf-8") as f:
            _REG = json.load(f)
    return _REG


def reload_registry():
    global _REG
    _REG = None
    return load_registry()


# ------------------------------------------------------------------ 求值(和 Lean 的 E.eval / P.eval 同义)

def _cdiv(a, b):
    return (a + b - 1) // b if b else 0


def eval_expr(e, env):
    if "lit" in e:
        return int(e["lit"])
    if "var" in e:
        return int(env[e["var"]])          # 缺变量 = 作用域的环境没给全:KeyError(程序错,self_check 会抓)
    op = e["op"]
    if op == "pow2":                       # 2^a(第二个生成器的定点位宽用;Aivado 的登记项不用)
        return 2 ** eval_expr(e["args"][0], env)
    a, b = (eval_expr(x, env) for x in e["args"])
    if op == "add":
        return a + b
    if op == "mul":
        return a * b
    if op == "cdiv":
        return _cdiv(a, b)
    if op == "mod":
        return a % b if b else a
    if op == "sub":                        # 自然数减法:不够减时为 0(和 Lean 的 Nat.sub 一样)
        return a - b if a > b else 0
    raise ValueError("unknown expr op %r" % op)


def eval_pred(p, env):
    op = p["op"]
    if op == "true":
        return True
    if op in ("le", "lt", "eq"):
        a, b = (eval_expr(x, env) for x in p["args"])
        return a <= b if op == "le" else a < b if op == "lt" else a == b
    if op == "mem":
        return eval_expr(p["args"][0], env) in [int(x) for x in p["set"]]
    if op in ("and", "or", "imp"):
        x, y = p["args"]
        if op == "and":
            return eval_pred(x, env) and eval_pred(y, env)
        if op == "or":
            return eval_pred(x, env) or eval_pred(y, env)
        return (not eval_pred(x, env)) or eval_pred(y, env)
    raise ValueError("unknown pred op %r" % op)


def pred_vars(p, out=None):
    out = set() if out is None else out
    if isinstance(p, dict):
        if "var" in p:
            out.add(p["var"])
        for x in p.get("args", []):
            pred_vars(x, out)
    return out


# ------------------------------------------------------------------ 参数环境

def _defines_map(defines):
    out = {}
    for d in defines or []:
        d = str(d)
        if "=" in d:
            k, v = d.split("=", 1)
            out[k.strip()] = v.strip()
        else:
            out[d.strip()] = "1"
    return out


def _int(v, default=None):
    try:
        if isinstance(v, str) and "'h" in v:
            return int(v.split("'h", 1)[1], 16)
        return int(v, 0) if isinstance(v, str) else int(v)
    except (TypeError, ValueError):
        return default


def effective_hw(keys, tout_tier=8, op_tout=None, op_tin=None, op_buf=None, dram_dw=32, defines=None, rd_bits=256):
    """一次导出的有效硬件参数(和导出器 / 生成器用的同一套规则):每个算子的 Tout / Tin、DRAM 宽、卷积权重缓存、MX 参数。"""
    op_tout = op_tout or {}
    op_tin = op_tin or {}
    op_buf = op_buf or {}
    dm = _defines_map(defines)
    tier = int(tout_tier or 8)
    tout = {k: int(op_tout.get(k, tier)) for k in keys}
    #   全局 base_Tin:TIN_T* / CI8_TIN_T* 宏(TOP_defines.vh:都不给 = 16);Tout = 32 的全局档没给宏时导出器补 TIN_T32
    g_tin = None
    for m in sorted(dm):
        mm = re.match(r"(?:CI8_)?TIN_T(\d+)$", m)
        if mm:
            g_tin = max(g_tin or 0, int(mm.group(1)))
    if g_tin is None:
        #   导出器 _acc_macros:Tout = 32 时补 TIN_T32;有算子的 per-op Tin = 64 时补的是 TIN_T64 + CI8_TIN_T64(64×32 档),
        #     没有 per-op Tin 的卷积算子跟着拿 64(2026-12-10 抽取差分:FP conv 这里原来按 32 算,RTL 是 64)
        g_tin = (64 if any(int(v) == 64 for k, v in op_tin.items() if k in keys) else 32) if tier == 32 else 16
    tin = {k: int(op_tin.get(k, g_tin)) for k in keys if k in CONV_OPS}
    #   卷积权重缓存(字节):WT_BUF_LOG2_OVR(位数的 log2)> 画布的 wt_buf_log2bits > RTL 缺省(dse_to_build.ci8_default_wt_log2)
    #   卷积权重位宽:CONV_WT_FMT_SET = 16'h0001 是 INT4 档(权重 SRAM 一行 TIN·4 位,同样的位数装两倍的权重),否则 INT8
    wt_buf, wt_bits = {}, {}
    for k in keys:
        if k not in INT8_CONV_OPS:
            continue
        lg = _int(dm.get("WT_BUF_LOG2_OVR")) or _int((op_buf.get(k) or {}).get("wt_buf_log2bits"))
        if not lg:
            t = tout[k]
            lg = 20 if t <= 16 else 21 if t <= 32 else 22
        wt_buf[k] = (1 << int(lg)) // 8
        wt_bits[k] = 4 if _int(dm.get("CONV_WT_FMT_SET"), 0) == CONV_WT_INT4_MASK else 8
    mx = None
    if "mx" in keys:
        b = op_buf.get("mx") or {}
        mask = _int(dm.get("MX_WT_FMT_SET"), 0) or 0
        mx = {"kmax": _int(b.get("mx_kmax")) or _int(dm.get("MX_KMAX")) or MX_KMAX_DEFAULT,
              "mx_rows": _int(b.get("mx_rows")) if b.get("mx_rows") is not None else (_int(dm.get("MX_ROWS")) or MX_ROWS_DEFAULT),
              "has_e5m2": 1 if (mask >> MX_E5M2_BIT) & 1 else 0}
    return {"keys": list(keys), "tout": tout, "tin": tin, "dram_dw": int(dram_dw or 32), "wt_buf": wt_buf, "wt_bits": wt_bits,
            "mx": mx, "rd_bits": int(rd_bits or 256)}


def hw_envs(hw):
    """[(作用域, 在哪, 环境)]:op:array / op:conv / hw:mx。"""
    out = []
    for k in hw["keys"]:
        if k in ARRAY_PW:
            out.append(("op:array", k, {"tout": hw["tout"][k], "pw": ARRAY_PW[k], "dram_dw": hw["dram_dw"]}))
        if k in CONV_OPS:
            out.append(("op:conv", k, {"tout": hw["tout"][k], "tin": hw["tin"][k]}))
    if hw.get("mx"):
        out.append(("hw:mx", "mx", dict(hw["mx"])))
    return out


def _deployed(L):
    """部署的形状(同 dse.layer_cost 开头 / Dse.lean Layer.dep):im2col 的 conv 变成 cin·ky·kx 的 1×1;fc 的核按 1。"""
    if L.get("im2col") and L.get("type") in ("conv", "convres"):
        L = dict(L, cin=int(L["cin"]) * int(L.get("ky", 1)) * int(L.get("kx", 1)), ky=1, kx=1, im2col=False)
    if L.get("type") == "fc":
        L = dict(L, ky=1, kx=1)
    return L


def layer_envs(model, hw, wt_bits=None):
    """有模型时:[(作用域, 层名, 环境)]:layer:conv / layer:dw / layer:mx。
    wt_bits:按层表下标给每层的权重位宽(DSE 的候选域用:精度方案逐层给,dse.conv_wt_bits);不给就用 hw 的(CONV_WT_FMT_SET)。"""
    out = []
    keys = hw["keys"]
    cop = next((k for k in INT8_CONV_OPS if k in keys), None)
    for i, L0 in enumerate((model or {}).get("layers") or []):
        if not isinstance(L0, dict) or L0.get("only"):
            continue
        name = str(L0.get("name") or "#%d" % i)
        typ = L0.get("type")
        if typ in ("conv", "convres", "fc") and cop:
            L = _deployed(L0)
            if L0.get("depthwise"):
                if "convdw" in keys or "depthwise" in keys:
                    out.append(("layer:dw", name, {"ky": int(L.get("ky", 1)), "kx": int(L.get("kx", 1))}))
                continue
            wb = int(wt_bits[i]) if wt_bits is not None else hw["wt_bits"][cop]
            out.append(("layer:conv", name, {"cin": int(L.get("cin", 0) or 0), "ky": int(L.get("ky", 1)),
                                             "kx": int(L.get("kx", 1)), "tout": hw["tout"][cop],
                                             "tin": hw["tin"][cop], "wt_buf": hw["wt_buf"][cop], "wt_bits": wb}))
        elif typ == "proj" and hw.get("mx"):
            out.append(("layer:mx", name, {"k": int(L0.get("cin", 0) or 0), "n": int(L0.get("cout", 0) or 0),
                                           "kmax": hw["mx"]["kmax"]}))
    return out


# ------------------------------------------------------------------ 自定义算子

def builtin_keys():
    with open(os.path.join(ROOT, "gui", "ops_builtin.json"), encoding="utf-8") as f:
        return {k for k in json.load(f) if not k.startswith("__")}


def _custom_specs():
    gui = os.path.join(ROOT, "gui")
    if gui not in sys.path:
        sys.path.insert(0, gui)
    try:
        import custom_ops
        return custom_ops.loaded_specs()
    except Exception:
        return {}


def what_to_supply():
    return T("要有形式化保证,在算子登记里加一个 \"formal\" 块:\n"
             "      \"formal\": {\"lean_module\": \"formal/AivadoFormal/<你的>.lean\"(算子的 Lean 模型),\n"
             "                 \"theorems\": [\"<定理名>\", ...](它的正确性定理,lake build 要能编过),\n"
             "                 \"vectors\": \"<目录或文件>\"(Lean 生成的对拍向量,co-sim 用)}\n"
             "    没有这些也能导出,但要显式写 \"no_formal_guarantee\": true(GUI 注册对话框里勾「无形式化保证」),"
             "导出工程的 README 会标明这个算子没有形式化保证。",
             "for a formal guarantee add a \"formal\" block to the operator entry:\n"
             "      \"formal\": {\"lean_module\": \"formal/AivadoFormal/<yours>.lean\" (the operator's Lean model),\n"
             "                 \"theorems\": [\"<theorem name>\", ...] (its correctness theorems; lake build must accept them),\n"
             "                 \"vectors\": \"<dir or file>\" (Lean-generated vectors for co-simulation)}\n"
             "    Without them the operator can still be exported, but only with an explicit \"no_formal_guarantee\": true "
             "(tick \"no formal guarantee\" in the GUI registration dialog); the exported README then says the operator "
             "has no formal guarantee.")


def custom_formal_status(key, spec):
    """("formal", 说明) | ("unverified", 说明) | ("refused", 原因)。"""
    fm = spec.get("formal") if isinstance(spec, dict) else None
    if isinstance(fm, dict) and fm:
        probs = []
        mod = str(fm.get("lean_module") or "")
        mod_abs = os.path.join(ROOT, mod) if mod else ""
        if not mod or not os.path.isfile(mod_abs):
            probs.append(T("lean_module「%s」不在仓库里", "lean_module \"%s\" is not in the repository") % mod)
        thms = [str(t) for t in (fm.get("theorems") or [])]
        if not thms:
            probs.append(T("没列定理(theorems)", "no theorems listed"))
        elif mod and os.path.isfile(mod_abs):
            txt = open(mod_abs, encoding="utf-8").read()
            for t in thms:
                if not re.search(r"^\s*theorem\s+%s\b" % re.escape(t.split(".")[-1]), txt, re.M):
                    probs.append(T("定理 %s 不在 %s 里", "theorem %s is not in %s") % (t, mod))
        vec = str(fm.get("vectors") or "")
        if not vec or not os.path.exists(os.path.join(ROOT, vec)):
            probs.append(T("对拍向量(vectors)「%s」不在", "vectors \"%s\" not found") % vec)
        if probs:
            return "refused", T("自定义算子「%s」的 formal 块不完整:%s", "custom operator \"%s\": incomplete formal block: %s") % (
                key, "; ".join(probs))
        return "formal", T("自定义算子「%s」:Lean 模型 %s,定理 %s", "custom operator \"%s\": Lean model %s, theorems %s") % (
            key, mod, ", ".join(thms))
    if isinstance(spec, dict) and spec.get("no_formal_guarantee") is True:
        return "unverified", T("自定义算子「%s」没有形式化保证(登记里写了 no_formal_guarantee)",
                               "custom operator \"%s\" has no formal guarantee (no_formal_guarantee is set)") % key
    return "refused", T("自定义算子「%s」既没有 Lean 模型(formal 块)也没有显式声明 no_formal_guarantee,不导出。\n    %s",
                        "custom operator \"%s\" has neither a Lean model (formal block) nor an explicit no_formal_guarantee; "
                        "not exported.\n    %s") % (key, what_to_supply())


def custom_spec_errors(key, spec):
    """gui/custom_ops.validate 用:登记时就要有 formal 块或 no_formal_guarantee。返回错误列表。"""
    st, msg = custom_formal_status(key, spec)
    return [msg] if st == "refused" else []


# ------------------------------------------------------------------ 检查

class Result:
    def __init__(self):
        self.violations = []        # [(premise, where, env)]
        self.checked = []           # [(premise id, where)]
        self.custom = []            # [(key, status, msg)]
        self.hw = None              # effective_hw(...) 的结果(保证合同 assurance_contract 用)
        self.model = None           # 有模型时的层表
        self.inputs = None          # check_export 的参数(保证合同记下来,check_contracts.py --verify 照它重算)
        self.envs = []              # [(作用域, 在哪, 环境)]:求值过的每个环境(= Lean 的 Admissible envs 的那张表)
        self.struct = []            # [(规则 id, 说明)]:生成器的结构规则(硬件里没有这条路;不是定理前提,见 struct_violations)
        self.evaluator = None       # lean_recheck 之后:{"kind": "lean" / "python", "items": n, "why": …}(生成门禁用的是哪个求值器)
        self.eval_disagree = []     # [(premise, where, env, python 的结论, lean 的输出)]:两个求值器不一样的项(有一项就拒绝)

    @property
    def ok(self):
        return (not self.violations and not self.struct and not self.eval_disagree
                and not any(st == "refused" for _, st, _ in self.custom))

    def unverified(self):
        return [(k, m) for k, st, m in self.custom if st == "unverified"]

    def message(self):
        reg = load_registry()
        vars_doc = {v["name"]: v for v in reg["vars"]}
        lines = []
        for pr, where, env in self.violations:
            used = sorted(pred_vars(pr["pred"]))
            vals = ", ".join("%s=%s" % (v, env[v]) for v in used)
            lines.append(T("★定理前提 %s 不满足(%s):%s", "★theorem premise %s violated (%s): %s")
                         % (pr["id"], where, pr["zh"] if T("zh", "en") == "zh" else pr["en"]))
            lines.append(T("    条件:%s;这里 %s", "    condition: %s; here %s") % (pr["pred_text"], vals))
            lines.append(T("    它保护的定理:%s(formal/AivadoFormal/)", "    protects: %s (formal/AivadoFormal/)")
                         % ", ".join(pr["theorems"]))
            if pr.get("breaks"):
                lines.append(T("    违反时的反例定理:%s", "    counterexample theorems: %s") % ", ".join(pr["breaks"]))
            _ = vars_doc
        for pr, where, env, py, ln in self.eval_disagree:
            used = sorted(pred_vars(pr["pred"]))
            lines.append(T("★求值器不一致 %s(%s):Python 判 %s,Lean 的求值器输出 %s;条件 %s,这里 %s。这是工具的问题,不是配置的问题:"
                           "先 `cd formal && lake build premeval`(求值器可能是旧的),还不一致就报告",
                           "★evaluator disagreement on %s (%s): Python says %s, the Lean evaluator printed %s; condition %s, "
                           "here %s. This is a tool problem, not a configuration problem: run `cd formal && lake build "
                           "premeval` (the evaluator may be stale) and report it if it persists")
                         % (pr["id"], where, py, ln, pr["pred_text"], ", ".join("%s=%s" % (v, env.get(v)) for v in used)))
        for rid, msg in self.struct:
            lines.append(T("★生成器规则 %s:%s", "★generator rule %s: %s") % (rid, msg))
        for k, st, msg in self.custom:
            if st == "refused":
                lines.append("★" + msg)
        if lines:
            lines.append(T("按 docs/定理前提登记表.md 改配置;这些配置建出来的硬件不在定理覆盖的范围里,所以不生成。",
                           "fix the configuration (every premise is listed in models/premises.json, generated from "
                           "formal/AivadoFormal/Premises.lean); hardware built from it is outside what the theorems cover, "
                           "so nothing is generated."))
        return "\n".join(lines)

    def summary(self):
        """一行:查了几项、都过了;外加自定义算子的「无形式化保证」提示。"""
        ids = sorted({i for i, _ in self.checked})
        s = T("定理前提:%d 项检查(%s)全部满足", "theorem premises: %d checks (%s) all hold") % (len(self.checked), ", ".join(ids))
        for k, m in self.unverified():
            s += "\n" + "⚠ " + m
        return s


def _run(res, envs):
    by_scope = {}
    for pr in load_registry()["premises"]:
        if pr.get("pred") is not None:
            by_scope.setdefault(pr["scope"], []).append(pr)
    for scope, where, env in envs:
        res.envs.append((scope, where, dict(env)))
        for pr in by_scope.get(scope, []):
            res.checked.append((pr["id"], where))
            if not eval_pred(pr["pred"], env):
                res.violations.append((pr, where, env))
    return res


def struct_violations(keys, defines=None, op_buf=None):
    """生成器的结构规则:要的组合在 RTL 里根本没有接线(不是某条定理的前提,所以不进登记表;违反时同样拒绝生成)。
    fuse.no_wide_wt:融合算子 convdw(convdw_shell)没有单独的权重读口 M_AXI_WT_*,卷积权重和激活走同一个 M_AXI;
      卷积 512 位权重装载(ACC_CONV_WT_RD512 / CONV_WT_RD_DW > 256 / 画布上 conv_wt_rd_dw > 256)只接在 convint8(conv_shell)上,
      生成的顶层也只给 convint8 接宽口(src/operator/top/gen_acc_top.py _has_conv_wt_rd512)。画布上只有 convdw 时这个宏
      要么不起作用(融合壳照旧 256 位,DSE / 报告按 512 算的延迟就不对),要么把平台的 512 位读口打开却没有算子接;
      这个组合从来没有联合仿真过(2026-12-10 冻结回归 D9)。DSE 那边 rd_in_tree 本来就不选它(platform_rd.json 的
      not_with_depthwise);这里把命令行 / GUI / 手写宏的路径也拦住。同时有 convint8 时宽口归 convint8,不拦。"""
    dm = _defines_map(defines)
    out = []
    conv_wide = ("ACC_CONV_WT_RD512" in dm or (_int(dm.get("CONV_WT_RD_DW"), 256) or 256) > 256
                 or any((_int(((op_buf or {}).get(k) or {}).get("conv_wt_rd_dw"), 256) or 256) > 256 for k in INT8_CONV_OPS))
    if "convdw" in (keys or []) and "convint8" not in (keys or []) and conv_wide:
        out.append(("fuse.no_wide_wt", T(
            "融合算子 convdw 没有单独的权重读口,卷积的 512 位权重装载(ACC_CONV_WT_RD512 / CONV_WT_RD_DW)只接在 convint8 上;"
            "这个组合硬件里没有、也没有仿真过。去掉宏,或者用 convint8 + depthwise",
            "the fused operator convdw has no separate weight read port; the 512-bit conv weight intake "
            "(ACC_CONV_WT_RD512 / CONV_WT_RD_DW) is wired only on convint8. The hardware does not have this combination "
            "and it has never been simulated. Drop the macro, or use convint8 + depthwise")))
    return out


def check_export(keys, tout_tier=8, op_tout=None, op_tin=None, op_buf=None, dram_dw=32, defines=None,
                 rd_bits=256, model=None, custom_specs=None, **_ignored):
    """一次导出 / 生成的参数(export_project.export 的那套)+ 可选的模型 → Result。"""
    keys = list(keys or [])
    res = Result()
    hw = effective_hw(keys, tout_tier, op_tout, op_tin, op_buf, dram_dw, defines, rd_bits)
    res.hw, res.model = hw, model
    res.inputs = {"keys": keys, "tout_tier": tout_tier, "op_tout": op_tout or {}, "op_tin": op_tin or {},
                  "op_buf": op_buf or {}, "dram_dw": dram_dw, "defines": list(defines or []), "rd_bits": rd_bits}
    envs = hw_envs(hw)
    if model is not None:
        envs += layer_envs(model, hw)
    _run(res, envs)
    res.struct = struct_violations(keys, defines, op_buf)
    bk = builtin_keys()
    specs = custom_specs if custom_specs is not None else None
    for k in keys:
        if k in bk:
            continue
        if specs is None:
            specs = _custom_specs()
        st, msg = custom_formal_status(k, specs.get(k, {}))
        res.custom.append((k, st, msg))
    return res


#   DSE 候选域用的作用域:环境里带着候选本身(Tout、Tin、权重缓存、权重位宽)的那几个。layer:dw / layer:mx 的谓词只看层表和
#     不在 DSE 维度里的构建参数(核大小;KMAX 由 dse_to_build.pick_mx_kmax 按层表定),选哪个候选都一样,留在生成路径上查;
#     op:conv(conv.tin_range)由 dse.tin_choices_for 管,op:array(array.read_half)由读通路合法性(rd_narrow_legal)管。
DSE_DOMAIN_SCOPES = ("layer:conv",)


def dse_candidate_violations(model, tout, tin, wt_buf, wt_bits=None):
    """DSE 候选域(dse.unified_best)用:INT8 卷积模型的一个候选 (Tout, Tin, 权重缓存字节, 逐层权重位宽) 违反的登记项 id(排好序;
    空 = 登记表允许)。环境和生成路径同一个构造器(effective_hw + layer_envs:同样的部署形状、同样的变量),谓词照登记表求值(_run),
    这里不写任何一条前提的式子。Lean 那边是 DseCert.regOk(同一张表的 Premise.registry)。"""
    cop = "convdw" if any(isinstance(L, dict) and L.get("depthwise") for L in (model or {}).get("layers") or []) else "convint8"
    lg = (int(wt_buf) * 8).bit_length() - 1
    assert (1 << lg) == int(wt_buf) * 8, "权重缓存 %r 字节不是 2 的幂" % wt_buf
    hw = effective_hw([cop], tout_tier=int(tout), op_tin={cop: int(tin)}, defines=["WT_BUF_LOG2_OVR=%d" % lg])
    res = _run(Result(), [e for e in layer_envs(model, hw, wt_bits) if e[0] in DSE_DOMAIN_SCOPES])
    return sorted({pr["id"] for pr, _, _ in res.violations})


# ------------------------------------------------------------------ 生成门禁:Lean 编出来的求值器
#   check_export / _run 用 Python 的 eval_pred 按 models/premises.json 的语法树求值。生成门禁(require_export、
#   dse_to_build.generate_project)在这之后把求值过的每个 (登记项, 环境) 交给 `lake exe premeval`(formal/PremEvalMain.lean)
#   再算一遍:那个程序用的是登记表**自己的** Lean 谓词(Premise.allEntries 的 pred)和 Lean 里定义的 P.eval,不读 JSON。
#   放行的条件 = 两个求值器对每一项都判「成立」;Lean 判不成立的拒绝,两边不一样的也拒绝(eval_disagree)。
#   这一步管不到的:参数环境仍然是 Python 从导出参数 / 构建宏 / 层表算出来的(信任边界 trust:py_params,
#   scripts/check_extract_diff.py 对它做差分检查);DSE 候选域的筛选(dse_candidate_violations)仍然只用 Python。
#   求值器没编 / 比源码旧 / 这台机器没有 WSL 时退回只用 Python,并在报告里写明(AIVADO_PREMISE_EVAL=lean 时改成报错)。
FORMAL_DIR = os.path.join(ROOT, "formal")
PREMEVAL_BIN = os.path.join(FORMAL_DIR, ".lake", "build", "bin", "premeval")
PREMEVAL_SRC = ("AivadoFormal/Premises.lean", "AivadoFormal/PremiseCover.lean", "PremEvalMain.lean")
EVAL_MODE_ENV = "AIVADO_PREMISE_EVAL"       # auto(缺省:有就用)/ lean(必须用,没有就报错)/ python(不用)


def _wsl_path(p):
    p = os.path.abspath(p).replace("\\", "/")
    m = re.match(r"^([A-Za-z]):/(.*)$", p)
    return "/mnt/%s/%s" % (m.group(1).lower(), m.group(2)) if m else p


def premeval_state():
    """(能用吗, 不能用的原因)。旧 = 求值器比它的 Lean 源文件早(改了登记表没重编)。"""
    if not os.path.isfile(PREMEVAL_BIN):
        return False, T("Lean 求值器没编(cd formal && lake build premeval)",
                        "the Lean evaluator is not built (cd formal && lake build premeval)")
    bt = os.path.getmtime(PREMEVAL_BIN)
    for rel in PREMEVAL_SRC:
        sp = os.path.join(FORMAL_DIR, rel)
        if os.path.isfile(sp) and os.path.getmtime(sp) > bt:
            return False, T("Lean 求值器比 formal/%s 旧(cd formal && lake build premeval)",
                            "the Lean evaluator is older than formal/%s (cd formal && lake build premeval)") % rel
    if os.name == "nt" and not shutil.which("wsl"):
        return False, T("这台机器没有 WSL(Lean 求值器是 WSL 里编的)", "no WSL on this machine (the Lean evaluator is built in WSL)")
    return True, ""


def lean_eval_items(items, timeout=120):
    """[(登记项 id, 环境)] → ['1' / '0' / '?原因'],顺序同输入。一次进程调用;失败抛 RuntimeError。"""
    tmp = tempfile.mkdtemp(prefix="premeval_")
    try:
        path = os.path.join(tmp, "items.json")
        with open(path, "w", encoding="utf-8", newline="\n") as f:
            json.dump({"items": [{"id": i, "env": e} for i, e in items]}, f)
        if os.name == "nt":
            cmd = ["wsl", "-e", _wsl_path(PREMEVAL_BIN), _wsl_path(path)]
            extra = {"creationflags": getattr(subprocess, "CREATE_NO_WINDOW", 0)}
        else:
            cmd, extra = [PREMEVAL_BIN, path], {}
        r = subprocess.run(cmd, capture_output=True, text=True, encoding="utf-8", errors="replace", timeout=timeout, **extra)
    finally:
        shutil.rmtree(tmp, ignore_errors=True)
    lines = [x for x in (r.stdout or "").splitlines() if x.strip()]
    if r.returncode != 0 or not lines or lines[-1] != "#n=%d" % len(items):
        raise RuntimeError("premeval rc %d: %s" % (r.returncode, ((r.stderr or "") + (r.stdout or ""))[-300:]))
    return lines[:-1]


def lean_recheck(res, mode=None):
    """生成门禁的第二步(见上面的说明)。改 res.violations(以 Lean 为准)、res.eval_disagree、res.evaluator,返回 res。"""
    mode = (mode or os.environ.get(EVAL_MODE_ENV) or "auto").strip().lower()
    by_scope = {}
    for pr in load_registry()["premises"]:
        if pr.get("pred") is not None:
            by_scope.setdefault(pr["scope"], []).append(pr)
    items = [(pr, where, env) for scope, where, env in res.envs for pr in by_scope.get(scope, [])]
    res.evaluator = {"kind": "python", "items": len(items), "why": ""}
    if mode == "python":
        res.evaluator["why"] = "%s=python" % EVAL_MODE_ENV
        return res
    usable, why = premeval_state()
    out = None
    if usable and items:
        try:
            out = lean_eval_items([(pr["id"], {v: env[v] for v in sorted(pred_vars(pr["pred"]))}) for pr, _w, env in items])
        except Exception as e:           # 超时、WSL 起不来、输出不完整
            usable, why = False, "premeval: %s" % str(e)[:200]
    if not usable:
        if mode == "lean":
            raise PremiseError(T("%s=lean 但 Lean 求值器不能用:%s", "%s=lean but the Lean evaluator is unusable: %s")
                               % (EVAL_MODE_ENV, why))
        res.evaluator["why"] = why
        return res
    viol, bad = [], []
    for (pr, where, env), ln in zip(items, out or []):
        py = bool(eval_pred(pr["pred"], env))
        if ln == "1" and py:
            continue
        if ln == "0" and not py:
            viol.append((pr, where, env))
        else:
            bad.append((pr, where, env, py, ln))
            if ln == "0":
                viol.append((pr, where, env))
    res.violations, res.eval_disagree = viol, bad
    res.evaluator = {"kind": "lean", "items": len(items), "why": ""}
    return res


def evaluator_line(res):
    """报告里的一行:生成门禁用的是哪个求值器。"""
    ev = getattr(res, "evaluator", None)
    if not ev:
        return ""
    if ev["kind"] == "lean":
        return T("定理前提的求值器:Lean 编出来的 premeval(登记表自己的 Lean 谓词;%d 项,和 Python 的求值逐项相同)",
                 "premise evaluator: the compiled Lean evaluator premeval (the registry's own Lean predicates; %d items, "
                 "each equal to the Python evaluation)") % ev["items"]
    return T("定理前提的求值器:只有 Python(%s);%d 项没有经过 Lean 求值器",
             "premise evaluator: Python only (%s); %d items were not re-evaluated by the Lean evaluator") % (ev["why"], ev["items"])


def require_export(keys, **kw):
    """不满足就抛 PremiseError;满足时返回 Result(调用方把 summary() 印进报告 / README)。"""
    res = lean_recheck(check_export(keys, **kw))
    if not res.ok:
        raise PremiseError(res.message())
    return res


DRAM_DW_CHOICES = (32, 64, 128, 256)     # DRAM 节点的下拉(gui/acc_nodes.py DramNode)


def min_dram_dw(keys, op_tout=None, tout_tier=8, op_tin=None):
    """GUI 铺示例画布时的默认 DRAM 宽:先要满足登记表(逐档求值 op:array 那几项),再要「一笔突发不用拆」——
    读口不窄于算子口的一半(pw·Tout ≤ DRAM_DW,Lean 的 pReadHalf,readHalf_burst)。从 DRAM 节点的下拉里挑最窄的;都不满足时给最宽的。
    2026-12-09 起 array.read_half 换成拆突发的谓词(降宽比整除 256),更窄的读口也合法(只是慢);默认宽度不跟着变窄。"""
    hw = effective_hw(keys, tout_tier, op_tout, op_tin, None, 256, None)
    need = max([ARRAY_PW[k] * hw["tout"][k] for k in hw["keys"] if k in ARRAY_PW] or [0])
    for d in DRAM_DW_CHOICES:
        if d < need:
            continue
        res = check_export(keys, tout_tier=tout_tier, op_tout=op_tout, op_tin=op_tin, dram_dw=d, custom_specs={})
        if not any(pr["scope"] == "op:array" for pr, _, _ in res.violations):
            return d
    return DRAM_DW_CHOICES[-1]


def check_model(model, fixed=None):
    """DSE 对这个模型的选择(dse_to_build.export_kwargs)+ 层表 → Result。"""
    import dse_to_build
    kw = dse_to_build.export_kwargs(model, fixed)
    return check_export(model=model, **kw)


def readme_section(res, lang="zh"):
    """导出工程 README 的「形式化保证」一节。"""
    ids = sorted({i for i, _ in res.checked})
    unv = res.unverified()
    frm = [(k, m) for k, st, m in res.custom if st == "formal"]
    if lang == "en":
        s = ["## Formal guarantees (theorem premises)", "",
             "The exporter evaluated %d premise checks from the premise registry (models/premises.json, generated from "
             "formal/AivadoFormal/Premises.lean; see docs/定理前提登记表.md in the main repository): %s -- all hold."
             % (len(res.checked), ", ".join(ids) or "none apply")]
        for k, m in frm:
            s.append("- %s" % m)
        if unv:
            s += ["", "### ⚠ Operators WITHOUT a formal guarantee", ""]
            for k, m in unv:
                s.append("- `%s`: %s" % (k, m))
            s += ["", "These operators were exported because their entry says `no_formal_guarantee: true`. "
                  "Nothing in formal/ covers them; to change that supply a Lean model, its theorems and Lean-generated "
                  "co-simulation vectors (the `formal` block of the operator entry)."]
    else:
        s = ["## 形式化保证(定理前提)", "",
             "导出时按定理前提登记表(models/premises.json,由 formal/AivadoFormal/Premises.lean 生成;主仓库的 "
             "docs/定理前提登记表.md)查了 %d 项:%s —— 全部满足。" % (len(res.checked), ", ".join(ids) or "没有适用的")]
        for k, m in frm:
            s.append("- %s" % m)
        if unv:
            s += ["", "### ⚠ 没有形式化保证的算子", ""]
            for k, m in unv:
                s.append("- `%s`:%s" % (k, m))
            s += ["", "这些算子能导出,是因为登记里显式写了 `no_formal_guarantee: true`。formal/ 里没有任何东西覆盖它们;"
                  "要有保证,补 Lean 模型、它的定理和 Lean 生成的 co-sim 向量(算子登记的 `formal` 块)。"]
    return "\n".join(s) + "\n"


def append_readme(dest, res):
    """把 readme_section 追加到导出目录的 README(中英两份都有就都加)。"""
    for name in ("README.md", "README.zh.md", "README.en.md"):
        p = os.path.join(dest, name)
        if not os.path.isfile(p):
            continue
        txt = open(p, encoding="utf-8").read()
        en = name == "README.en.md" or (name == "README.md" and txt.lstrip().startswith("# Aivado exported project"))
        with open(p, "a", encoding="utf-8", newline="\n") as f:
            f.write("\n" + readme_section(res, "en" if en else "zh"))


# ------------------------------------------------------------------ 文档 / 自检

KIND_ZH = {"static": "生成时静态检查", "dse": "DSE 约束", "elab": "RTL 展开期报错", "start_check": "硬件起跑检查",
           "fsm_monitor": "FSM 定理 + co-sim 监视器", "runtime": "运行时上报", "firmware": "固件生成"}
SCOPE_ZH = {"soc": "整颗 SoC", "op:array": "带阵列口的算子(convint8 / convdw / conv / matrix / elem)",
            "op:conv": "卷积算子(convint8 / convdw / conv)", "hw:mx": "MX 算子的构建参数",
            "layer:conv": "层表:卷积 / fc 层(有模型时)", "layer:dw": "层表:depthwise 层(有模型时)",
            "layer:mx": "层表:MX 执行的投影层(有模型时)", "call:gemm": "一次 GEMM 调用的寄存器",
            "call:mx": "一次 MX 调用的寄存器", "call:nest": "一次调用的 DMA 循环次数",
            "call:dw": "一次 depthwise 调用的寄存器", "fsm": "结构(FSM)",
            "runtime": "运行时", "data": "数据(打包 / 固件写进 DRAM 的内容)"}


def _theorem_file(name):
    """定理在 formal/AivadoFormal/ 的哪个文件(按最后一段名字搜 `theorem <名>`)。"""
    short = name.split(".")[-1]
    d = os.path.join(ROOT, "formal", "AivadoFormal")
    pat = re.compile(r"^\s*theorem\s+%s\b" % re.escape(short), re.M)
    hits = []
    for fn in sorted(os.listdir(d)):
        if fn.endswith(".lean") and fn != "Premises.lean":
            if pat.search(open(os.path.join(d, fn), encoding="utf-8").read()):
                hits.append(fn)
    return hits


def render_doc():
    reg = load_registry()
    out = ["# 定理前提登记表", "",
           "> 生成文件:`python scripts/check_premises.py --write` 从 `models/premises.json` 生成(那份 JSON 又是 "
           "`formal/AivadoFormal/Premises.lean` 用 `lake exe premises` 印出来的)。别手改,改 Lean 那边再重新生成;"
           "check_all 的 `premises` 一项逐字比对。", "",
           "每个当作「保证」用的算子定理都有前提。这张表列出每一条前提:写成配置参数上的谓词、它保护的定理、违反时的反例定理,"
           "以及由谁来保证 —— 生成时的静态检查(`models/premise_check.py`,CLI generate / DSE 输出 / GUI 导出含手工画布 / "
           "自定义算子都调它)、DSE 约束、RTL 展开期报错、硬件起跑检查(拒绝集合)、FSM 定理 + co-sim 监视器、运行时总线错误上报、固件生成。",
           "`Premises.lean` 第 3 节的连接引理证明了:谓词求值为真 ⇒ 对应定理的那条假设成立。", "",
           "## 总表", "",
           "| 前提 | 作用域 | 条件 | 保护的定理 | 由谁保证 |", "|---|---|---|---|---|"]
    for pr in reg["premises"]:
        g = "<br>".join("%s:`%s`" % (KIND_ZH.get(x["kind"], x["kind"]), x["ref"]) for x in pr["guards"])
        cond = ("`%s`" % pr["pred_text"]) if pr.get("pred_text") else "(没有静态谓词)"
        out.append("| `%s` %s | %s | %s | %s | %s |" % (pr["id"], pr["zh"], SCOPE_ZH.get(pr["scope"], pr["scope"]), cond,
                                                     "<br>".join("`%s`" % t for t in pr["theorems"]), g))
    out += ["", "## 逐项", ""]
    for pr in reg["premises"]:
        out.append("### `%s`" % pr["id"])
        out.append("")
        out.append("%s。 / %s." % (pr["zh"], pr["en"]))
        out.append("")
        out.append("- 作用域:%s(`%s`)" % (SCOPE_ZH.get(pr["scope"], pr["scope"]), pr["scope"]))
        if pr.get("pred_text"):
            out.append("- 条件:`%s`" % pr["pred_text"])
        else:
            out.append("- 条件:没有静态谓词 —— 结构上由 FSM 保证 / 运行时上报,配置改不动它")
        for key, label in (("theorems", "保护的定理"), ("breaks", "违反时的反例定理"), ("dse_proof", "DSE 侧的证明")):
            if pr.get(key):
                out.append("- %s:%s" % (label, ", ".join("`%s`(%s)" % (t, ", ".join(_theorem_file(t)) or "?")
                                                          for t in pr[key])))
        for x in pr["guards"]:
            out.append("- 保证:%s —— `%s`" % (KIND_ZH.get(x["kind"], x["kind"]), x["ref"]))
        if pr.get("pred") is not None and pr["scope"] in ("op:array", "op:conv", "hw:mx", "layer:conv", "layer:dw", "layer:mx"):
            out.append("- 检查器规则:`models/premise_check.py` 按 id `%s` 求值;反例配置在 `models/test_premise_check.py`" % pr["id"])
        if pr.get("gap"):
            out.append("- 没覆盖的:%s" % pr["gap"])
        out.append("")
    out += render_cover_doc()
    out += render_sound_doc()
    out += ["## 变量", "", "| 名字 | 作用域 | 含义 |", "|---|---|---|"]
    for v in reg["vars"]:
        out.append("| `%s` | %s | %s |" % (v["name"], v["scope"], v["zh"]))
    out += ["", "## 自定义算子", "",
            "没有 Lean 模型的自定义算子只有显式写了 `\"no_formal_guarantee\": true`(GUI 注册对话框里勾「无形式化保证」)才收;"
            "导出时 CLI / GUI 的报告和导出工程的 README 都会标出来。两样都没有的,注册和导出都拒绝,报错里列出要补的:",
            "", "```", what_to_supply_zh(), "```", ""]
    return "\n".join(out)


COVER_PATH = os.path.join(HERE, "premise_cover.json")
COVER_CLASS_ZH = {"lemma": "连接引理", "theorem": "库里的定理", "entry": "另一项登记(非静态保证人)", "struct": "构造上成立",
                  "quant": "有界量词的守卫", "scope": "定理的适用范围 / 情形", "env": "环境假设", "trust": "信任边界",
                  "pred": "登记的谓词", "bind": "参数 ↔ 配置变量"}


SOUND_PATH = os.path.join(HERE, "premise_sound.json")


def load_cover():
    with open(COVER_PATH, encoding="utf-8") as f:
        return json.load(f)


def load_sound():
    with open(SOUND_PATH, encoding="utf-8") as f:
        return json.load(f)


def render_sound_doc():
    """「语义」一节:从 models/premise_sound.json(Lean 印的,每条都是内核检查过的定理)生成。"""
    try:
        snd = load_sound()
    except OSError:
        return []
    sm = snd["summary"]
    out = ["## 语义:每条被保护定理的可采纳形式(内核检查)", "",
           "`formal/AivadoFormal/PremiseSound.lean` 的 `#gen_premise_admissible` 按上面的分类表,为每条被保护定理 T **生成**陈述和证明,"
           "交给 Lean 内核检查:", "",
           "    Admissible.T : ∀ env, RegistryOK S_T env → ∀ x̄, Residual_T(env, x̄) → T 的结论", "",
           "`RegistryOK S env`:作用域在 S 里、带谓词的每一项,谓词在 env 上求值为真。Residual_T 是生成的(不手写):"
           "定理里归为 scope / quant / struct / env / trust / entry 的假设,加上用到的连接引理里的 bind(参数 = 配置变量)"
           "—— 后者就是 Python 取参数那一步,只测过。全部合起来是 `%s`。"
           "「相对完备」只对这 %d 条定理和它们写出来的假设成立;没有写成定理的性质不在里面。" % (sm["aggregate"], sm["admissible_theorems"]), "",
           "共 %d 条 `Admissible.*`、%d 条 `DseAdmissible.*`(DSE 的输出 ⇒ 谓词);剩余假设 %d 条:%s。" % (
               sm["admissible_theorems"], sm["dse_admissible_theorems"], sm["residual_hypotheses"],
               "、".join("%s %d" % (COVER_CLASS_ZH.get(k, k), v) for k, v in sm["residual_by_class"].items())), "",
           "| 定理 | 生成的定理 | RegistryOK 的作用域 | 剩余假设 |", "|---|---|---|---|"]
    for t in snd["theorems"]:
        rs = ", ".join(sorted({r["class"] for r in t["residuals"]})) or "—"
        out.append("| `%s` | `%s` | %s | %d(%s) |" % (t["theorem"], t["admissible"].split("Admissible.", 1)[-1],
                                                   ", ".join(t["scopes"]) or "—", len(t["residuals"]), rs))
    out += ["", "DSE 一侧:"]
    for d in snd["dse"]:
        out.append("- `%s`(%s,`%s`)" % (d["admissible"], d["entry"], d["dse_proof"]))
    out.append("")
    return out


def sound_self_check():
    """premise_sound.json 和 premise_cover.json 对得上:被检查的每条定理都有一条生成的 Admissible.*。"""
    try:
        snd, cov = load_sound(), load_cover()
    except OSError:
        return ["models/premise_sound.json 不在(python scripts/check_premises.py --write)"]
    have = {t["theorem"] for t in snd["theorems"]}
    probs = ["%s 没有生成的 Admissible 定理" % t["name"] for t in cov["theorems"] if t["name"] not in have]
    if snd["summary"].get("unmatched", 0):
        probs.append("premise_sound.json:有对不上的分类")
    return probs


def render_cover_doc():
    """「假设完备性」一节:从 models/premise_cover.json(Lean 印的)生成。"""
    try:
        cov = load_cover()
    except OSError:
        return []
    sm = cov["summary"]
    out = ["## 假设完备性(Lean 机器检查)", "",
           "`formal/AivadoFormal/PremiseCover.lean` 的 `#check_premise_cover` 在 `lake build` 时枚举每个被保护定理类型里**全部** "
           "Prop 类型的 binder,逐条核对它由谁消掉;有一条没归类、或者写的连接引理和假设不是同一个命题(isDefEq,定理和引理的 ∀ 都换成元变量,"
           "引理的配置环境和 ∃ 见证不许被特化),就编不过。下表是它印出来的报告(`models/premise_cover.json`)。", "",
           "共 %d 项登记、%d 个定理(登记表直接引用 %d 个,另 %d 个是被「库里的定理」一类引进来的)、%d 条假设;"
           "连接引理 %d 条,它们自己的 %d 条假设同样逐条归类。" % (
               sm["entries"], sm["theorems"], sm["registry_theorems"], sm["theorems"] - sm["registry_theorems"],
               sm["hypotheses"], sm["lemmas"], sm["lemma_hypotheses"]), "",
           "| 类 | 定理的假设 | 连接引理的假设 |", "|---|---|---|"]
    for k, zh in COVER_CLASS_ZH.items():
        a, b = sm["by_class"].get(k, 0), sm["lemma_by_class"].get(k, 0)
        if a or b:
            out.append("| %s(`%s`) | %d | %d |" % (zh, k, a, b))
    out += ["", "### 每一项的连接引理", "", "| 登记项 | 连接引理(discharge = 消掉定理的一条假设;compose = 证明里用到定理,谓词决定实例) |", "|---|---|"]
    for e in cov["entries"]:
        ls = ", ".join("`%s`(%s)" % (l["name"].split(".")[-1], l["kind"]) for l in e["lemmas"]) or "—(没有静态谓词)"
        out.append("| `%s` | %s |" % (e["id"], ls))
    out += ["", "### 逐个定理", ""]
    for t in cov["theorems"]:
        inst = ", ".join("%s := %s" % kv for kv in t["instance"].items())
        out.append("- `%s`(%s)%s%s" % (t["name"], ", ".join(t["entries"]) or "被引用",
                                      ":没有假设" if not t["hyps"] else "", ";实例 " + inst if inst else ""))
        for h in t["hyps"]:
            ref = (" `%s`" % h["ref"].split(".")[-1]) if h["ref"] else ""
            cj = ("#%d" % h["conj"]) if "conj" in h else ""
            out.append("  - `%s : %s` —— %s%s%s%s" % (h["name"], h["type"], COVER_CLASS_ZH[h["class"]], ref, cj,
                                                     (":" + h["why"]) if h["why"] else ""))
    out += ["", "### DSE 一侧(`dse_proof`:DSE 的输出满足前提)", "",
            "每条 dse_proof 定理的假设也逐条归类;有谓词的项,每条 dse_proof 定理都要有一条桥引理,结论逐字是这一项的谓词求值为真,"
            "假设是变量绑定或那条定理结论的合取项(isDefEq 核对)。", ""]
    for d in cov.get("dse_proofs", []):
        out.append("- `%s`(%s):桥引理 %s" % (d["name"], d["entry"],
                                          ", ".join("`%s`" % b.split(".")[-1] for b in d["bridges"]) or "—"))
        for h in d["hyps"]:
            out.append("  - `%s : %s` —— %s:%s" % (h["name"], h["type"], COVER_CLASS_ZH[h["class"]], h["why"]))
    out += ["", "### 信任边界(每个工程的保证合同都列)", ""]
    for t in cov["trust_boundary"]:
        out.append("- `%s`:%s" % (t["id"], t["zh"]))
    out.append("")
    return out


def cover_self_check():
    """premise_cover.json 和登记表对得上(Lean 不在时也做):登记表的每个定理都在报告里、每条假设都有类。"""
    probs = []
    try:
        cov = load_cover()
    except OSError:
        return ["models/premise_cover.json 不在(python scripts/check_premises.py --write)"]
    reg = load_registry()
    names = {t["name"] for t in cov["theorems"]}
    for pr in reg["premises"]:
        for t in pr["theorems"]:
            if t not in names:
                probs.append("%s:定理 %s 不在 premise_cover.json 里(PremiseCover.lean 的 hypTable 没有这一行?)" % (pr["id"], t))
    ids = [e["id"] for e in cov["entries"]]
    if ids != [p["id"] for p in reg["premises"]]:
        probs.append("premise_cover.json 的登记项和 premises.json 不一致")
    for t in cov["theorems"]:
        for h in t["hyps"]:
            if h["class"] not in COVER_CLASS_ZH or h["class"] in ("pred", "bind"):
                probs.append("%s 的假设 %s 类别 %s 不对" % (t["name"], h["name"], h["class"]))
    n = sum(len(t["hyps"]) for t in cov["theorems"])
    if n != cov["summary"]["hypotheses"]:
        probs.append("premise_cover.json 的计数和明细对不上(%d / %d)" % (n, cov["summary"]["hypotheses"]))
    for e in cov["entries"]:
        pr = next(p for p in reg["premises"] if p["id"] == e["id"])
        if pr.get("pred") is not None and not e["lemmas"]:
            probs.append("%s 有谓词但没有连接引理" % e["id"])
    dse = {(d["entry"], d["name"]): d for d in cov.get("dse_proofs", [])}
    for pr in reg["premises"]:
        for t in pr.get("dse_proof", []):
            d = dse.get((pr["id"], t))
            if d is None:
                probs.append("%s:dse_proof %s 不在 premise_cover.json 里" % (pr["id"], t))
            elif pr.get("pred") is not None and not d["bridges"]:
                probs.append("%s:dse_proof %s 没有桥引理" % (pr["id"], t))
    return probs


def what_to_supply_zh():
    import aivado_i18n
    old = aivado_i18n.LANG
    aivado_i18n.LANG = "zh"
    try:
        return what_to_supply()
    finally:
        aivado_i18n.LANG = old


#   每个作用域的环境给哪些变量(self_check 拿它核对 JSON 的谓词没有用到环境给不出来的变量)
SCOPE_VARS = {"op:array": {"tout", "pw", "dram_dw"}, "op:conv": {"tout", "tin"},
              "hw:mx": {"kmax", "mx_rows", "has_e5m2"},
              "layer:conv": {"cin", "ky", "kx", "tout", "tin", "wt_buf", "wt_bits"}, "layer:dw": {"ky", "kx"},
              "layer:mx": {"k", "n", "kmax"},
              "call:gemm": {"n", "k", "t", "m", "apw", "wt_rows", "act_rows"},
              "call:mx": {"addr_or", "wt_base", "rd512"}, "call:nest": {"cnt_min"},
              "call:dw": {"line_stride", "win", "lane_bytes"}}


def self_check():
    """结构检查,返回问题列表(scripts/check_premises.py 调)。"""
    reg = load_registry()
    probs = []
    known = {v["name"] for v in reg["vars"]}
    ids = [p["id"] for p in reg["premises"]]
    for i in set(ids):
        if ids.count(i) > 1:
            probs.append("id %s 重复" % i)
    for pr in reg["premises"]:
        if not pr["theorems"]:
            probs.append("%s:没有定理" % pr["id"])
        if not pr["guards"]:
            probs.append("%s:没有保证人" % pr["id"])
        if pr.get("pred") is not None:
            vs = pred_vars(pr["pred"])
            if vs - known:
                probs.append("%s:谓词用了没登记的变量 %s" % (pr["id"], sorted(vs - known)))
            if pr["scope"] not in SCOPE_VARS:
                probs.append("%s:作用域 %s 检查器不认识" % (pr["id"], pr["scope"]))
            elif vs - SCOPE_VARS[pr["scope"]]:
                probs.append("%s:作用域 %s 的环境给不出 %s" % (pr["id"], pr["scope"], sorted(vs - SCOPE_VARS[pr["scope"]])))
        for t in pr["theorems"] + pr.get("breaks", []) + pr.get("dse_proof", []):
            if not _theorem_file(t):
                probs.append("%s:定理 %s 在 formal/AivadoFormal/ 里找不到" % (pr["id"], t))
        for gd in pr["guards"]:
            path = gd["ref"].split(" ")[0].split("(")[0].split(":")[0]
            if "/" in path and not any(ch in path for ch in "*<"):
                if not os.path.exists(os.path.join(ROOT, path)):
                    probs.append("%s:保证人引用的 %s 不在仓库里" % (pr["id"], path))
    #   环境构造器给的变量和 SCOPE_VARS 一致(拿一个全算子的配置走一遍)
    hw = effective_hw(["convint8", "conv", "matrix", "elem", "mx"], 16, defines=["MX_KMAX=8192"])
    for scope, _, env in hw_envs(hw):
        if set(env) != SCOPE_VARS[scope]:
            probs.append("hw_envs 的 %s 给的变量 %s ≠ %s" % (scope, sorted(env), sorted(SCOPE_VARS[scope])))
    return probs + cover_self_check() + sound_self_check()


def main(argv):
    try:
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    except (AttributeError, ValueError):
        pass
    if argv[:1] == ["--doc"]:
        sys.stdout.write(render_doc())
        return 0
    if not argv:
        print(__doc__)
        return 2
    sys.path.insert(0, HERE)
    import dse
    rc = 0
    for a in argv:
        model = dse._load_spec(dse.resolve_net_arg(a), T("层表", "layer table"), expect=None)
        res = check_model(model)
        print("%s: %s" % (a, res.summary() if res.ok else res.message()))
        rc |= 0 if res.ok else 1
    return rc


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
