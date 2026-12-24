#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""噪声实验 / 搜索基线实验共用:从 models/dse.py 取真实的候选表。

这里不写任何延迟式、成本式、合法性规则:
  - 候选表 = dse.unified_best() 自己枚举、自己算的那张(返回值里的 recs)加上它按定理前提登记表
    (models/premises.json,经 premise_check.dse_candidate_violations)拒绝的点(返回值里的 refused);
  - 延迟 = 每条记录的 obj["value"](dse 的目标值,单位是拍);
  - 成本 = 每条记录的 luteq(C_LUTeq)和 budget(LUT / DSP / BRAM 估值);
  - 合法 = 每条记录的 selectable(dse 自己选型时用的那个集合);
  - 工具的选择 = 返回值里的 best_rec(dse._rd_pick 的结果)。
本文件只做两件事:把记录摊平成一行一个候选的表,以及把「为什么不可选」拆成几列(用 dse 自己的函数重算,
并断言和 selectable 一致,对不上就报错,不悄悄继续)。

路径全部相对仓库根(由本文件的位置推出),不含任何主机路径。
"""
import json
import os
import sys
import time

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(os.path.dirname(HERE))
for _p in (os.path.join(REPO, "models"), os.path.join(REPO, "scripts")):
    if _p not in sys.path:
        sys.path.insert(0, _p)

os.environ.setdefault("AIVADO_LANG", "en")      # dse 的提示文字用英文(只进 JSON 的备注字段)
import dse as D                                  # noqa: E402
from nb_io import ATTRS, OUT_DIR, read_json, rel, write_json   # noqa: E402,F401

BOARD = "zcu102"

#   论文的七个模型 -> 仓库里交付的层表(models/nets/<键>.json)
MODELS = [
    ("resnet20", "ResNet-20"),
    ("vgg16", "VGG-16"),
    ("resnet50", "ResNet-50"),
    ("vit_small", "ViT-S"),
    ("deit_small", "DeiT-S"),
    ("gpt2_small", "GPT-2"),
    ("qwen05b", "Qwen-0.5B"),
]

#   候选的属性 ATTRS(在 nb_io.py):搜索基线用它做编码,噪声实验按其中几项分组。每个候选的属性元组在一个模型里唯一(下面有断言)。


def load_model(key):
    with open(os.path.join(REPO, "models", "nets", key + ".json"), encoding="utf-8") as f:
        return json.load(f)


def _tier_attrs(tier):
    """MX 档 -> (kind, lib, rows, rd_dw, dat_log2, wt_log2)。kind:0 不用 MX,1 现有 RTL 的行数档,2 缓存档(面积没量过)。"""
    if tier is None:
        return 0, "-", 0, 0, 0, 0
    lib = tier.get("mask") or ("base" if tier.get("rtl") else "buf")
    if tier.get("rows") is not None:
        return 1, lib, int(tier["rows"]), int(tier.get("rd_dw") or 256), 0, 0
    return 2, lib, 0, 0, int(tier.get("dat_log2") or 0), int(tier.get("wt_log2") or 0)


def _rd_attrs(rd, tout):
    bits, _gw, cw = D.rd_key(rd)
    gw_raw = int((rd or D.RD_DEFAULT).get("gemm_wt") or 0)
    rows = gw_raw // D.gemm_native_bits(tout) if gw_raw else 0
    return bits, rows, cw


def _label(c):
    """给人看的一行配置(阵列写成 Tin×Tout,和论文、清单的写法一致)。"""
    s = "%dx%d" % (c["tin"], c["tout"])
    if c["buf"] is not None:
        s += " buf=%dK" % (c["buf"] // 1024)
    s += " " + c["prec_desc"]
    if c["attrs"]["mx_kind"] == 1:
        s += " MX%dr/%d" % (c["attrs"]["mx_rows"], c["attrs"]["mx_rd_dw"])
        if c["attrs"]["mx_lib"] != "base":
            s += "(lib %s)" % c["attrs"]["mx_lib"]
    elif c["attrs"]["mx_kind"] == 2:
        s += " MXbuf d%d/w%d" % (c["attrs"]["mx_dat_log2"], c["attrs"]["mx_wt_log2"])
    s += " rd=%d" % c["attrs"]["rd_bits"]
    if c["attrs"]["gemm_rows"]:
        s += " gemm_rows=%d" % c["attrs"]["gemm_rows"]
    if c["has_conv"]:
        s += " conv_wt=%d" % c["attrs"]["conv_wt"]
    return s


def enumerate_space(key, timing_repeats=0):
    """一个模型的真实候选空间。返回 dict:
       cands   候选列表(dse 算过的在前,前提登记表拒绝的在后),每个候选:
               idx / attrs / label / value(dse 目标值,拍;被登记表拒绝的没有估值 = None)/ legal(= dse 的 selectable)/
               luteq / lut / dsp / bram(预算检查用的估值,含读通路面积)/ flags(不可选的原因,各列独立)/ rd_key
       pick    dse 选的那个候选的 idx
       recs    和 cands 前段一一对应的 dse 原始记录(只在进程内用,不进 JSON)
       meta    模型、目标函数、预算、计数、(可选)计时
    """
    model = load_model(key)
    D.set_board(BOARD)
    prec = D.model_precision(model)
    t0 = time.perf_counter()
    per_layer = D.explore(model)
    t1 = time.perf_counter()
    ub = D.unified_best(model, per_layer)
    t2 = time.perf_counter()
    if ub is None:
        raise SystemExit("%s: dse.unified_best returned None (nothing fits)" % key)
    plan = ub["precision"]
    pcands = plan["cands"]
    has_conv = "conv_wt" in D.rd_ops_present(model)
    lut_cap = D.ZCU102_LUT * D.LUT_BUDGET_FRAC
    cands, recs = [], []

    def prec_desc(ci):
        c = pcands[ci]
        return c.get("desc") or ("INT8" if prec == "int8" else "FP16")

    for r in ub["recs"]:
        ci = next(i for i, c in enumerate(pcands) if c is r["cand"])
        a = r["cand"]["assign"]
        tier, rd, tout, tin = r["tier"], r["rd"], r["tout"], r["tin"]
        kind, lib, rows, rd_dw, dl, wl = _tier_attrs(tier)
        bits, grow, cw = _rd_attrs(rd, tout)
        bc = r["budget"]
        #   「为什么不可选」逐列重算(全部是 dse 自己的函数 / 记录里的字段):
        tier_cal = tier is None or bool(tier.get("calibrated"))
        fmt_area = bool(D._formats_area_ok(a))
        rd_legal = bool(D.rd_narrow_legal(model, tout, rd)[0])
        in_tree = bool(r["rd_in_tree"])
        default_ok = in_tree and bool(D.rd_default_ok(model, rd, tout))
        mx_area_known = tier is None or D.mx_area(tier) is not None
        num_ok = (bc["lut"] <= lut_cap and bc["dsp"] <= D.ZCU102_DSP
                  and (bc.get("bram") is None or bc["bram"] <= D.ZCU102_BRAM_TILE))
        other_ok = (not r["over_tier"]) and tier_cal and fmt_area and rd_legal and default_ok
        #   自检:预算这一项能由记录里的数复原;selectable = 预算过 且 其余几项都过
        if bool(bc["ok"]) != (num_ok and mx_area_known):
            raise AssertionError("%s: budget flag cannot be reproduced for %r" % (key, (tout, tin, r["buf"], ci)))
        if bool(r["selectable"]) != (other_ok and bool(bc["ok"])):
            raise AssertionError("%s: selectable flag cannot be reproduced for %r" % (key, (tout, tin, r["buf"], ci)))
        c = {
            "idx": len(cands), "tout": tout, "tin": tin, "buf": r["buf"] if prec == "int8" else None,
            "prec_idx": ci, "prec_desc": prec_desc(ci), "has_conv": has_conv,
            "attrs": {"tout": tout, "tin_ratio": tin // tout, "buf": r["buf"] if prec == "int8" else 0, "prec": ci,
                      "mx_kind": kind, "mx_lib": lib, "mx_rows": rows, "mx_rd_dw": rd_dw, "mx_dat_log2": dl, "mx_wt_log2": wl,
                      "rd_bits": bits, "gemm_rows": grow, "conv_wt": cw if has_conv else 0},
            "value": r["obj"]["value"], "legal": bool(r["selectable"]),
            "luteq": r["luteq"], "lut": bc["lut"], "dsp": bc["dsp"], "bram": bc.get("bram"),
            "other_ok": other_ok, "mx_area_known": mx_area_known,
            "flags": {"premise_refused": False, "over_tier": bool(r["over_tier"]),
                      "over_budget": not num_ok, "mx_area_unknown": not mx_area_known,
                      "mx_tier_uncalibrated": not tier_cal, "format_area_unknown": not fmt_area,
                      "rd_would_hang": not rd_legal, "rd_not_in_tree": not in_tree,
                      "rd_not_default": in_tree and not default_ok},
            "premise_ids": [],
        }
        c["label"] = _label(c)
        cands.append(c)
        recs.append(r)
    n_eval = len(cands)
    #   登记表拒绝的点:dse 按 (Tout, Tin, 缓存, 精度方案) 记一条,不往下算;候选域里它们各有 rd_options 那么多个点
    for rf in ub["refused"]:
        tout, tin, buf, ci = rf["tout"], rf["tin"], rf["buf"], rf["cand"]
        for rd in D.rd_options(model, tout, {}):
            bits, grow, cw = _rd_attrs(rd, tout)
            c = {
                "idx": len(cands), "tout": tout, "tin": tin, "buf": buf, "prec_idx": ci, "prec_desc": prec_desc(ci),
                "has_conv": has_conv,
                "attrs": {"tout": tout, "tin_ratio": tin // tout, "buf": buf, "prec": ci, "mx_kind": 0, "mx_lib": "-",
                          "mx_rows": 0, "mx_rd_dw": 0, "mx_dat_log2": 0, "mx_wt_log2": 0,
                          "rd_bits": bits, "gemm_rows": grow, "conv_wt": cw if has_conv else 0},
                "value": None, "legal": False, "luteq": None, "lut": None, "dsp": None, "bram": None,
                "other_ok": False, "mx_area_known": True,
                "flags": {"premise_refused": True, "over_tier": False, "over_budget": False, "mx_area_unknown": False,
                          "mx_tier_uncalibrated": False, "format_area_unknown": False, "rd_would_hang": False,
                          "rd_not_in_tree": False, "rd_not_default": False},
                "premise_ids": list(rf["ids"]),
            }
            c["label"] = _label(c)
            cands.append(c)
    keys = [tuple(c["attrs"][a] for a in ATTRS) for c in cands]
    if len(set(keys)) != len(keys):
        raise AssertionError("%s: candidate attribute tuples are not unique" % key)
    pick = next(i for i, r in enumerate(recs) if r is ub["best_rec"])
    legal_vals = [c["value"] for c in cands if c["legal"]]
    meta = {
        "model": key, "net": rel(os.path.join(REPO, "models", "nets", key + ".json")),
        "model_name": model.get("name"), "precision_base": prec, "n_layers": len(model["layers"]),
        "objective": {k: ub["objective"][k] for k in ("kind", "prompt_len", "gen_len", "ctx")},
        "board": D.BOARD, "budget": {"lut_total": D.ZCU102_LUT, "lut_frac": D.LUT_BUDGET_FRAC, "lut_cap": lut_cap,
                                     "dsp": D.ZCU102_DSP, "bram36": D.ZCU102_BRAM_TILE},
        "rd_min_gain": float(D.platform_registry()["min_gain"]["value"]),
        "precision_candidates": [prec_desc(i) for i in range(len(pcands))],
        "precision_excluded": len(plan.get("excluded", [])),
        "n_candidates": len(cands), "n_estimated": n_eval, "n_premise_refused": len(cands) - n_eval,
        "n_legal": len(legal_vals), "pick_idx": pick,
        "pick_is_min_latency": cands[pick]["value"] == min(legal_vals),
        "soc_freq_hz": D.SOC_FREQ_HZ,
        "time_explore_s": t1 - t0, "time_unified_best_s": t2 - t1,
    }
    if timing_repeats:
        te, tu = [], []
        for _ in range(timing_repeats):
            a = time.perf_counter()
            pl = D.explore(model)
            b = time.perf_counter()
            D.unified_best(model, pl)
            c2 = time.perf_counter()
            te.append(b - a)
            tu.append(c2 - b)
        te.sort()
        tu.sort()
        meta["time_explore_s"] = te[len(te) // 2]
        meta["time_unified_best_s"] = tu[len(tu) // 2]
        meta["time_repeats"] = timing_repeats
    return {"cands": cands, "recs": recs, "pick": pick, "meta": meta, "model_obj": model}


def tool_pick(recs, idxs, values):
    """用 dse 自己的选择函数(_rd_pick:每种平台位宽取最好的,再从窄到宽取第一个不慢于最好 3% 的)在给定的候选子集、
    给定的(可能加了噪声的)目标值上选一个。idxs = 候选号列表,values = 同长度的目标值。返回选中的候选号。"""
    mg = float(D.platform_registry()["min_gain"]["value"])
    view = [{"rd": recs[i]["rd"], "obj": {"value": v}, "luteq": recs[i]["luteq"], "_i": i} for i, v in zip(idxs, values)]
    b = D._rd_pick(view, mg)
    return None if b is None else b["_i"]
