#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""结果文件的读写(不依赖 models/dse.py,基线和报告脚本只用这个文件读数据)。

候选表单独放一份 noise-baselines-candidates.json,一行一个候选(紧凑写法,不然七个模型两千多个候选要 2.5 MB):
  [说明, [属性值…(次序 = 文件头的 attrs)], 估的延迟(拍;登记表拒绝的是 null), 合法 0/1, C_LUTeq, LUT, DSP, BRAM36,
   别的条件都过 0/1, MX 面积量过 0/1, [不可选的原因在文件头 flags 里的序号…], [违反的登记表条目…]]
"""
import json
import os

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(os.path.dirname(HERE))
OUT_DIR = os.path.join(REPO, "docs", "paper-data-2026-12-16")

ATTRS = ["tout", "tin_ratio", "buf", "prec", "mx_kind", "mx_lib", "mx_rows", "mx_rd_dw", "mx_dat_log2", "mx_wt_log2",
         "rd_bits", "gemm_rows", "conv_wt"]
FLAGS = ["premise_refused", "over_tier", "over_budget", "mx_area_unknown", "mx_tier_uncalibrated", "format_area_unknown",
         "rd_would_hang", "rd_not_in_tree", "rd_not_default"]
CAND_FILE = "noise-baselines-candidates.json"


def rel(path):
    return os.path.relpath(path, REPO).replace("\\", "/")


def write_json(name, obj):
    os.makedirs(OUT_DIR, exist_ok=True)
    path = os.path.join(OUT_DIR, name)
    with open(path, "w", encoding="utf-8", newline="\n") as f:
        json.dump(obj, f, ensure_ascii=False, indent=1)
        f.write("\n")
    return path


def read_json(name):
    with open(os.path.join(OUT_DIR, name), encoding="utf-8") as f:
        return json.load(f)


def write_candidates(models):
    """models = {模型键: 候选列表(nb_common.enumerate_space 的 cands)}。"""
    os.makedirs(OUT_DIR, exist_ok=True)
    path = os.path.join(OUT_DIR, CAND_FILE)
    dumps = lambda o: json.dumps(o, ensure_ascii=False, separators=(",", ":"))
    with open(path, "w", encoding="utf-8", newline="\n") as f:
        f.write('{"_doc":%s,\n"attrs":%s,\n"flags":%s,\n"models":{\n' % (
            dumps("dse.py 自己枚举的候选表(ZCU102),一行一个候选;列的含义见 scripts/paper_exp/nb_io.py。由 nb_space.py 写。"),
            dumps(ATTRS), dumps(FLAGS)))
        keys = list(models)
        for ki, k in enumerate(keys):
            f.write("%s:[\n" % dumps(k))
            cs = models[k]
            for ci, c in enumerate(cs):
                row = [c["label"], [c["attrs"][a] for a in ATTRS], c["value"], int(c["legal"]), c["luteq"], c["lut"], c["dsp"],
                       c["bram"], int(c["other_ok"]), int(c["mx_area_known"]),
                       [i for i, fl in enumerate(FLAGS) if c["flags"][fl]], c["premise_ids"]]
                f.write(dumps(row) + (",\n" if ci + 1 < len(cs) else "\n"))
            f.write("]" + (",\n" if ki + 1 < len(keys) else "\n"))
        f.write("}}\n")
    return path


def read_candidates(key=None):
    """返回 {模型键: 候选列表};每个候选是 dict(idx / label / attrs / value / legal / luteq / lut / dsp / bram /
    other_ok / mx_area_known / flags / premise_ids)。给了 key 就只返回那一个模型的列表。"""
    d = read_json(CAND_FILE)
    attrs, flags = d["attrs"], d["flags"]
    out = {}
    for k, rows in d["models"].items():
        if key is not None and k != key:
            continue
        cs = []
        for i, r in enumerate(rows):
            on = set(r[10])
            cs.append({"idx": i, "label": r[0], "attrs": dict(zip(attrs, r[1])), "value": r[2], "legal": bool(r[3]),
                       "luteq": r[4], "lut": r[5], "dsp": r[6], "bram": r[7], "other_ok": bool(r[8]),
                       "mx_area_known": bool(r[9]), "flags": {fl: (j in on) for j, fl in enumerate(flags)},
                       "premise_ids": r[11]})
        out[k] = cs
    return out[key] if key is not None else out
