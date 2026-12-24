#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""test_dse_precision.py —— DSE 精度维度 / MX 算子 / 目标函数的回归(scripts/check_flow_smoke.py 里也跑这一份)。

    python models/test_dse_precision.py        # 全过印 PASS,退出码 0;有一条不对印 FAIL 和是哪条

查的东西:
  ① Qwen 默认(困惑度容许 +1%、目标 = 一次请求)选 全 MXINT8 + 16×16 + 现有 RTL 的 MX 档、阵列 8 行、读口 512 位(2026-12-09 起交付;
     512 位的面积只在 8 行量过,所以只看解码时也选 8 行 512 位 —— 以前 256 位时几行一样快、选 1 行);
  ② 容许损失的边界:MXINT8 是 +0.737%,容许 0.73% 选 FP16、0.74% 选 MXINT8;
     B6-3 起 RTL 有 MXFP6 E2M3:gate/up E2M3 是 +1.253%,容许 1.25% 仍是 MXINT8、1.26% 换成它;全部 E2M3 是 +2.568%,2.56% / 2.57% 是下一个边界;
     gate/up MXFP4 + GPTQ(+3.316%)也在容许内时仍选全部 E2M3(解码拍数更少);
  ③ 要 RTL 改动的方案(块旋转)容许再大也不选;RTL 里没有的格式(NVFP4 …)写进层表也被排除;
  ④ RTL 里的格式说明删掉一种(模拟 RTL 不支持),那种格式就不参与;
  ⑤ 解码受带宽限制:同一个阵列上所有 MX 档的解码时间相同;prefill 在缓存够时随档变快;
  ⑥ GPT-2 / Gemma / DeiT / ViT 按各自的精度数据选格式(2026-12-09 起;之前没有精度数据时是 FP16、不挂 MX);CNN 仍是 INT8、阵列档不变;
  ⑦ Qwen 按 --objective table(层表走一遍)、困惑度容许 0.5%(只剩 FP16)是 118,349,337 拍(2026-12-09 DSE 定稿起 GEMM 512
     缺省可选;256 位时 122,603,545);不收紧时 MXINT8 + MX 8 行、读口 512 位更快,56,206,389 拍(2026-12-09 夜 CAL_MX_CALL 1340 → 310、LayerNorm 按段四参数式之后;之前 57,609,540 / FP16 122,621,346,再之前 58,497,240;256 位读口时 104,464,964 拍,起;FP16 那个数的历史:晚逐元素按板上扫描重标、LayerNorm 在纯 PS 上重标之后;是 138,436,934:注意力投影按 GQA 拆开、silu·mul 按双输入、加了 ln_f / lm_head 和逐元素调用开销之后;最早是 123,911,184)。
  ⑧ 英文输出(GUI 英文界面的 DSE 窗口、AIVADO_LANG=en 的命令行)里精度两段没有中文 —— 层表里给英文用的字段(board_en / source_en …)不许夹中文文件名(GUI 检查 g15 的 G2)。
  ⑨ 共享格式库(mx-all aee2292b)的面积:一组格式取包含它的、量过的掩码里最便宜的;Tout 没量过的按 t16 线性缩放;
     按矩阵口径的 MX 档有了估算面积但仍不参与选型;新加的 9 种格式的精度数据参与容许判断,但(算子, 格式)不支持,Qwen 仍选全 MXINT8。
