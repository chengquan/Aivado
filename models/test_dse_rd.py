#!/usr/bin/env python3
"""test_dse_rd.py -- 平台读通路(256 / 512 位)和算子装载宽度这一维(models/platform_rd.json,dse.rd_*)。

核对的是板上的事实和 owner 定的几条规矩(2026-12-09):
  ① 今天的 256 位平台(rd = None / RD_DEFAULT)一层一层和以前逐字相同;
  ② 只加宽平台、算子仍收 256 位:Qwen FP16 解码只快 ~1.2%(板上「矩阵权重单走 HP3」−1.2%),不会把带宽算成两倍;
     平台 + 装载都 512 时权重流快 ×1.66(含每笔传输的延迟;MX 板上 ×1.71),不是 ×2;
  ③ MX 读口 512(板上 0.192 → 0.112 s/token):DSE 选 8 行 + 512,解码比例和板上差 10% 以内;
  ④ 阵列大小和读通路的交叉点(「阵列小的时候 256 就够」):GEMM Tout 8 → 平台 256;GEMM Tout 16 解码 → 512;
     卷积 16×16 / 16×32 → 256;MX 8 行 → 512;
  ⑤「256 并不比 512 差」的设计:DeiT / ViT、GPT-2 首 token 形状(长 prompt、只出 1 个 token)、ResNet-20 小阵列 → 选 256;
  ⑥ 用户钉的照钉的(--fixed-hw rd=512 不受 3% 规矩管;rd=256 时 MX 不选 512 读口);
  ⑦ 时序只提示、不排除;面积是估的要标出来;
  ⑧ 导出:recipe / 导出只在本树能建的接法里选;2026-12-09 DSE 定稿起两条宽装载缺省可选(default_pick = true),
     选到时写一个宏(ACC_GEMM_WT_RD512 / ACC_CONV_WT_RD512,和构建入口同名);钉了 512 就写宏(平台宏按接法取名);GUI 画布手选的也写宏;
     有 depthwise 层的模型(recipe 是融合顶层,没接卷积 512)不选卷积 512。
  ④⑤ 讲的是 FP16 GEMM 的读通路:GPT-2 / DeiT / ViT 的规格 2026-12-09 起带精度段(DSE 选 MX),这两节用去掉精度段的 FP16 规格(net_fp16)。
跑法:python models/test_dse_rd.py(一分钟以内)。"""
import contextlib
import io
import json
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
sys.path.insert(0, os.path.join(os.path.dirname(HERE), "gui"))
import dse  # noqa: E402
import dse_to_build  # noqa: E402

FAILS = []


def check(cond, msg):
    print(("PASS " if cond else "FAIL ") + msg)
    if not cond:
        FAILS.append(msg)


def net(name):
    return json.load(open(os.path.join(HERE, "nets", name + ".json"), encoding="utf-8"))


def net_fp16(name):
    """去掉精度段的规格:DSE 只剩 FP16(④⑤ 讲 FP16 GEMM 的读通路;精度搜索会给 GPT-2 / DeiT / ViT 选 MX)。"""
    return {k: v for k, v in net(name).items() if k != "precision"}


def ub_of(m, fx=None, **kw):
    with contextlib.redirect_stdout(io.StringIO()):
        return dse.unified_best(m, [{"layer": l} for l in m["layers"]], fx, **kw)


def gain_512(u):
    """同一阵列、不用 MX 的方案里,平台 256 的最好方案比 512 的最好方案慢多少(按目标函数):T_256 / T_512 − 1。
    选型规矩(dse._rd_pick)是 T_256 ≤ (1 + min_gain)·T_512 时取 256,所以和 min_gain 比的就是这个数(2026-12-10 起;
    之前是 1 − T_512 / T_256,对应旧写法 T·(1 − mg) ≤ T_min)。"""
    rs = [r for r in u["recs"] if (r["tout"], r["tin"]) == (u["tout"], u["tin"]) and r["sel_all"] and r["tier"] is None]
    b2 = min(r["obj"]["value"] for r in rs if dse.rd_key(r["rd"])[0] == 256)
    b5 = min(r["obj"]["value"] for r in rs if dse.rd_key(r["rd"])[0] == 512)
    return b2 / b5 - 1


