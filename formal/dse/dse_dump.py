#!/usr/bin/env python3
"""formal/dse/dse_dump.py <输出文件> [--fast] —— 把 models/dse.py 对 models/nets/*.json 的结果导成文本,
给 `i8ref dse-check`(formal/Main.lean)用 Lean 模型(formal/AivadoFormal/Dse.lean)逐项重算、逐项比。

每行一条记录,空格分隔:
  B <LUT> <DSP> <BRAM36>                                     换板子(zcu102、genesys2 各导一遍)
  M <名字> <精度 0=int8 1=fp16> <有 depthwise> <Tin 可调> <层数> <选型>
                                                             名字带 @decode / @prefill 的是 seq_view 改过的层表(只导层延迟);
                                                             选型 = 1 表示这个模型导 U 行(目标 = 层表走一遍、精度方案只有一个)
  L <种类> ...                                               一层(字段缺省照 dse.py,0 = 层表里没写):
      L 0|1|2|3|4 cin cout h w ky kx stride im2col pack alt  conv / convres / fc / pool / depthwise(alt = avoid_lone_tail)
      L 5 cin cout token red_max                             proj(非 MX)
      L 6 token width_in width_out f2w heads head_dim q_rows calls_per_head   mvm
      L 7 token heads q_rows                                 softmax
      L 8 token chin                                         ln
      L 10 cin h w op name                                   elementwise(op 没写记 -)
      L 11                                                   only 层(缺省记 0 拍)
      L 9                                                    没建模的(MX 格式的 proj、chpool、filter、convdw …)
  C <Tout> <Tin> <LUT> <DSP> <BRAM×4 或 -1> <放得下> <C_LUTeq×4 或 -1>
                                                             soc_lut_cost / soc_dsp_cost / soc_bram_cost / fits_zcu102 /
                                                             soc_luteq_cost,缓存不给(交付 bit 的缓存),Tout = 8 … 4096,Tin ∈ {Tout, 2·Tout}
  F <Tout> <Tin> <缓存> <BRAM×4 或 -1> <放得下> <C_LUTeq×4 或 -1>   同上,按 BUF_CHOICES 每档(只导 INT8 模型)
  T <n> <档 1> … <档 n> <第一档放不下的;没有写 0>             tout_tiers
  Y <层号> <Tout> <Tin> <缓存> <DRAM_DW> <权重驻留> <激活驻留> <延迟>
                                                             layer_cost(...)["latency"];只在第一块板子导
  U <Tout> <Tin> <缓存> <整网拍数>                            unified_best 钉在 256 位平台、原生装载(一档都没有写 0 0 0 0)
  R <登记表指纹>                                              models/platform_rd.json 里 Lean(DseRd.lean)抄了的常数,文件头一行
  I <有 GEMM 权重流> <有 INT8 卷积>                            rd_ops_present(M 行之后)
  Z <层号> <Tout> <Tin> <缓存> <平台> <GEMM 装载> <卷积装载> <延迟>
                                                             读通路的代价项:min(layer_cost(..., 256, reuse, rd) for reuse)["latency"],
                                                             rd 取 rd_options 的每一项(rd_key 归一化:GEMM 原生记 0);只在第一块板子导
  V <有> <Tout> <Tin> <缓存> <平台> <GEMM> <卷积> <目标值> <C_LUTeq×4 或 -1> <能选的条数>
  W 同上                                                     不钉读通路时 unified_best 的两段选择(V = 缺省可选 selectable,
                                                             W = 不管本树建不建得出来 sel_all,即 rd_best_all);只对 U 行那些模型

层字段的缺省值照 dse.py:h / w 缺省 1,ky / kx 缺省 3,stride 缺省 1(_layer_dims / layer_cost)。
--fast:层延迟只导一部分网格、不导 decode / prefill 两种看法(check_all 用),成本 / 预算 / 档位 / 选型照全导。
"""
import contextlib
import glob
import io
import json
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.normpath(os.path.join(HERE, "..", ".."))
sys.path.insert(0, os.path.join(REPO, "models"))
import dse  # noqa: E402

CNN_KIND = {"conv": 0, "convres": 1, "fc": 2, "pool": 3}
MVM_ALIASES = {"mvmtrp": False, "mvm_trp": False, "mvm_aftertrp": False,
               "mvmf2w": True, "mvm_f2w": True, "mvm_afterf2w": True}


