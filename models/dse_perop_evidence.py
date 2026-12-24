#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""dse_perop_evidence.py —— 逐算子档位(改进清单第 33 项)的证据表:联合搜 vs 整颗 SoC 一个档,同一面积模型、同一预算。

    python models/dse_perop_evidence.py                 # 印 Markdown 表(交付模型 + 几个合成模型)
    python models/dse_perop_evidence.py --json out.json # 另存一份 JSON(每个模型、每种约束的两种最好结果)

每个模型跑两种约束(dse.perop_search):
  strict  —— 今天的 RTL + 固件:同一版式域里的算子同档(R1 / R2,见 dse.py「逐算子档位」一节的头注);
  elem    —— 再放开 R3:elem 按一维发逐元素调用,可以和 matrix 不同档(固件要改,今天没有)。
每种约束给:ZCU102 / Genesys2 预算内两种搜法各自最好的目标值和 C_LUTeq;不设预算时同面积上限下联合最多快多少
  (以及这个差别成立的上限区间有多宽)、同延迟下联合最多省多少面积。

合成模型(不是交付的,层表就地拼出来,不入库):
  hyb_r50_deit   ResNet-50 + DeiT-S 的编码器:CNN 主干 + transformer,两种精度各一个版式域(R6),transformer 占大头
  hyb_r50_tiny   ResNet-50 + tiny_transformer:CNN 占大头
  hyb_vgg_ts     VGG-16 + TinyStories:两边差不多
  hyb_stem_vit   ResNet-50 的前 4 层(stem)+ ViT-S:transformer 占绝大头
  deit_elem4     DeiT-S,每个逐元素层重复 4 次:逐元素引擎占比大的 transformer(看 R3 放开值多少)
"""
import argparse
import io
import json
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import dse  # noqa: E402

DELIVERED = ["resnet20", "resnet50", "vgg16", "mobilenetv2", "deit_small", "vit_small", "gpt2_small", "qwen05b", "gemma3_270m"]
RELAX = (("strict", ()), ("elem", ("elem",)))


def _net(name):
    with io.open(os.path.join(HERE, "nets", name + ".json"), encoding="utf-8") as f:
        return json.load(f)


def _hyb(name, parts):
    """把几张层表的层串起来(只留 layers;精度方案 / CPU 常数 / 目标函数都不带,目标 = 层表走一遍)。"""
    layers = []
    for p, sl in parts:
        ls = _net(p)["layers"]
        layers += [dict(L) for L in (ls[sl] if sl else ls)]
    return {"name": name, "layers": layers}


def synthetic():
    d = _net("deit_small")
    el4 = []
    for L in d["layers"]:
        el4 += [dict(L)] * (4 if L.get("type") == "elementwise" else 1)
    return [
        _hyb("hyb_r50_deit", [("resnet50", None), ("deit_small", None)]),
        _hyb("hyb_r50_tiny", [("resnet50", None), ("tiny_transformer", None)]),
        _hyb("hyb_vgg_ts", [("vgg16", None), ("tinystories", None)]),
        _hyb("hyb_stem_vit", [("resnet50", slice(0, 4)), ("vit_small", None)]),
        {"name": "deit_elem4", "layers": el4},
    ]


def _cell(r):
    return "—" if r is None else "%s / %s" % (dse.fmt_time(r["obj"]["value"]), "{:,}".format(int(r["area"]["luteq"])))


def _gain(u, j):
    if u is None or j is None:
        return "—"
    g = u["obj"]["value"] / float(j["obj"]["value"]) - 1.0
    return "%+.2f%%" % (100.0 * g)


def run(models):
    rows, js = [], []
    for m in models:
        for tag, relax in RELAX:
            if relax and not (set(relax) & set(dse.perop_units(m))):
                continue
            r = dse.perop_search(m, relax)
            if r is None:
                continue
            zb, zu, zj = r["boards"]["zcu102"]
            gb, gu, gj = r["boards"]["genesys2"]
            gm, sm = r["gain_max"], r["save_max"]
            rows.append("| %s | %s | %s | %s | %s | %s | %s | %s | %s | %s | %s |" % (
                m["name"], tag, " \\| ".join("+".join(d) for d in r["domains"]),
                _cell(zu), _cell(zj), _gain(zu, zj), _cell(gu), _cell(gj), _gain(gu, gj),
                ("%+.2f%%(%.1f%%)" % (100 * gm[3], 100 * gm[4])) if gm else "—",
                ("%.2f%%" % (100 * sm[2])) if sm else "—"))
            js.append({"model": m["name"], "constraints": tag, "domains": r["domains"], "objective": r["objective"]["kind"],
                       "zcu102": [None if x is None else {"value": x["obj"]["value"], "luteq": x["area"]["luteq"],
                                                          "cfg": dse.perop_cfg_text(x["cfg"])} for x in (zu, zj)],
                       "genesys2": [None if x is None else {"value": x["obj"]["value"], "luteq": x["area"]["luteq"],
                                                            "cfg": dse.perop_cfg_text(x["cfg"])} for x in (gu, gj)],
                       "pareto_gain_max": None if gm is None else {"cap": gm[0], "gain": gm[3], "window": gm[4],
                                                                   "uniform": dse.perop_cfg_text(gm[1]["cfg"]),
                                                                   "joint": dse.perop_cfg_text(gm[2]["cfg"])},
                       "area_save_max": None if sm is None else {"save": sm[2], "uniform": dse.perop_cfg_text(sm[0]["cfg"]),
                                                                 "joint": dse.perop_cfg_text(sm[1]["cfg"])},
                       "zcu102_cfg": [None if x is None else dse.perop_cfg_text(x["cfg"]) for x in (zu, zj)]})
    return rows, js


def main():
    try:
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    except (AttributeError, ValueError):
        pass
    ap = argparse.ArgumentParser()
    ap.add_argument("--json", help="另存 JSON")
    a = ap.parse_args()
    models = [_net(n) for n in DELIVERED] + synthetic()
    rows, js = run(models)
    print("面积模型对整加速器 OOC 的误差:" + ";".join("%s %+.2f%%" % (n, e) for n, _m, _s, e in dse.perop_area_check()))
    print()
    print("| 模型 | 约束 | 版式域 | ZCU102 一个档 | ZCU102 联合 | 联合快 | Genesys2 一个档 | Genesys2 联合 | 联合快 | "
          "不设预算:同面积最多快(区间宽) | 同延迟最多省面积 |")
    print("|---|---|---|---|---|---|---|---|---|---|---|")
    for r in rows:
        print(r)
    if a.json:
        with io.open(a.json, "w", encoding="utf-8", newline="\n") as f:
            json.dump(js, f, ensure_ascii=False, indent=1)


if __name__ == "__main__":
    main()
