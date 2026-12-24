#!/usr/bin/env python3
"""test_dse_narrow.py -- 平台读通路比 256 窄的两档(64 / 128;tracker 第 27 条,owner「阵列如果是 8×8,DSE 是不是还要有 64 的选择」)。

核对的:
  ① 没给读通路(rd = None)和 256 位平台的每层拍数逐字不变;
  ② 算子口一拍几位:FP16 矩阵族 / 逐元素族 16·Tout,INT8 卷积 / 池化 / 深度卷积 8·Tout;平台不比算子口窄时拍数和 256 一样;
  ③ 一笔突发降宽后超过 256 拍:2026-12-09 起转换器拆段,不再挂死 —— 平台 < 算子口 / 2 也能跑(可选),只是慢得多;
  ④ 取法:够用的最窄的(和最好的差 < 3%);8×8 卷积取 64(板级顶层有了 64 那一档);16×16 卷积 / Tout 8 的 GEMM 取 128;
     DeiT 16×16 按协同仿真重标流式引擎以后 128 慢 10%,留 256;GPT-2 / VGG 留 256;
  ⑤ MX 不上窄平台;
  ⑥ 导出:128 = 宏集去掉 TS_WIDE;64 = 去掉 TS_WIDE、加 TS_DW64;dram_dw 跟着;
  ⑦ 协同仿真证据(models/platform_rd.json 的 narrow.cosim,tb_soc_<op> + tb/common/acc_window.vh 量的加速器访存窗口拍数):
     平台 ≥ 2 倍口的格子和 256 一样;平台 = 口的格子最多慢一点;比口窄的格子明显慢;
     GEMM Tout 16 @ 64(一笔突发 512 拍)拆段之前挂死、拆段之后跑通(而且明显慢)。
跑法:python models/test_dse_narrow.py"""
import contextlib
import io
import json
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import dse  # noqa: E402
import dse_to_build  # noqa: E402

FAILS = []


def check(cond, msg):
    print(("PASS " if cond else "FAIL ") + msg)
    if not cond:
        FAILS.append(msg)


def net(name):
    return json.load(open(os.path.join(HERE, "nets", name + ".json"), encoding="utf-8"))


def ub_of(m, fx=None, **kw):
    with contextlib.redirect_stdout(io.StringIO()):
        return dse.unified_best(m, [{"layer": l} for l in m["layers"]], fx, **kw)


def rdx(bits):
    return dict(dse.RD_DEFAULT, bits=bits)


def total(m, tout, tin, bits):
    ev = dse._Evaluator(m, dse.objective_of(m, None, None, None))
    return ev.total("table", tout, tin, dse.BUF_CHOICES[-1], 256, None, None, rd=(None if bits is None else rdx(bits)))