def b(x):
    return 1 if x else 0


def layer_row(l):
    """一层 → L 行(Lean 那边按种类各自重算)。"""
    t = l.get("type")
    if l.get("only"):
        return "L 11"
    if t in CNN_KIND:
        k = 4 if (t == "conv" and l.get("depthwise")) else CNN_KIND[t]
        if l.get("im2col"):
            #   dse.py 的 im2col 那一段按 ky / kx 缺省 1 摊平,别处缺省 3;交付的层表都写了,这里确认一下
            assert "ky" in l and "kx" in l, "im2col 层没写 ky / kx:%r" % l.get("name")
        return "L %d %d %d %d %d %d %d %d %d %d %d" % (k, l.get("cin", 0), l.get("cout", l.get("cin", 0)), l.get("h", 1),
                                                       l.get("w", 1), l.get("ky", 3), l.get("kx", 3), l.get("stride", 1),
                                                       b(l.get("im2col")), max(1, int(l.get("pack", 1))),
                                                       b(l.get("avoid_lone_tail")))
    if t == "proj" and not dse.is_mx_fmt(l.get("wfmt")):
        return "L 5 %d %d %d %d" % (l["cin"], l["cout"], l["token"], int(l.get("red_max", dse.RED_MAX_DEFAULT)))
    if t == "mvm" or t in MVM_ALIASES:
        f2w = MVM_ALIASES[t] if t in MVM_ALIASES else (l.get("variant", "trp") == "f2w")
        return "L 6 %d %d %d %d %d %d %d %d" % (l["token"], l["width_in"], l["width_out"], b(f2w), int(l.get("heads") or 0),
                                                int(l.get("head_dim", 0)), int(l.get("q_rows", 0)),
                                                int(l.get("calls_per_head", 0)))
    if t == "softmax":
        return "L 7 %d %d %d" % (l["token"], int(l.get("heads", 0)), int(l.get("q_rows", 0)))
    if t == "ln":
        return "L 8 %d %d" % (l["token"], l["chin"])
    if t == "elementwise":
        op = str(l.get("op", "")) or "-"
        name = str(l.get("name", "")) or "-"
        assert " " not in op and " " not in name, "名字里有空格:%r" % name
        return "L 10 %d %d %d %s %s" % (l["cin"], l.get("h", 1), l.get("w", 1), op, name)
    return "L 9"


def qn(x):
    """C_LUTeq / BRAM 乘 4 成整数(它们是 .5 / .25 的倍数,浮点里是精确的)。"""
    if x is None:
        return -1
    v = x * 4
    assert v == int(v), x
    return int(v)


def cost_rows(m, rows):
    t = 8
    int8 = dse.model_precision(m) == "int8"
    while t <= 4096:
        for ti in (t, 2 * t):
            lut, _p, _c = dse.soc_lut_cost(m, t, ti)
            ceq = dse.soc_luteq_cost(m, t, ti)
            rows.append("C %d %d %d %d %d %d %d" % (t, ti, lut, dse.soc_dsp_cost(m, t, ti), qn(dse.soc_bram_cost(m, t, ti)),
                                                     b(dse.fits_zcu102(m, t, ti)), qn(ceq[0] if ceq else None)))
            if int8:
                for buf in dse.BUF_CHOICES:
                    ceq = dse.soc_luteq_cost(m, t, ti, buf=buf)
                    rows.append("F %d %d %d %d %d %d" % (t, ti, buf, qn(dse.soc_bram_cost(m, t, ti, buf)),
                                                         b(dse.fits_zcu102(m, t, ti, buf)), qn(ceq[0] if ceq else None)))
        t *= 2


def y_rows(L, cnn, fast, rows):
    if cnn:
        touts = (16, 32) if fast else (8, 16, 32, 64)
        bufs = (262144, 1048576) if fast else dse.BUF_CHOICES
        ddws = (64, 256) if fast else dse.DRAM_DW_CHOICES
        reuses = ((0, 0), (0, 1)) if fast else ((0, 0), (0, 1), (1, 0), (1, 1))
        for t in touts:
            for ti in dse.tin_range(t):
                for buf in bufs:
                    for ddw in ddws:
                        for wr, dr in reuses:
                            for li, l in enumerate(L):
                                c = dse.layer_cost(l, t, ti, buf, ddw, (bool(wr), bool(dr)))
                                rows.append("Y %d %d %d %d %d %d %d %d" % (li, t, ti, buf, ddw, wr, dr, c["latency"]))
    else:
        touts = (16,) if fast else (8, 16, 32, 64)
        ddws = (128, 256) if fast else dse.DRAM_DW_CHOICES
        buf = dse.BUF_CHOICES[-1]
        for t in touts:
            for ti in ((t,) if fast else (t, 2 * t)):
                for ddw in ddws:
                    for li, l in enumerate(L):
                        c = dse.layer_cost(l, t, ti, buf, ddw, (False, False))
                        rows.append("Y %d %d %d %d %d 0 0 %d" % (li, t, ti, buf, ddw, c["latency"]))


