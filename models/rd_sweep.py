#!/usr/bin/env python3
"""rd_sweep.py -- 阵列大小 × 平台读通路(256 / 512)× 算子装载宽度,一张一张表扫出来(docs/DSE-逐算子标定.md「阵列大小与读通路宽度」)。

    python models/rd_sweep.py [模型名 …]          缺省扫交付的全部模型,输出 markdown 到标准输出

对每个模型、每档阵列(Tout × Tin,含放不下 ZCU102 的,标出来)、每种读通路,把 DSE 钉在那一组(--fixed-hw)上算:
目标值(规格里的 objective)、LLM 另给解码 / 首 token、C_LUTeq 和 LUT、每 LUT 的性能(1 / (目标值 × LUT),相对 256 那一行)、
装不装得下、时序提示、面积是不是估的。再给不钉时 DSE 的联合选择。

「算子一拍要多少位」(决定 256 够不够):GEMM 权重 16·Tout 位 / 行;INT8 卷积权重装载 256 位(原生);MX 看读口档。
"""
import contextlib
import io
import json
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import dse  # noqa: E402

MODELS = ["qwen05b", "gpt2_small", "gemma3_270m", "deit_small", "vit_small",
          "vgg16", "resnet50", "resnet20", "mobilenetv2"]
TOL = None   # 3%:登记表的 min_gain


def net(name):
    return json.load(open(os.path.join(HERE, "nets", name + ".json"), encoding="utf-8"))


def ub_fixed(m, fx):
    with contextlib.redirect_stdout(io.StringIO()):
        return dse.unified_best(m, [{"layer": l} for l in m["layers"]], fx)


def tiers(m):
    prec = dse.model_precision(m)
    if prec == "int8":
        return [(16, 16), (16, 32), (32, 32), (32, 64), (64, 64)]
    return [(8, 8), (16, 16), (32, 32), (64, 64)]


def rd_fixes(m, tout):
    """这一档要扫的读通路钉法:平台 256 / 512 × 装载(GEMM 1 / 2 行;卷积 256 / 512)。"""
    ops = dse.rd_ops_present(m)
    out = []
    for rd in (256, 512):
        if "gemm_wt" in ops:
            for rows in (1, 2):
                out.append({"rd": rd, "gemm_rows": rows})
        elif "conv_wt" in ops:
            for cw in (256, 512):
                out.append({"rd": rd, "conv_wt": cw})
        else:
            out.append({"rd": rd})
    return out


def label(fx, tout):
    s = "%d" % fx["rd"]
    if "gemm_rows" in fx:
        s += " / GEMM %d 行(%d 位)" % (fx["gemm_rows"], fx["gemm_rows"] * 16 * tout)
    if "conv_wt" in fx:
        s += " / 卷积 %d" % fx["conv_wt"]
    return s


def sweep(name):
    m = net(name)
    prec = dse.model_precision(m)
    tol = float(dse.platform_registry()["min_gain"]["value"])
    lines = ["", "### %s(%s,目标:%s)" % (name, prec, dse.objective_of(m, None, None, None)["kind"]), ""]
    llm = bool(dse.objective_of(m, None, None, None)["table_token"])
    hdr = "| 阵列(Tin×Tout) | 读通路 / 装载 | 目标值(拍) | %s相对同档 256 | LUT | C_LUTeq | 每 LUT 性能(相对) | 放得下 | 提示 |" % (
        "解码 / 首 token(拍) | " if llm else "")
    lines += [hdr, "|" + "---|" * (hdr.count("|") - 1)]
    cross = []
    for tout, tin in tiers(m):
        base = None
        rows = []
        for fx in rd_fixes(m, tout):
            f = dict(fx, Tout=tout, Tin=tin)
            ub = ub_fixed(m, f)
            if ub is None:
                continue
            r = ub["best_rec"]
            v = r["obj"]["value"]
            lut = r["budget"]["lut"]
            rows.append((fx, ub, r, v, lut))
            if fx["rd"] == 256 and fx.get("gemm_rows", 1) == 1 and fx.get("conv_wt", 256) == 256:
                base = (v, lut)
        best256 = min((x for x in rows if x[0]["rd"] == 256), key=lambda x: x[3], default=None)
        best512 = min((x for x in rows if x[0]["rd"] == 512), key=lambda x: x[3], default=None)
        for fx, ub, r, v, lut in rows:
            rel = "%+.1f%%" % (100.0 * (v / base[0] - 1)) if base else "-"
            ppl = "%.2f" % ((base[0] * base[1]) / (v * lut)) if base and lut else "-"
            dec = ""
            if llm:
                dec = "%s / %s | " % ("{:,}".format(int(r["obj"]["decode"])), "{:,}".format(int(r["obj"]["prefill"])))
            notes = "; ".join(r.get("rd_notes") or [])
            lines.append("| %d×%d | %s | %s | %s%s | %s | %s | %s | %s | %s |" % (
                tin, tout, label(fx, tout), "{:,}".format(int(v)), dec, rel, "{:,}".format(int(lut)),
                "-" if r["luteq"] is None else "{:,}".format(int(r["luteq"])), ppl,
                "是" if r["budget"]["ok"] else "否", notes or ""))
        if best256 and best512:
            g = best256[3] / best512[3] - 1      # 256 比 512 慢多少;dse._rd_pick:T_256 ≤ (1 + min_gain)·T_512 时取 256
            cross.append((tout, tin, g, g > tol, label(best512[0], tout), label(best256[0], tout)))
    lines += ["", "同档 256 比 512 的最好方案慢多少(> %d%% 才算 512 有用):" % int(tol * 100), ""]
    lines += ["| 阵列(Tin×Tout) | 512 最好(哪种) | 256 最好(哪种) | 256 慢 | 结论 |", "|---|---|---|---|---|"]
    for tout, tin, g, useful, l5, l2 in cross:
        lines.append("| %d×%d | %s | %s | %.1f%% | %s |" % (tin, tout, l5, l2, 100 * g, "512 有用" if useful else "256 不比 512 差"))
    ub = ub_fixed(m, {"_rd_all": 1})
    ut = ub_fixed(m, None)
    for what, u in (("全部可选项", ub), ("只选本树能建的(缺省)", ut)):
        if u is not None:
            lines += ["", "DSE 不钉时的联合选择(%s):阵列 %d×%d、%s%s;目标值 %s 拍" % (
                what, u["tin"], u["tout"], dse.rd_label(u["rd"], u["tout"]),
                "" if u["mx_tier"] is None else "、" + dse.mx_tier_label(u["mx_tier"]),
                "{:,}".format(int(u["obj"]["value"])))]
    return lines, cross, ub