"""
import copy
import io
import json
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
try:
    sys.stdout.reconfigure(encoding="utf-8", errors="replace")
except (AttributeError, ValueError):
    pass
import dse  # noqa: E402


def load(name):
    return json.load(io.open(os.path.join(HERE, "nets", name + ".json"), encoding="utf-8"))


def ub_of(model, **kw):
    return dse.unified_best(model, None, **kw)


def fmts(ub):
    a = ub["cand"]["assign"]
    return None if a is None else tuple(a[c] for c in ub["precision"]["classes"])


def run():
    bad = []

    def check(cond, what):
        print("  %-4s %s" % ("ok" if cond else "★错", what))
        if not cond:
            bad.append(what)

    q = load("qwen05b")
    u = ub_of(q)
    check(fmts(u) == ("mxint8",) * 4 and (u["tin"], u["tout"]) == (16, 16) and u["mx_tier"] and u["mx_tier"]["calibrated"],
          "Qwen 默认选 全 MXINT8 + 16×16 + 标定过的 MX 档(实际 %s %d×%d)" % (fmts(u), u["tin"], u["tout"]))
    check(u["objective"]["kind"] == "request", "Qwen 的目标是一次请求(prefill + 解码)")
    check(u["mx_tier"]["rows"] == 8, "Qwen 选 MX 阵列 8 行(首词进目标;实际 %s 行)" % u["mx_tier"].get("rows"))
    check(int(u["mx_tier"].get("rd_dw") or 256) == 512, "Qwen 选 MX 读口 512 位(交付的那一档;实际 %s 位)" % u["mx_tier"].get("rd_dw"))
    ud = ub_of(q, objective="decode")
    check(ud["mx_tier"]["rows"] == 8 and int(ud["mx_tier"].get("rd_dw") or 256) == 512,
          "只看解码时选 8 行、读口 512 位(512 位只在 8 行量过面积;解码快一倍;实际 %s 行、%s 位)"
          % (ud["mx_tier"].get("rows"), ud["mx_tier"].get("rd_dw")))
    #   只看解码:读口 512 位的 MXINT8(8 行)比 1 行 256 位的 MXFP6 快,MXFP6 不再换进来;容许 3.32% 起 gate/up 换 MXFP4(同一档里有)。
    #     (256 位时代:1.26% 起 gate/up MXFP6、2.57% 起全 MXFP6 —— 加格式的档多行的面积还没量,rows_calibrated_max = 1)
    for tol, want in ((0.73, ("fp16",) * 4), (0.74, ("mxint8",) * 4), (1.25, ("mxint8",) * 4), (1.26, ("mxint8",) * 4),
                      (2.56, ("mxint8",) * 4), (2.57, ("mxint8",) * 4), (3.32, ("mxint8", "mxfp4", "mxint8", "mxint8"))):
        f = fmts(ub_of(q, objective="decode", tol={"ppl": tol}))
        check(f == want, "只看解码、困惑度容许 %.2f%% → %s(实际 %s)" % (tol, "/".join(want), f and "/".join(f)))
    #   一次请求(缺省):8 行的 MXINT8 / MXFP4 在 prefill 上赢过 1 行的 MXFP6,MXFP6 不进来
    for tol, want in ((0.73, ("fp16",) * 4), (0.74, ("mxint8",) * 4), (3.31, ("mxint8",) * 4),
                      (3.32, ("mxint8", "mxfp4", "mxint8", "mxint8"))):
        f = fmts(ub_of(q, tol={"ppl": tol}))
        check(f == want, "困惑度容许 %.2f%% → %s(实际 %s)" % (tol, "/".join(want), f and "/".join(f)))
    u100 = ub_of(q, tol={"ppl": 100.0})
    check(u100["cand"]["recipe"] != "gptq+rotation", "要激活旋转的方案容许再大也不选(实际 %s)" % u100["cand"]["recipe"])
    q2 = copy.deepcopy(q)
    q2["precision"]["measured"].append({"formats": {"attn": "nvfp4", "ffn_gu": "nvfp4", "ffn_down": "nvfp4", "head": "nvfp4"}, "value": 19.01})
    p2 = dse.precision_plan(q2)
    check(any("nvfp4" in str(c["assign"]) for c in dse.precision_plan(q2, tol={"ppl": 1.0})["cands"]),
          "B6-2 起 RTL 有 NVFP4:层表写进它(+0.06%)就参与")
    mx_fm = dse.unit_formats()["mx"]["mx"]
    saved = mx_fm["wt"]
    mx_fm["wt"] = [w for w in saved if w != "MXINT8"]
    dse._REG_CACHE.pop("ops", None)
    try:
        f = fmts(ub_of(q))
    finally:
        mx_fm["wt"] = saved
        dse._REG_CACHE.pop("ops", None)
    check(f == ("fp16",) * 4, "MX 档的格式全集里没有 MXINT8 时退回 FP16(实际 %s)" % (f and "/".join(f)))
    # 逐算子:格式由算子登记(gui/ops_builtin.json 的 formats),(算子, 格式)没有模型的判不支持
    of = dse.op_formats()
    check(all(of.get(op) for op in ("matrix", "elem", "convint8", "pool", "depthwise", "convdw", "mx")),
          "每个算子都登记了能执行的格式(gui/ops_builtin.json 的 formats)")
    check(of["mx"][0] == "mxint8" and of["matrix"][0] == "fp16" and of["convint8"][0] == "int8",
          "本来的格式排第一(实际 mx %s、matrix %s、convint8 %s)" % (of["mx"][0], of["matrix"][0], of["convint8"][0]))
    check(dse.format_support("mx", "mxint8")[0] and dse.format_support("matrix", "fp16")[0], "(mx, MXINT8)、(matrix, FP16) 可用")
    check(not dse.format_support("matrix", "mxint8")[0], "matrix 算子没声明 MXINT8 → 不支持")
    check(not dse.format_support("conv", "fp16")[0], "(conv, FP16) 没有 DSE 模型 → 不支持,不拿别的模型猜")
    check(not dse.format_support("mx", "fp8_e4m3_ch")[0], "FP8 逐通道 RTL 里没有(mx 的 formats 不含)→ 不支持")
    saved_m = set(dse.PREC_MODELS)
    dse.PREC_MODELS.discard(("mx", "mxint8"))
    try:
        f = fmts(ub_of(q))
    finally:
        dse.PREC_MODELS.clear()
        dse.PREC_MODELS.update(saved_m)
    check(f == ("fp16",) * 4, "(mx, MXINT8) 没有模型时退回 FP16(实际 %s)" % (f and "/".join(f)))
    #   只看各 MX 档「本来的」平台(读口 512 → 平台 512,否则 256;dse._rec_on_base_rd):平台 512 + MX 读口 256
    #     那几条是 HP3 接法,GEMM 那几层另快 1.3%,不属于「同一读口位宽」的比较(models/test_dse_rd.py 管读通路)
    mx16 = [r for r in u["recs"] if r["tier"] is not None and r["tout"] == 16 and r["cand"] is u["cand"] and dse._rec_on_base_rd(r)]
    decs = {}
    for r in mx16:
        decs.setdefault(int(r["tier"].get("rd_dw") or 256), set()).add(r["obj"]["decode"])
    #   解码受带宽限制:同一读口位宽的档解码时间相同;512 位 11,886,563 拍 ≈ 0.119 s/token、256 位 19,604,707 ≈ 0.196(板上主机墙钟 0.114 / 0.192;
    #     每 token 的 CPU 常数 2026-12-09 夜换成测时版直接量的 2,697,446(含 argmax 在 softmax 引擎上的 26.6 万拍),之前 11,418,082 / 19,136,226;CAL_MX_CALL 2000 时是 11,529,622 / 19,247,766)
    check(len(mx16) > 1 and sorted(decs) == [256, 512] and all(len(v) == 1 for v in decs.values())
          and decs[512] == {11886563} and decs[256] == {19604707},
          "16×16 上 %d 个 MX 档:同一读口位宽解码时间相同,512 位 11,886,563 拍、256 位 19,604,707 拍(实际 %s)"
          % (len(mx16), {k: sorted(v) for k, v in decs.items()}))
    #   2026-12-17 起 prefill 带上预填充的 CPU 段(dse.cpu_prefill,和档无关的常数),「随档变快 5 倍」说的是阵列那部分:看 prefill_acc
    pre = sorted(r["obj"]["prefill_acc"] for r in mx16)
    check(pre[0] < pre[-1] / 5, "prefill(加速器部分)在缓存够时随档变快(最快 %s,最慢 %s)" % (dse.fmt_time(pre[0]), dse.fmt_time(pre[-1])))
    #   2026-12-09 DSE 定稿起加宽 GEMM 装载 default_pick = true(改进清单第 42 条):FP16 选 512 + 一拍两行,
    #     118,349,337 拍(256 位时 122,603,545,还是那份对照清单 qwen05b.json 的 bit)
    ut = ub_of(q, objective="table", tol={"ppl": 0.5})
    check(fmts(ut) == ("fp16",) * 4 and ut["total"] == 118349337, "Qwen 按层表走一遍、只许 FP16:118,349,337 拍(实际 %s)"
          % "{:,}".format(ut["total"]))
    ut8 = ub_of(q, objective="table")
    check(fmts(ut8) == ("mxint8",) * 4 and ut8["mx_tier"]["rows"] == 8 and int(ut8["mx_tier"].get("rd_dw") or 256) == 512
          and ut8["total"] == 56206389,
          "Qwen 按层表走一遍(64 个 token):MXINT8 + MX 8 行 512 位比 FP16 快,56,206,389 拍(实际 %s,%s 行)"
          % ("{:,}".format(ut8["total"]), ut8["mx_tier"] and ut8["mx_tier"].get("rows")))
    #   2026-12-09(改进清单第 28 条):GPT-2 / Gemma / DeiT / ViT 有了各自的精度数据,按类选最快且过线的格式
    for name, want in (("gpt2_small", ("mxint8",) * 4 + ("fp16",)),
                       ("gemma3_270m", ("mxint8", "fp16", "mxint8", "mxint8")),
                       ("deit_small", ("mxint8",) * 3),
                       ("vit_small", ("mxint8", "mxfp4", "mxfp4"))):
        uu = ub_of(load(name))
        check(fmts(uu) == want and uu["mx_tier"] and uu["mx_tier"].get("rows") == 8
              and int(uu["mx_tier"].get("rd_dw") or 256) == 512 and uu["tout"] == 16,
              "%s 按自己的精度数据选 %s、MX 8 行 512 位、16×16(得 %s)" % (name, "/".join(want), fmts(uu)))
    #   2026-12-09 DSE 定稿起卷积 512 缺省可选:ResNet-20 的统一最优是 64×32 + 512(96,752 拍,比 32×32 + 512 的 96,839 只快 0.1%);
    #     建 bit 的 dse_to_build 先按 256 位平台定阵列(32×32)再挑读通路,交付 32×32 + 512(KNOWN_OK,docs/重建清单-2026-12-09.md)
    for name, arr in (("resnet20", (64, 32)), ("mobilenetv2", (32, 32)), ("vgg16", (64, 32)), ("resnet50", (64, 32))):
        uu = ub_of(load(name))
        check(uu["precision"]["base"] == "int8" and (uu["tin"], uu["tout"]) == arr,
              "%s:INT8、阵列 %d×%d 不变" % (name, arr[0], arr[1]))
    a = dse.mx_lib_area(["mxint8", "mxfp4"], 16)
    check(a["point"] == "legacy_t16" and a["lut"] == 26835 + 6370 and a["dsp"] == 513 and not a["scaled"],
          "MXINT8 + MXFP4 @ t16 = legacy 掩码 26,835 + 非阵列 6,370 LUT(得 %s %s)" % (a["point"], a["lut"]))
    a = dse.mx_lib_area(["mxfp4", "nvfp4"], 16)
    check(a["point"] == "fp4pair_t16", "MXFP4 + NVFP4 取 fp4pair 掩码,不取全部 9 种(得 %s)" % a["point"])
    a = dse.mx_lib_area(["nvfp4", "fp8_e4m3_ch"], 32)
    check(a["point"] == "all_t32" and not a["scaled"] and a["lut"] == 234272 + 6370,
          "NVFP4 + FP8 @ t32 只有全部 9 种的掩码包含,用量过的 t32 点(得 %s %s)" % (a["point"], a["lut"]))
    a = dse.mx_lib_area(["mxint8"], 8)
    check(a["scaled"] and a["array"]["lut"] == int(round(20915 / 2.0)), "MXINT8 @ t8 没量过:t16 线性缩放一半(得 %s)" % a["array"])
    uq = ub_of(load("qwen05b"))
    est = [r for r in uq["recs"] if r["tier"] is not None and not r["tier"].get("calibrated")]
    check(est and all(r["tier"].get("area") and not r["selectable"] for r in est),
          "按矩阵口径的 MX 档:有估算面积、都不参与选型(%d 个)" % len(est))
    ex = [why for what, why in uq["precision"]["excluded"] if what and what[0] == "/".join(dse.fmt_label(f) for f in ("mxint8", "fp8_e4m3_ch", "mxint8", "mxint8"))]
    check(ex and "+0.84%" in ex[0], "FP8 E4M3 只换 gate/up:精度 +0.84%% 在容许内,但(mx, fp8)不支持 → 排除(%s)" % (ex[:1],))
    check(fmts(uq) == ("mxint8",) * 4, "加了 9 种格式的精度数据之后 Qwen 仍选全 MXINT8(得 %s)" % (fmts(uq),))
    import re
    import aivado_i18n
    cjk = re.compile(r"[㐀-鿿]")
    old = aivado_i18n.LANG
    aivado_i18n.LANG = "en"
    try:
        for fn in sorted(os.listdir(os.path.join(HERE, "nets"))):
            if not fn.endswith(".json"):
                continue
            m = load(fn[:-5])
            uu = ub_of(m)
            zh = [x for x in dse.precision_lines(m, uu) + dse.precision_section_lines(m, uu) if cjk.search(x)]
            check(not zh, "%s:英文的精度两段没有中文%s" % (fn[:-5], ("(有:%s)" % zh[0][:80]) if zh else ""))
    finally:
        aivado_i18n.LANG = old
    return bad


def main():
    print("--- DSE 精度维度 / MX 算子 / 目标函数的回归")
    bad = run()
    print("FAIL:%d 条不对" % len(bad) if bad else "PASS")
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