def _num(x):
    return repr(x)


def registry_line():
    """Lean 的 DseRd.lean 抄了 models/platform_rd.json 的这些值;改了登记表这一行就和 Lean 里的对不上(dse-check 报 FAIL)。"""
    reg = dse.platform_registry()
    pl, it, nw = reg["platform"], reg["intake"], reg["narrow"]
    area = lambda a: ",".join(_num(a[k]) for k in ("lut", "ff", "dsp", "bram36"))
    return " ".join([
        "R", "mg=" + _num(reg["min_gain"]["value"]), "plat=" + ",".join(map(str, pl["choices"])),
        "a512=" + area(pl["area_512"]), "gemm=" + area(it["gemm_wt"]["area_per_256"]), "conv=" + area(it["conv_wt"]["area_per_256"]),
        "n128=" + area(nw["area_delta"]["128"]), "n64=" + area(nw["area_delta"]["64"]),
        "pog=%s,%s" % (_num(pl["platform_only_gain"]["gemm_wt"]), _num(pl["platform_only_gain"]["conv_wt"])),
        "alpha=" + _num(nw["stream_alpha"]["value"]), "pen=" + _num(nw["equal_port_penalty"]["value"]),
        "gemm_rows=" + ",".join(map(str, it["gemm_wt"]["rows_choices"])), "conv_ch=" + ",".join(map(str, it["conv_wt"]["choices"])),
        "gemm_at=%s/%s" % (",".join(map(str, it["gemm_wt"]["in_tree_tout"])), ",".join(map(str, it["gemm_wt"]["in_tree_platform"]))),
        "conv_at=%s/%s" % (",".join(map(str, it["conv_wt"]["in_tree_tout"])), ",".join(map(str, it["conv_wt"]["in_tree_platform"]))),
        "conv_nodw=%d" % b(it["conv_wt"].get("not_with_depthwise")), "generic=%d" % b(pl["in_tree"].get("generic")),
        "intree=%d,%d" % (b(it["gemm_wt"].get("in_tree")), b(it["conv_wt"].get("in_tree"))),
        "pick=%d,%d" % (b(it["gemm_wt"].get("default_pick", True)), b(it["conv_wt"].get("default_pick", True))),
        "narrow=%d,%d" % (b(nw["in_tree"].get("64")), b(nw["in_tree"].get("128"))), "split=%d" % b(nw.get("burst_split")),
        "ports=" + ",".join("%s" % pl["ports"][str(w)] for w in pl["choices"])])


def z_rows(m, L, cnn, fast, rows):
    """读通路的代价项:每一层在每套读通路下的延迟(四种复用里最快的)。"""
    if cnn:
        touts = (16, 32) if fast else (8, 16, 32, 64)
        bufs = (262144, 1048576) if fast else dse.BUF_CHOICES
    else:
        touts = (8, 16) if fast else (8, 16, 32)
        bufs = (dse.BUF_CHOICES[-1],)
    for t in touts:
        tins = dse.tin_range(t) if cnn else ((t,) if fast else (t, 2 * t))
        for ti in tins:
            for buf in bufs:
                for rd in dse.rd_options(m, t):
                    k = dse.rd_key(rd, t)
                    for li, l in enumerate(L):
                        c = min(dse.layer_cost(l, t, ti, buf, 256, r[1], rd)["latency"] for r in dse.reuse_options(l, None))
                        rows.append("Z %d %d %d %d %d %d %d %d" % (li, t, ti, buf, k[0], k[1], k[2], c))