def main():
    tol = float(dse.platform_registry()["min_gain"]["value"])
    g, r20, deit, vgg = net("gpt2_small"), net("resnet20"), net("deit_small"), net("vgg16")

    # ① 不给读通路 / 256 位平台:逐字不变
    for m, tt in ((g, (16, 16)), (r20, (32, 32)), (deit, (16, 16))):
        check(total(m, tt[0], tt[1], None) == total(m, tt[0], tt[1], 256), "① %s %d×%d:rd = 256 和不给读通路逐层相同" % (m["name"], tt[1], tt[0]))

    # ② 算子口
    L_proj = [L for L in g["layers"] if L["type"] == "proj"][0]
    L_conv = [L for L in r20["layers"] if L["type"] == "conv"][0]
    check(dse.layer_port_bits(L_proj, 8) == 128 and dse.layer_port_bits(L_proj, 16) == 256, "② GEMM 口 16·Tout(Tout 8 → 128,16 → 256)")
    check(dse.layer_port_bits(L_conv, 8) == 64 and dse.layer_port_bits(L_conv, 32) == 256, "② INT8 卷积口 8·Tout(Tout 8 → 64,32 → 256)")
    for m, t, b, what in ((g, 8, 128, "GPT-2 Tout 8(口 128)"), (r20, 8, 64, "ResNet-20 8×8(口 64)"), (r20, 16, 128, "ResNet-20 16×16(口 128)")):
        x = total(m, t, t, b) / float(total(m, t, t, 256))
        check(1.0 <= x <= 1 + tol, "② %s 在 %d 位平台(= 口):只多「平台等于口」那一点(访存占比 × 6%%),%+.2f%%" % (what, b, 100 * (x - 1)))
    check(total(r20, 8, 8, 128) == total(r20, 8, 8, 256), "② ResNet-20 8×8(口 64)在 128 位平台(2 倍口):和 256 一样")
    check(total(g, 16, 16, 128) > total(g, 16, 16, 256), "② GPT-2 16×16(口 256)在 128 位平台:更慢")
    L_ln = [L for L in deit["layers"] if L["type"] == "ln"][0]
    c256 = dse.layer_cost(L_ln, 16, 16, dse.BUF_CHOICES[-1], 256, (False, False), rdx(256))
    c128 = dse.layer_cost(L_ln, 16, 16, dse.BUF_CHOICES[-1], 256, (False, False), rdx(128))
    check(c128["latency"] > c256["latency"], "② LayerNorm Tout 16 在 128 位平台:至少要把全部字节从窄路搬完(%d → %d 拍)"
          % (c256["latency"], c128["latency"]))

    # ③ 突发拆段:不再挂死
    check(bool(dse.platform_registry()["narrow"].get("burst_split")), "③ 登记表:转换器拆段(narrow.burst_split)")
    check(dse.rd_narrow_legal(g, 16, rdx(64))[0] and dse.rd_narrow_legal(vgg, 32, rdx(64))[0],
          "③ GPT-2 Tout 16 @ 64、卷积 Tout 32 @ 64(以前挂死):现在能跑")
    u = ub_of(g, {"Tout": 16, "rd": 64})
    check(u is not None and dse.rd_key(u["rd"])[0] == 64, "③ 钉 rd=64 + Tout 16:照钉的")
    check(total(g, 16, 16, 64) > 1.5 * total(g, 16, 16, 256), "③ 但慢得多:GPT-2 16×16 @ 64 是 @ 256 的 %.2f 倍"
          % (total(g, 16, 16, 64) / float(total(g, 16, 16, 256))))

    # ④ 取法
    u = ub_of(r20, {"Tout": 8, "Tin": 8, "_rd_all": 1})
    check(dse.rd_key(u["rd"])[0] == 64, "④ ResNet-20 8×8,全部可选项:取 64(口 64,窄平台不慢)(得 %d)" % dse.rd_key(u["rd"])[0])
    u = ub_of(r20, {"Tout": 8, "Tin": 8})
    check(dse.rd_key(u["rd"])[0] == 64, "④ ResNet-20 8×8,本树(板级顶层有 64 那一档了):取 64(得 %d)" % dse.rd_key(u["rd"])[0])
    u = ub_of(r20, {"Tout": 16, "Tin": 16})
    check(dse.rd_key(u["rd"])[0] == 128, "④ ResNet-20 16×16(口 128):取 128(得 %d)" % dse.rd_key(u["rd"])[0])
    u = ub_of(g, {"Tout": 8})
    check(dse.rd_key(u["rd"])[0] == 128, "④ GPT-2 Tout 8(口 128):取 128(得 %d)" % dse.rd_key(u["rd"])[0])
    u = ub_of(deit)
    rs = {dse.rd_key(r["rd"])[0]: r["obj"]["value"] for r in u["recs"] if (r["tout"], r["tin"]) == (16, 16) and r["selectable"]
          and r["tier"] is None and dse.rd_key(r["rd"], 16)[1:] == (0, 256)}
    check(dse.rd_key(u["rd"])[0] == 256 and rs.get(128, 0) > (1 + tol) * rs[256],
          "④ DeiT 16×16:流式引擎按协同仿真重标(narrow.stream_alpha)以后 128 慢 %.1f%%,留 256(以前估 +3.08%%、擦边取 128)"
          % (100 * (rs.get(128, 0) / rs[256] - 1)))
    for m in (g, vgg):
        u = ub_of(m)
        check(dse.rd_key(u["rd"])[0] == 256, "④ %s:窄了慢得多,留 256(得 %d)" % (m["name"], dse.rd_key(u["rd"])[0]))

    # ⑤ MX 不上窄平台
    q = ub_of(net("qwen05b"), {"Tout": 16, "rd": 128})
    check(q is None or q["mx_tier"] is None, "⑤ Qwen 钉 128:不选 MX(MX 要 256 位总线)")

    # ⑥ 导出
    cfg = dse_to_build.build_config(deit)
    check("TS_WIDE" in cfg["defines"] and cfg["dram_dw"] == 256, "⑥ DeiT:照旧 TS_WIDE / 256(和交付的 bit 一样)")
    cfg = dse_to_build.build_config(r20, {"Tout": 16, "Tin": 16})
    check("TS_WIDE" not in cfg["defines"] and "TS_DW64" not in cfg["defines"] and cfg["dram_dw"] == 128,
          "⑥ ResNet-20 钉 16×16:宏集去掉 TS_WIDE(板级顶层 DW = 128)、dram_dw = 128")
    cfg = dse_to_build.build_config(g)
    check("TS_WIDE" in cfg["defines"] and cfg["dram_dw"] == 256, "⑥ GPT-2:照旧 TS_WIDE / 256")
    fx = {"Tout": 8, "Tin": 8, "rd": 64}
    cfg = dse_to_build.build_config(r20, fx)
    notes = dse_to_build.fixed_hw_notes(r20, fx, cfg)
    check(cfg["dram_dw"] == 64 and "TS_DW64" in cfg["defines"] and "TS_WIDE" not in cfg["defines"] and not any("板级顶层" in n for n in notes),
          "⑥ ResNet-20 钉 8×8 + rd=64:dram_dw = 64、宏集带 TS_DW64,不再提示缺档")
    kw = dse_to_build.export_kwargs(r20, {"Tout": 8, "Tin": 8})
    check(kw["dram_dw"] == 64 and "TS_DW64" in kw["defines"], "⑥ 导出参数(GUI / generate 共用):ResNet-20 8×8 dram_dw = 64、TS_DW64")

    # ⑦ 协同仿真证据
    cos = (dse.platform_registry().get("narrow") or {}).get("cosim") or {}
    rows = cos.get("rows") or []
    check(len(rows) >= 20, "⑦ 登记了 %d 条协同仿真(tb_soc_<op> × Tout × DRAM_DW)" % len(rows))
    by = {(r["op"], r["tout"], r["dw"]): r for r in rows}
    t2x = float(cos.get("tol_2x", 0.05))       # 平台 ≥ 2 倍口:和 256 一样(台子一次调用几百拍,±5% 算一样)
    teq = float(cos.get("tol_eq", 0.15))       # 平台 = 口:慢一点(握手 / 空拍;最小的台子 47 拍,差 6 拍就是 13%)
    tslow = float(cos.get("min_slow", 1.3))    # 平台 < 口:明显慢
    n_same = n_slow = 0
    for (op, t, dw), r in sorted(by.items()):
        if r.get("verdict") != "pass" or dw >= 256:
            continue
        refs = [by[(op, t, w)] for w in (256, 512) if (op, t, w) in by and by[(op, t, w)].get("verdict") == "pass"]
        if not refs:
            continue
        ref = min(refs, key=lambda x: x["span"])
        ratio = float(r["span"]) / float(ref["span"])
        port = int(r["port"])
        if dw >= 2 * port:
            n_same += 1
            check(ratio <= 1 + t2x, "⑦ %s Tout %d @ %d(口 %d,平台 ≥ 2 倍口):%d / %d 拍 = %.3f,和 256 一样(≤ +%d%%)"
                  % (op, t, dw, port, r["span"], ref["span"], ratio, int(100 * t2x)))
        elif dw >= port:
            n_same += 1
            check(ratio <= 1 + teq, "⑦ %s Tout %d @ %d(口 %d = 平台):%d / %d 拍 = %.3f,最多慢一点(≤ +%d%%)"
                  % (op, t, dw, port, r["span"], ref["span"], ratio, int(100 * teq)))
        else:
            n_slow += 1
            check(ratio >= tslow, "⑦ %s Tout %d @ %d(口 %d > 平台):%d / %d 拍 = %.3f,明显更慢(≥ %.1f 倍)"
                  % (op, t, dw, port, r["span"], ref["span"], ratio, tslow))
    check(n_same >= 5 and n_slow >= 3, "⑦ 两类各有足够的格子(不慢 %d、更慢 %d)" % (n_same, n_slow))
    al = float(((dse.platform_registry().get("narrow") or {}).get("stream_alpha") or {}).get("value", 0.0))
    n_al = 0
    for (op, t, dw), r in sorted(by.items()):     # 流式引擎:平台 < 口时 DSE 估 × (1 + α(口 / 平台 − 1)),和仿真(对平台 = 口)比
        port = int(r["port"])
        ref = by.get((op, t, port))
        if op not in ("elementwise", "layernorm", "softmax") or dw >= port or r.get("verdict") != "pass" \
                or ref is None or ref.get("verdict") != "pass":
            continue
        n_al += 1
        meas = float(r["span"]) / float(ref["span"])
        est = 1 + al * (port / float(dw) - 1)
        check(abs(est / meas - 1) <= 0.15, "⑦ stream_alpha %.2f:%s Tout %d @ %d 对 @ %d(平台 = 口)仿真 %.2f 倍,模型 %.2f 倍(±15%%)"
              % (al, op, t, dw, port, meas, est))
    check(n_al >= 4, "⑦ stream_alpha 有 %d 格仿真对照" % n_al)
    old = [r for r in cos.get("presplit") or [] if (r["op"], r["tout"], r["dw"]) == ("mvm", 16, 64)]
    check(bool(old) and old[0].get("verdict") == "hang", "⑦ 拆段之前:GEMM Tout 16 @ 64(一笔突发 512 拍)仿真里挂死(narrow.cosim.presplit)")
    new = by.get(("mvm", 16, 64))
    ref = by.get(("mvm", 16, 256))
    check(new is not None and new.get("verdict") == "pass" and ref is not None and new["span"] >= tslow * ref["span"],
          "⑦ 拆段之后:同一格跑通,%s / %s 拍(慢,但不挂)" % (new and new.get("span"), ref and ref.get("span")))
    for r in rows:
        if r.get("verdict") != "pass":
            check(False, "⑦ %s Tout %d @ %d:判据 %s" % (r["op"], r["tout"], r["dw"], r.get("verdict")))

    print("")
    print("test_dse_narrow: %d 项不过" % len(FAILS) if FAILS else "test_dse_narrow: 全部通过")
    return 1 if FAILS else 0


if __name__ == "__main__":
    sys.stdout.reconfigure(encoding="utf-8")
    sys.exit(main())