def mx_sweep(name="qwen05b", tout=16):
    """MX 档(行数 1 / 2 / 4 / 8 / 16 × 读口 256 / 512)× 平台读通路:钉 Tout,取 unified_best 算过的全部 MX 记录,
    每档取解码最快的一条。返回 (markdown 行, {(rows, rd_dw): 解码拍数})。读口 512 要平台 512(两条 HP 链)。"""
    m = dict(net(name), weight_format="mxint8")
    ub = ub_fixed(m, {"Tout": tout})
    best = {}
    for r in ub["recs"]:
        t = r["tier"]
        if t is None or t.get("rows") is None:
            continue
        k = (int(t["rows"]), int(t.get("rd_dw") or 256), dse.rd_key(r["rd"])[0])
        if k not in best or r["obj"]["decode"] < best[k]["obj"]["decode"]:
            best[k] = r
    lines = ["", "### %s 的 MX 档 × 读口(MXINT8,Tout %d,只看解码)" % (name, tout), "",
             "| MX 行数 | 读口 / 平台 | 解码(拍) | 首 token(拍) | 512 比同行数 256 快 | LUT | 放得下 | 结论 |",
             "|---|---|---|---|---|---|---|---|"]
    tol = float(dse.platform_registry()["min_gain"]["value"])
    dec = {}
    for rows in sorted({k[0] for k in best}):
        a = best.get((rows, 256, 256))
        b = best.get((rows, 512, 512))
        for key, r in (((rows, 256, 256), a), ((rows, 512, 512), b)):
            if r is None:
                continue
            dec[key[:2]] = r["obj"]["decode"]
            g = (a["obj"]["decode"] / b["obj"]["decode"] - 1) if (a and b and key[1] == 512) else None
            lines.append("| %d | %d / %d | %s | %s | %s | %s | %s | %s |" % (
                rows, key[1], key[2], "{:,}".format(int(r["obj"]["decode"])), "{:,}".format(int(r["obj"]["prefill"])),
                "-" if g is None else "%.1f%%" % (100 * g), "{:,}".format(int(r["budget"]["lut"])),
                "是" if r["budget"]["ok"] else "否",
                "" if g is None else ("512 有用" if g > tol else "256 不比 512 差")))
    return lines, dec


def demand_lines():
    """算子一拍要多少字节 vs 读通路一拍给多少(标定的有效带宽,不是峰值):为什么阵列小的时候 256 就够。"""
    g256 = dse.CAL_MTX_BW
    g512 = g256 * dse.rd_wt_scale(dict(dse.RD_DEFAULT, bits=512, gemm_wt=512), "gemm_wt", 16, dse.CAL_MTX_BW)
    c256 = dse.CAL_CONV_BW
    c512 = c256 * dse.rd_wt_scale(dict(dse.RD_DEFAULT, bits=512, conv_wt=512), "conv_wt", 32, dse.CAL_CONV_BW)
    out = ["", "### 一拍要多少、给多少(字节 / 拍,100 MHz;「给」是标定的有效带宽,含每笔传输的延迟)", "",
           "| 算子 / 阵列 | 一拍要(权重流) | 256 给 | 512 给(平台 + 装载都 512) | 256 够不够 |", "|---|---|---|---|---|"]
    for t in (8, 16, 32, 64):
        need = 2 * t
        out.append("| GEMM Tout %d(FP16 解码,权重一行 16·Tout 位) | %d | %.1f | %.1f | %s |" % (
            t, need, g256, g512, "够" if need <= g256 else ("不够,512 也不够" if need > g512 else "不够,512 够")))
    out.append("| INT8 卷积权重装载(原生 256 位 = 32 B) | 32(装载那段) | %.1f | %.1f | 看装载占整层的比例:阵列越大、算得越快,装载占比越高 |"
               % (c256, c512))
    out.append("| MX 读口(256 / 512 位) | 32 / 64 | %.1f | %.1f | 8 行时权重流是瓶颈(板上 0.192 → 0.112 s/token) |" % (g256, g512))
    return out


def main(argv):
    names = argv or MODELS
    out = demand_lines()
    for n in names:
        lines, _c, _u = sweep(n)
        out += lines
        if n == "qwen05b":
            out += mx_sweep(n)[0]
    print("\n".join(out))


if __name__ == "__main__":
    sys.stdout.reconfigure(encoding="utf-8")
    main(sys.argv[1:])