def v_row(tag, ub_rec, recs, flag):
    if ub_rec is None:
        return "%s 0 0 0 0 0 0 0 0 -1 %d" % (tag, sum(1 for r in recs if r[flag]))
    k = dse.rd_key(ub_rec["rd"], ub_rec["tout"])
    return "%s 1 %d %d %d %d %d %d %d %d %d" % (tag, ub_rec["tout"], ub_rec["tin"], ub_rec["buf"], k[0], k[1], k[2],
                                               ub_rec["obj"]["value"], qn(ub_rec["luteq"]), sum(1 for r in recs if r[flag]))


def main(out, fast=False):
    rows = [registry_line()]
    for bi, board in enumerate(["zcu102", "genesys2"]):
        dse.set_board(board)
        rows.append("B %d %d %d" % (dse.ZCU102_LUT, dse.ZCU102_DSP, dse.ZCU102_BRAM_TILE))
        for f in sorted(glob.glob(os.path.join(REPO, "models", "nets", "*.json"))):
            m = json.load(open(f, encoding="utf-8"))
            if not isinstance(m.get("layers"), list):
                continue
            name = os.path.splitext(os.path.basename(f))[0]
            L = m["layers"]
            prec = dse.model_precision(m)
            dw = any(l.get("depthwise") for l in L)
            cnn = prec == "int8"
            obj = dse.objective_of(m)
            plan = dse.precision_plan(m)
            sel = obj["kind"] == "table" and len(plan["cands"]) == 1 and plan["cands"][0]["assign"] is None
            head = "M %s %d %d %d" % (name, b(prec == "fp16"), b(dw), b(dse.tin_tunable(m)))
            rows.append("%s %d %d" % (head, len(L), b(sel)))
            ops = dse.rd_ops_present(m)
            rows.append("I %d %d" % (b("gemm_wt" in ops), b("conv_wt" in ops)))
            rows.extend(layer_row(l) for l in L)
            cost_rows(m, rows)
            fit, over = dse.tout_tiers(m)
            rows.append("T %d %s %d" % (len(fit), " ".join(map(str, fit)), over or 0))
            if bi == 0:
                y_rows(L, cnn, fast, rows)
                z_rows(m, L, cnn, fast, rows)
            if sel:
                with contextlib.redirect_stdout(io.StringIO()):
                    #   Lean 模型(formal/AivadoFormal/Dse.lean)是 256 位平台上的 DSE:读通路这一维(64 / 128 / 256 / 512,
                    #     models/platform_rd.json)只在 Python 里,由 models/test_dse_rd.py 管;这里钉住 256 位平台、原生装载(今天交付的那一套)再比
                    ub = dse.unified_best(m, [{"layer": l} for l in L], {"rd": 256, "gemm_rows": 1, "conv_wt": 256})
                rows.append("U %d %d %d %d" % ((ub["tout"], ub["tin"], ub["buf_kb"] * 1024, ub["total"]) if ub else (0, 0, 0, 0)))
                #   不钉读通路:两段选择(第一段 + 读通路宽度 _rd_pick),Lean 的 DseRd.unified2 用自己的代价式子重选一遍
                with contextlib.redirect_stdout(io.StringIO()):
                    ub2 = dse.unified_best(m, [{"layer": l} for l in L])
                recs = ub2["recs"] if ub2 else []
                rows.append(v_row("V", ub2["best_rec"] if ub2 else None, recs, "selectable"))
                rows.append(v_row("W", ub2["rd_best_all"] if ub2 else None, recs, "sel_all"))
            #   transformer 的 decode / prefill 两种看法(seq_view):查询行、键长、token 都改了,另导一遍层延迟
            tt = obj["table_token"]
            if bi == 0 and tt and not fast:
                for vname, T, ctx in (("decode", 1, tt), ("prefill", 16, 64)):
                    V = dse.seq_view(m, T, ctx)
                    rows.append("%s %d 0" % (head.replace("M %s " % name, "M %s@%s " % (name, vname), 1), len(V)))
                    rows.extend(layer_row(l) for l in V)
                    y_rows(V, cnn, fast, rows)
    dse.set_board("zcu102")
    with open(out, "w", encoding="utf-8", newline="\n") as fh:
        fh.write("\n".join(rows) + "\n")
    print("dse_dump: %d 行 -> %s" % (len(rows), out))


if __name__ == "__main__":
    args = [a for a in sys.argv[1:] if a != "--fast"]
    if len(args) != 1:
        sys.exit(__doc__)
    main(args[0], fast="--fast" in sys.argv[1:])
