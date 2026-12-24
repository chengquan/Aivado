#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""check_fmt_decl.py —— 格式登记的四处要一致(check_all 的 fmt-decl),以及 RTL 里不许直接比格式编号。

    python scripts/check_fmt_decl.py

格式在四个地方出现(docs/B6-逐算子精度-设计.md §3.1、§3.4):
  1. gui/ops_builtin.json 的 formats:每个 CSR 算子四个角色 act / wt / out / wt_scale 的全集(RTL 能编进去的)和 default(交付的选择);
     fmt_params:能裁的角色 → 例化参数、平铺顶层的宏、声明 WT_FMT_SUPPORTED 的壳文件;
  2. scripts/csr/specs/<算子>.json 的 fmt_set(生成的 <算子>_csr.v 的掩码默认值);
  3. RTL:壳里的 WT_FMT_SUPPORTED(能编进去的全集)、宏的默认值(`define <宏> 16'h....,交付的选择);
  4. models/precision_formats.json 的配方:act / wt / wt_scale / out 四个角色(DSE 拿它和第 1 处对)。
检查:
  decl  名字都是 src/operator/common/fmt/acc_fmt.vh 里的(格式、权重缩放);default 是全集的子集;旧键 precision 不许再出现;
        default(没写的角色 = 全集)== CSR 规格的 fmt_set;act / wt / out 多于一项的角色要有 fmt_params;
        fmt_params 的壳文件里 WT_FMT_SUPPORTED == 全集的掩码,宏的默认值 == default 的掩码;配方的四个角色都是合法名字。
  sel   src/ 下(生成的 *_csr.v 除外)没有 act_fmt / wt_fmt / out_fmt 与常数的直接比较 ——
        按格式分支一律写 fmt_in(SET, 分组, fmt) / fmt_is(SET, 格式, fmt) 或 generate if (SET & 分组),只编一种格式时才是常数(acc_fmt.vh 文件头)。
"""
import glob
import json
import os
import re
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
ACC_FMT_VH = os.path.join(ROOT, "src", "operator", "common", "fmt", "acc_fmt.vh")
ROLES = ("act", "wt", "out")


def vh_params(path=ACC_FMT_VH):
    """acc_fmt.vh 的 localparam → {名字: 整数}(按出现次序求值,后面的可以引用前面的)。"""
    text = re.sub(r"//[^\n]*", "", open(path, encoding="utf-8").read())
    env = {}
    for name, expr in re.findall(r"localparam\s*\[\d+:0\]\s*(\w+)\s*=\s*(.*?);", text, re.S):
        env[name] = vh_eval(expr, env)
    return env


def vh_eval(expr, env):
    """Verilog 常数表达式(只有 |、&、<<、括号、带宽度的字面量和名字)→ 整数。"""
    py = re.sub(r"\d+'h([0-9A-Fa-f_]+)", lambda m: str(int(m.group(1).replace("_", ""), 16)), expr)
    py = re.sub(r"\d+'d(\d+)", r"\1", py)
    return int(eval(" ".join(py.split()), {"__builtins__": {}}, env))


def mask(names, env, role="wt"):
    """角色的格式名 → 掩码:act / wt / out 按 ACC_FMT 位号,wt_scale 按 WT_SCALE 编码。"""
    pre = "WT_SCALE_" if role == "wt_scale" else "ACC_FMT_"
    return sum(1 << env[pre + n] for n in set(names))


def check_decl(errs):
    env = vh_params()
    fmts = {k[len("ACC_FMT_"):] for k in env if k.startswith("ACC_FMT_")}
    scales = {k[len("WT_SCALE_"):] for k in env if k.startswith("WT_SCALE_")}
    reg = json.load(open(os.path.join(ROOT, "gui", "ops_builtin.json"), encoding="utf-8"))
    src = {}
    for f in glob.glob(os.path.join(ROOT, "src", "**", "*.v*"), recursive=True):
        src[f] = open(f, encoding="utf-8", errors="replace").read()
    n_ops = 0
    for unit, ent in reg.items():
        if unit.startswith("__"):
            continue
        if "precision" in ent:
            errs.append("%s:还有旧键 precision(B6 起改成 formats / fmt_params)" % unit)
        if not ent.get("formats"):
            errs.append("%s:没有 formats" % unit)
            continue
        for op, fm in ent["formats"].items():
            n_ops += 1
            where = "%s.formats.%s" % (unit, op)
            for r in ROLES:
                if not fm.get(r):
                    errs.append("%s.%s:要是非空列表" % (where, r))
            for r in ROLES:
                bad = [x for x in fm.get(r, []) if x not in fmts]
                if bad:
                    errs.append("%s.%s:%s 不是 acc_fmt.vh 里的格式" % (where, r, ", ".join(bad)))
            bad = [x for x in fm.get("wt_scale", []) if x not in scales]
            if bad:
                errs.append("%s.wt_scale:%s 不是 acc_fmt.vh 里的权重缩放" % (where, ", ".join(bad)))
            dflt = {r: fm.get("default", {}).get(r, fm.get(r, [])) for r in ROLES + ("wt_scale",)}
            for r, v in fm.get("default", {}).items():
                if not set(v) <= set(fm.get(r, [])):
                    errs.append("%s.default.%s 不是全集的子集" % (where, r))
            spec_p = os.path.join(ROOT, "scripts", "csr", "specs", op + ".json")
            if not os.path.isfile(spec_p):
                errs.append("%s:没有寄存器规格 scripts/csr/specs/%s.json" % (where, op))
            else:
                fs = json.load(open(spec_p, encoding="utf-8")).get("fmt_set", {})
                for r in ROLES:
                    if set(fs.get(r, [])) != set(dflt[r]):
                        errs.append("%s.%s 的交付选择 %s ≠ %s.json 的 fmt_set.%s %s"
                                    % (where, r, sorted(dflt[r]), op, r, sorted(fs.get(r, []))))
            params = ent.get("fmt_params", {}).get(op, {})
            for r in ROLES:
                if len(fm.get(r, [])) > 1 and r not in params:
                    errs.append("%s.%s 有 %d 种格式,却没有 fmt_params(建 bit 时裁不了)" % (where, r, len(fm[r])))
            for r, p in params.items():
                rtl = os.path.join(ROOT, p["rtl"])
                text = src.get(os.path.normpath(rtl)) or (open(rtl, encoding="utf-8").read() if os.path.isfile(rtl) else "")
                #   权重格式(wt)在壳里声明 [15:0] WT_FMT_SUPPORTED;权重缩放(wt_scale)声明 [7:0] WT_SCALE_SUPPORTED
                sup = "WT_SCALE_SUPPORTED" if r == "wt_scale" else "WT_FMT_SUPPORTED"
                m = re.search(r"localparam\s*\[\d+:0\]\s*%s\s*=\s*(.*?);" % sup, re.sub(r"//[^\n]*", "", text), re.S)
                if not m:
                    errs.append("%s.fmt_params.%s:%s 里没有 %s" % (unit, op, p["rtl"], sup))
                elif vh_eval(m.group(1), env) != mask(fm[r], env, r):
                    errs.append("%s.%s:全集掩码 0x%04X ≠ %s 的 %s 0x%04X"
                                % (where, r, mask(fm[r], env, r), p["rtl"], sup, vh_eval(m.group(1), env)))
                dv = [re.search(r"`define\s+%s\s+(\S+)" % p["macro"], t) for t in src.values()]
                dv = [x.group(1) for x in dv if x]
                if len(dv) != 1:
                    errs.append("%s.fmt_params.%s:宏 %s 的默认值要在 src/ 里定义且只定义一次(找到 %d 处)" % (unit, op, p["macro"], len(dv)))
                elif vh_eval(dv[0], env) != mask(dflt[r], env, r):
                    errs.append("%s.%s:交付选择的掩码 0x%04X ≠ 宏 %s 的默认值 %s" % (where, r, mask(dflt[r], env, r), p["macro"], dv[0]))
    rec = json.load(open(os.path.join(ROOT, "models", "precision_formats.json"), encoding="utf-8"))["formats"]
    for k, f in rec.items():
        for r in ROLES:
            if f.get(r) not in fmts:
                errs.append("precision_formats.json %s.%s = %r 不是 acc_fmt.vh 里的格式" % (k, r, f.get(r)))
        if f.get("wt_scale") not in scales:
            errs.append("precision_formats.json %s.wt_scale = %r 不是 acc_fmt.vh 里的权重缩放" % (k, f.get("wt_scale")))
    return n_ops, len(rec)


SEL_RE = re.compile(r"\b(act|wt|out)_fmt\s*[!=]==?|[!=]==?\s*(act|wt|out)_fmt\b")


def check_sel(errs):
    n = 0
    for f in sorted(glob.glob(os.path.join(ROOT, "src", "**", "*.v"), recursive=True)):
        if f.endswith("_csr.v"):
            continue
        n += 1
        for i, line in enumerate(open(f, encoding="utf-8", errors="replace"), 1):
            code = line.split("//", 1)[0]
            if SEL_RE.search(code):
                errs.append("%s:%d 直接比较格式编号(改成 fmt_in(SET, 分组, fmt) 或 fmt_is(SET, 格式, fmt)):%s"
                            % (os.path.relpath(f, ROOT).replace(os.sep, "/"), i, line.strip()))
    return n


def main():
    errs = []
    n_ops, n_rec = check_decl(errs)
    n_v = check_sel(errs)
    for e in errs:
        print("  FAIL " + e)
    print("fmt-decl:%d 个 CSR 算子、%d 个配方;fmt-sel:%d 个 RTL 文件 —— %s"
          % (n_ops, n_rec, n_v, "PASS" if not errs else "%d 处不一致" % len(errs)))
    return 1 if errs else 0


if __name__ == "__main__":
    import aivado_io
    aivado_io.usage_if_help(__doc__, __file__)   # -h / --help:只印用法,不开跑
    try:
        sys.stdout.reconfigure(encoding="utf-8")
    except (AttributeError, ValueError):
        pass
    sys.exit(main())