def plat(u):
    return dse.rd_key(u["rd"])[0]


def main():
    tol = float(dse.platform_registry()["min_gain"]["value"])

    # ① 256 位平台逐字不变
    for name in ("qwen05b", "gpt2_small", "vgg16", "resnet50", "resnet20", "mobilenetv2", "deit_small"):
        m = net(name)
        same = True
        for L in m["layers"]:
            for tout, tin in ((16, 16), (32, 32), (32, 64)):
                for r in dse.reuse_options(L, None):
                    a = dse.layer_cost(L, tout, tin, dse.BUF_CHOICES[-1], 256, r[1])
                    b = dse.layer_cost(L, tout, tin, dse.BUF_CHOICES[-1], 256, r[1], dict(dse.RD_DEFAULT))
                    if a["latency"] != b["latency"]:
                        same = False
        check(same, "① %s:rd = RD_DEFAULT 时每一层的拍数和不带 rd 时逐字相同" % name)

    # ② 只换平台不翻倍;两样都 512 时按延迟算的倍数
    m = net("qwen05b")
    obj = dse.objective_of(m, "decode", None, None)
    plan = dse.precision_plan(m, None)
    a = [c for c in plan["cands"] if not dse._assign_uses_mx(c["assign"])][0]["assign"]
    ev = dse._Evaluator(m, obj)
    o0 = ev.objective(16, 16, dse.BUF_CHOICES[-1], 256, a, None)
    o1 = ev.objective(16, 16, dse.BUF_CHOICES[-1], 256, a, None, rd=dict(dse.RD_DEFAULT, bits=512))
    rel = o1["decode"] / o0["decode"] - 1
    check(-0.015 <= rel <= -0.009, "② Qwen FP16 解码,平台 512 + GEMM 仍收 256:%+.2f%%(板上 HP3 −1.2%%)" % (100 * rel))
    s_po = dse.rd_wt_scale(dict(dse.RD_DEFAULT, bits=512), "gemm_wt", 16, dse.CAL_MTX_BW)
    check(s_po < 1.05, "② 平台 512、装载 256 时权重流带宽倍数 %.3f(不能当成 2)" % s_po)
    check(dse.rd_wt_scale(dict(dse.RD_DEFAULT, gemm_wt=512), "gemm_wt", 16, dse.CAL_MTX_BW) == 1.0,
          "② 装载 512、平台仍 256:倍数 1(有效位宽 = min(平台, 装载))")
    s_full = dse.rd_wt_scale(dict(dse.RD_DEFAULT, bits=512, gemm_wt=512), "gemm_wt", 16, dse.CAL_MTX_BW)
    check(1.5 <= s_full <= 1.9, "② 平台 + GEMM 装载都 512:权重流 ×%.2f(每笔传输的延迟不随位宽变;MX 板上 ×%.2f),不是 ×2"
          % (s_full, 0.192 / 0.112))
    s_conv = dse.rd_wt_scale(dict(dse.RD_DEFAULT, bits=512, conv_wt=512), "conv_wt", 32, dse.CAL_CONV_BW)
    check(1.3 <= s_conv <= 1.9, "② 平台 + 卷积装载都 512:权重装载 ×%.2f" % s_conv)
    o2 = ev.objective(16, 16, dse.BUF_CHOICES[-1], 256, a, None, rd=dict(dse.RD_DEFAULT, bits=512, gemm_wt=512))
    rel2 = o2["decode"] / o0["decode"] - 1
    check(-0.45 < rel2 < -0.25, "② 平台 512 + GEMM 装载 512:Qwen FP16 解码 %+.1f%%(分析文档 §2 按 ×2 估的 −49%% 是上限)" % (100 * rel2))

    # ③ MX 512:选 8 行 + 512,解码比例对板上
    u = ub_of(m)
    t = u["mx_tier"]
    check(t is not None and int(t.get("rows") or 1) == 8 and int(t.get("rd_dw") or 256) == 512 and plat(u) == 512,
          "③ Qwen(一次请求):DSE 选 MX 8 行 + 读口 512、平台 512")
    pick8 = lambda rd_dw, bits: [r for r in u["recs"] if r["tier"] is not None and r["cand"] is u["cand"]
                                 and int(r["tier"].get("rows") or 1) == 8 and int(r["tier"].get("rd_dw") or 256) == rd_dw
                                 and dse.rd_key(r["rd"], 16) == (bits, 0, 256)]
    r256, r512 = pick8(256, 256), pick8(512, 512)
    if r256 and r512:
        mr = r512[0]["obj"]["decode"] / r256[0]["obj"]["decode"]
        br = 0.112 / 0.192
        check(abs(mr / br - 1) < 0.10, "③ MX 解码 512 / 256 = %.3f,板上 %.3f" % (mr, br))
    else:
        check(False, "③ 找不到 MX 8 行 256 / 512 的记录")

    # ④ 交叉点:阵列小的时候 256 就够
    g = net_fp16("gpt2_small")
    u8 = ub_of(g, {"Tout": 8}, objective="decode")
    check(plat(u8) <= 256 and gain_512(u8) < tol,
          "④ GPT-2 解码钉 Tout 8:不选 512,平台 ≤ 256(512 只快 %.1f%%;一行 128 位,一拍两行正好 256)" % (100 * gain_512(u8)))
    u16 = ub_of(g, {"Tout": 16, "_rd_all": 1}, objective="decode")
    check(plat(u16) == 512 and dse.rd_key(u16["rd"], 16)[1] == 512 and gain_512(u16) >= tol,
          "④ GPT-2 解码钉 Tout 16:平台 512 + GEMM 一拍两行(快 %.1f%%;一拍要 32 B,256 位标定只给 25.5 B)" % (100 * gain_512(u16)))
    ud = ub_of(g, {"_rd_all": 1}, objective="decode")
    check(plat(ud) == 512, "④ GPT-2 解码,全部可选项:DSE 自己选 512(rd = %s)" % (dse.rd_key(ud["rd"], ud["tout"]),))
    ut = ub_of(g, objective="decode")
    ba = ut.get("rd_best_all")
    check(dse.rd_key(ut["rd"], ut["tout"]) == (512, 512, 256) and ba is not None and dse.rd_key(ba["rd"], ba["tout"]) == (512, 512, 256),
          "④ GPT-2 FP16 解码,缺省:平台 512 + GEMM 一拍两行(2026-12-09 定稿起 default_pick = true,和「全部可选项」选的一样)")
    r20 = net("resnet20")
    for tin in (16, 32):
        ur = ub_of(r20, {"Tout": 16, "Tin": tin})
        check(plat(ur) <= 256 and gain_512(ur) < tol,
              "④ ResNet-20 卷积 %d×16:不选 512,平台 ≤ 256(512 只快 %.1f%%)" % (tin, 100 * gain_512(ur)))
    ur64 = ub_of(r20, {"Tout": 32, "Tin": 64, "_rd_all": 1})
    check(gain_512(ur64) >= tol, "④ ResNet-20 卷积 64×32(交付那档):512 + 卷积装载 512 快 %.1f%%(过 3%%,记录在案)"
          % (100 * gain_512(ur64)))

    # ⑤ 256 并不比 512 差的设计
    for name in ("deit_small", "vit_small"):
        uu = ub_of(net_fp16(name))
        check(plat(uu) <= 256 and gain_512(uu) < tol, "⑤ %s:不选 512,平台 ≤ 256(窄平台那一维见 test_dse_narrow)(512 快 %.1f%%)" % (name, 100 * gain_512(uu)))
    up = ub_of(g, objective="request", prompt_len=512, gen_len=1)
    check(plat(up) <= 256 and gain_512(up) < tol,
          "⑤ GPT-2 首 token 形状(prompt 512、出 1 个 token):平台 256(512 快 %.1f%%)" % (100 * gain_512(up)))

    # ⑥ 用户钉的照钉的
    uf = ub_of(g, {"rd": 512, "gemm_rows": 1})
    check(plat(uf) == 512 and dse.rd_key(uf["rd"], uf["tout"])[1] == 0,
          "⑥ GPT-2 钉 rd=512,gemm_rows=1:照钉的(只加宽平台,快不到 3% 也不改回 256)")
    uq = ub_of(m, {"rd": 256})
    check(plat(uq) == 256 and (uq["mx_tier"] is None or int(uq["mx_tier"].get("rd_dw") or 256) == 256),
          "⑥ Qwen 钉 rd=256:MX 不选 512 读口(要两条 HP 链)")
    try:
        bad = dse.parse_fixed_hw("rd=384")
    except ValueError:
        bad = None
    check(bad is None and dse.parse_fixed_hw("rd=512,gemm_rows=2,conv_wt=512") == {"rd": 512, "gemm_rows": 2, "conv_wt": 512},
          "⑥ --fixed-hw 认 rd / gemm_rows / conv_wt,rd 只能 256 / 512")

    # ⑦ 时序只提示;面积是估的要标
    uv = ub_of(net("vgg16"), {"Tout": 32, "Tin": 64, "rd": 512, "conv_wt": 512})
    notes = uv["best_rec"].get("rd_notes") or []
    check(plat(uv) == 512 and uv["best_rec"]["selectable"] and any("0.020" in n for n in notes) and any("估" in n for n in notes),
          "⑦ VGG-16 64×32 + 512:照样可选,提示余量 +0.020 ns 和「面积是估的」(%s)" % ("; ".join(notes)[:80],))

    # ⑧ 导出
    q = dict(net("qwen05b"), weight_format="mxint8")
    ds = dse_to_build.build_config(q)["defines"]
    check("MX_RD_DW=512" in ds and "ACC_MX_RD512" in ds and "ACC_RD512" not in ds and "ACC_WT_HP3" not in ds,
          "⑧ Qwen MX:导出 MX_RD_DW=512 + ACC_MX_RD512(和交付的 build_llm_mx_pso.tcl 一样),没有平台通用宏")
    ds = dse_to_build.build_config(net("qwen05b"))["defines"]
    check([d for d in ds if ("RD_DW" in d or "RD512" in d or "HP3" in d)] == ["ACC_GEMM_WT_RD512"],
          "⑧ Qwen FP16 规格:DSE 最好的方案是 MX 读口 512,不带 MX 的 bit 在不用 MX 的方案里重选 —— GEMM 一拍两行(ACC_GEMM_WT_RD512,"
          "= build_llm_rd512_pso.tcl;2026-12-09 定稿之前缺省不选,不写读通路宏),不写 MX 的读口宏")
    for name, want in (("gpt2_small", ["ACC_GEMM_WT_RD512"]), ("vgg16", ["ACC_CONV_WT_RD512"]), ("resnet20", ["ACC_CONV_WT_RD512"]),
                       ("resnet50", ["ACC_CONV_WT_RD512"]), ("deit_small", []), ("mobilenetv2", [])):
        cf = dse_to_build.build_config(net_fp16(name) if name in ("gpt2_small", "deit_small") else net(name))
        got = [d for d in cf["defines"] if ("RD_DW" in d or "RD512" in d or "HP3" in d)]
        check(got == want, "⑧ %s:DSE 定稿的读通路宏 %s(得 %s;recipe %s)" % (name, want or "无", got or "无", os.path.basename(cf["recipe"])))
    rr = dse_to_build.build_config(net("resnet20"))
    check(rr["tin"] == 32 and dse.rd_key(dse_to_build.pick_rd(net("resnet20"), 32, tin=32), 32) == (512, 0, 512),
          "⑧ ResNet-20:build_config 的阵列 32×32(pick),读通路在 32×32 那一档重选(unified_best 取 64×32,只快 0.1%)")
    mb = net("mobilenetv2")
    check(not dse.rd_in_tree(mb, dict(dse.RD_DEFAULT, bits=512, conv_wt=512), 32)
          and "depthwise" in dse.rd_branch_text(mb, dict(dse.RD_DEFAULT, bits=512, conv_wt=512), 32),
          "⑧ MobileNetV2(有 depthwise,recipe 是融合顶层):卷积 512 建不出来,说明理由")
    ds = dse_to_build.build_config(g, {"rd": 512, "gemm_rows": 2})["defines"]
    check("ACC_GEMM_WT_RD512" in ds and not any(d.startswith("GEMM_WT_RD_DW") for d in ds) and "ACC_MX_RD512" not in ds,
          "⑧ GPT-2 钉 rd=512,gemm_rows=2:写 ACC_GEMM_WT_RD512(RTL 从它推出 ACC_RD512 和两行;单写 GEMM_WT_RD_DW 故意编不过)")
    ds = dse_to_build.build_config(g, {"rd": 512, "gemm_rows": 1})["defines"]
    check("ACC_WT_HP3" in ds and "ACC_RD512" not in ds and not any("GEMM_WT_RD_DW" in d for d in ds),
          "⑧ GPT-2 钉 rd=512,gemm_rows=1:只加宽平台 = 本树的 HP3 接法(ACC_WT_HP3)")
    ds = dse_to_build.build_config(r20, {"rd": 512, "conv_wt": 512})["defines"]
    check("ACC_CONV_WT_RD512" in ds and not any(d.startswith("CONV_WT_RD_DW") or d == "ACC_RD512" for d in ds),
          "⑧ ResNet-20 钉 rd=512,conv_wt=512:写 ACC_CONV_WT_RD512(acc_rd512.vh 推出 ACC_RD512 + CONV_WT_RD_DW = 512,和构建入口同名)")
    cfg = dse_to_build.build_config(r20, {"rd": 512, "conv_wt": 512})
    nt = dse_to_build.fixed_hw_notes(r20, {"rd": 512, "conv_wt": 512}, cfg)
    check(cfg["tout"] == 32 and not any("建不出来" in x or "cannot be built" in x for x in nt),
          "⑧ ResNet-20 钉 rd=512,conv_wt=512(Tout 32):conv-rd512 已并进来,不再提示「本树建不出来」")
    fx16 = {"Tout": 16, "Tin": 16, "rd": 512, "conv_wt": 512}
    nt = dse_to_build.fixed_hw_notes(r20, fx16, dse_to_build.build_config(r20, fx16))
    check(any("Tout 32" in x for x in nt), "⑧ 钉 Tout 16 + 卷积 512:提示卷积 512 位装载只在 Tout 32 有 RTL")
    gw2 = dict(dse.RD_DEFAULT, bits=512, gemm_wt=512)
    cw2 = dict(dse.RD_DEFAULT, bits=512, conv_wt=512)
    check(dse.rd_in_tree(g, gw2, 16) and dse.rd_default_ok(g, gw2, 16)
          and not dse.rd_in_tree(g, dict(dse.RD_DEFAULT, bits=256, gemm_wt=256), 8)
          and dse.rd_in_tree(g, dict(dse.RD_DEFAULT, bits=512), 16) and dse.rd_default_ok(g, dict(dse.RD_DEFAULT, bits=512), 16)
          and not dse.rd_in_tree(r20, dict(dse.RD_DEFAULT, bits=512), 32)
          and dse.rd_in_tree(r20, cw2, 32) and dse.rd_default_ok(r20, cw2, 32) and not dse.rd_in_tree(r20, cw2, 16),
          "⑧ rd_in_tree / rd_default_ok:GEMM 两行(Tout 16、平台 512)和卷积 512(Tout 32、平台 512)本树能建、缺省可选(default_pick,定稿);"
          "Tout 8 一拍两行没有 RTL;GEMM 模型只加宽平台能建也缺省可选(HP3);纯卷积只加宽平台不在(generic)")
    import export_project as ep
    add, _n = ep.rd_canvas_macros(["matrix", "elem"], {"matrix": {"gemm_wt_rd_dw": 512}}, 512, None, {"matrix": 16})
    check(add == ["ACC_GEMM_WT_RD512"], "⑧ GUI 画布:GEMM 装载 512 + 平台 512 → %s" % add)
    add, nt = ep.rd_canvas_macros(["matrix", "elem"], {"matrix": {"gemm_wt_rd_dw": 256}}, 512, None, {"matrix": 8})
    check(add == ["ACC_GEMM_WT_RD512"] and any("Tout 16" in x for x in nt), "⑧ GUI 画布:Tout 8 选 GEMM 两行 + 平台 512 → 提示只在 Tout 16 有 RTL")
    add, _n = ep.rd_canvas_macros(["matrix", "elem"], {"matrix": {"gemm_wt_rd_dw": 256}}, 256, None, {"matrix": 16})
    check(add == [], "⑧ GUI 画布:都选 256 → 不写宏")
    add, nt = ep.rd_canvas_macros(["convint8", "pool"], {"convint8": {"conv_wt_rd_dw": 512}}, 256, None)
    check(add == ["CONV_WT_RD_DW=512"] and any("min" in x for x in nt), "⑧ GUI 画布:卷积装载 512、平台 256 → 写宏并提示白加面积")
    add, _n = ep.rd_canvas_macros(["matrix", "elem", "mx"], {"mx": {"mx_rd_dw": 512}}, 512, ["MX_RD_DW=512"])
    check(add == ["ACC_MX_RD512"], "⑧ GUI 画布:MX 读口 512 + 平台 512 → ACC_MX_RD512(交付名)")

    # ⑨ 本树建不出来的组合只在用户把让它建不出来的旋钮都钉住时才选(2026-12-10 抽取差分 F7)
    inc = []
    for mdl in (g, r20, mb):
        for tout in (8, 16, 32):
            for rd in dse.rd_options(mdl, tout, {"_rd_all": 1}) + [dict(dse.RD_DEFAULT, bits=b) for b in (64, 128, 512)]:
                if bool(dse.rd_pins_needed(mdl, rd, tout)) == dse.rd_in_tree(mdl, rd, tout):
                    inc.append((mdl.get("name"), tout, dse.rd_key(rd, tout)))
    check(not inc, "⑨ rd_pins_needed 非空 ⟺ rd_in_tree 为假(GPT-2 / ResNet-20 / MobileNetV2 × Tout 8 / 16 / 32 × 全部读通路;不一致 %s)" % inc[:3])
    check(dse.rd_pins_needed(g, dict(dse.RD_DEFAULT, bits=256, gemm_wt=256), 8) == {"gemm_rows", "Tout", "rd"}
          and dse.rd_pins_needed(g, dict(dse.RD_DEFAULT, bits=512, gemm_wt=512), 16) == set(),
          "⑨ Tout 8 + 平台 256 的 GEMM 两行要钉 gemm_rows、Tout、rd 三个才算用户要的;Tout 16 + 512 本树能建")
    gm = net_fp16("gemma3_270m")
    for fx in ({"Tout": 8, "Tin": 8, "buf": 262144, "rd": 256}, {"Tout": 8, "rd": 512}, {"Tout": 16, "rd": 256},
               {"Tout": 32, "rd": 256}, {"Tout": 8, "gemm_rows": 2}, {"Tout": 16, "gemm_rows": 2}):
        try:
            with contextlib.redirect_stdout(io.StringIO()):
                ds = dse_to_build.export_kwargs(gm, fx)["defines"]
            ok9 = dse_to_build.unbuildable_defines(ds) is None
        except dse_to_build.FixedHwError:
            ok9 = False
        check(ok9, "⑨ Gemma-3 --fixed-hw %s:导得出来,没有 RTL 故意展开失败的宏(单写 GEMM_WT_RD_DW)" % fx)
    for fx in ({"Tout": 8, "rd": 256, "gemm_rows": 2}, {"Tout": 16, "rd": 256, "gemm_rows": 2}):
        try:
            with contextlib.redirect_stdout(io.StringIO()):
                dse_to_build.export_kwargs(gm, fx)
            check(False, "⑨ Gemma-3 钉 %s 被拒" % fx)
        except dse_to_build.FixedHwError as e:
            check("ACC_GEMM_WT_RD512" in str(e), "⑨ Gemma-3 钉 %s:导出之前拒绝,说明要平台 512(ACC_GEMM_WT_RD512)" % fx)

    print("")
    print("test_dse_rd: %d 项不过" % len(FAILS) if FAILS else "test_dse_rd: 全部通过")
    return 1 if FAILS else 0


if __name__ == "__main__":
    sys.stdout.reconfigure(encoding="utf-8")
    sys.exit(main())
