#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""verify_hwcost.py —— 复算 DSE 的【硬件成本(LUT)】估算误差,对照论文的 4.1–9.6%(FPGA)。

    python models/verify_hwcost.py          # 2026-09 那一批的 LUT 表;纯 PS 平台的基座和整条 C_LUTeq 误差
    python models/verify_hwcost.py --check  # 顺便核对内嵌数字是否与报告一致

前面一段是 2026-09 那一批(CNN 走 PL DDR4 / MIG 的平台)只算 LUT 的标定,按当时的基座复算,留作记录。
末尾「整条 C_LUTeq」一段是 dse 现在用的标定(纯 PS 平台、B5 之后的 RTL)。论文的 FPGA 成本是
  LUT / FF / DSP / BRAM 折成一个数(C_LUTeq = LUT + 0.5·FF + 521.5·DSP + 586·BRAM36),误差也应该按这个数算。

数字怎么来的:全部从报告文件里读出来后**内嵌在本文件**(与 models/verify_calib.py 同一规矩)。
  2026-09 那一批的报告按 `fpga/*/.gitignore` 的政策不进 git(「留在磁盘和归档里,不在 git 里」),
  所以干净 clone 里没有它们 —— 内嵌 + 注明出处,才能让任何人跑得动这张误差表;
  那一批的报告在仓库里(formal/board/data-2026-12-06/b5cnn/reports/)。
  加 `--check` 会把内嵌值与找得到的报告重新对一遍,防止数字抄错或过期。
最后一段「逐项资源」把 C_LUTeq 拆回 LUT / FF / DSP / BRAM 四项,各自的估算误差和各占 C_LUTeq 的份额
  (第三份审稿意见要表 VII 逐项给;改进清单第 53 条)。

整片数字 = post-route(真实布线后);算子/加速器数字 = out-of-context 综合(post-synth)。
  两者不是同一阶段,所以"基座 = 整片 − 加速器"是工程估计;但用它去预测【没参与拟合的】
  5 颗 bit,误差都在 0.6% 以内,这就是这个分解站得住的证据。

为什么要改模型:现行 `dse.soc_lut_cost()` =
      SOC_BASE(50,000) + OP_BASE[prec] + Tout² × PE_LUT[prec]
  它在被标定的两个档上很准(CNN Tout32 +0.7%、transformer Tout16 +5.3%),但:
    ①**只算一套阵列** → CNN 的 dw / fuse bit 各多/换一个算子,差 −22.4% / −22.9%;
    ②**按方阵算 PE**   → VGG 那颗俗称"64×32"的 bit 实为 base_Tin=64 / 阵列 Tout=32
      (`CI8_ARR_TIN=64 CI8_ARR_TOUT=32`),式子里没有 Tin,差 −14.7%。
"""
import argparse
import io
import json
import os
import re
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(ROOT, "models"))

#   ---- 整片 SoC:post-route CLB LUTs(报告名 -> 值),从各报告读出 ----
FULL = [
    # (名字, 报告相对路径, 精度, Tout, Tin, 组成, 实测 LUT, 说明)
    ("CNN from_src pc100", "fpga/zcu102_cnn/post_route_util_from_src.rpt",
     "int8", 32, 32, "convint8", 116176, "convint8+pool(基座反解用的拟合点之一)"),
    ("CNN floor", "fpga/zcu102_cnn/post_route_util_floor.rpt",
     "int8", 32, 32, "convint8", 115890, "同算子集,GAP-on-pool 变体"),
    ("CNN allfix", "fpga/zcu102_cnn/post_route_util_allfix.rpt",
     "int8", 32, 32, "convint8", 116230, "同算子集的早期变体"),
    ("CNN pcfix", "fpga/zcu102_cnn/post_route_util_pcfix.rpt",
     "int8", 32, 32, "convint8", 116075, "同算子集的早期变体"),
    ("CNN dw", "fpga/zcu102_cnn/post_route_util_dw.rpt",
     "int8", 32, 32, "convint8+depthwise", 150687, "★多一个专用 depthwise 算子"),
    ("CNN fuse", "fpga/zcu102_cnn/post_route_util_fuse.rpt",
     "int8", 32, 32, "convdw", 151804, "★convint8+depthwise 换成融合算子 convdw_shell"),
    ("CNN t64_bigwt", "fpga/zcu102_cnn/post_route_util_from_src_t64_bigwt.rpt",
     "int8", 32, 64, "convint8_t64", 137231, "★base_Tin=64 / 阵列 Tout=32(另一个拟合点)"),
    ("DeiT from_src_mo", "fpga/zcu102_psddr/post_route_util_deit_from_src_mo.rpt",
     "fp16", 16, 16, "matrix_elem", 183252, "matrix+elem,Tout16(交付 DeiT/ViT bit)"),
    ("LLM from_src_mo", "fpga/zcu102_psddr/post_route_util_llm_from_src_mo.rpt",
     "fp16", 16, 16, "matrix_elem", 183472, "同上,GPT-2/Qwen 共用"),
    ("DeiT from_src(旧 fabric)", "fpga/zcu102_psddr/post_route_util_deit_from_src.rpt",
     "fp16", 16, 16, "matrix_elem", 183550, "同算子集,fabric 选项不同"),
    ("Qwen from_src(旧)", "fpga/zcu102_psddr/post_route_util_qwen_from_src.rpt",
     "fp16", 16, 16, "matrix_elem", 183111, "同上"),
    ("GPT-2 rms128_r3(旧)", "fpga/zcu102_psddr/post_route_util_rms128_r3.rpt",
     "fp16", 16, 16, "matrix_elem", 183612, "同上"),
]

#   ---- OOC(post-synth)CLB LUTs:算子与加速器顶层 ----
#   加速器顶层 = 算子 + pool + 控制/数据两个 crossbar + width resizer
OOC = {
    "acc_cnn_t32": ("fpga/ooc/ooc_acc_cnn_t32_util.rpt", 90826,
                    "aivado_acc_flat @cnn_t32(ooc_acc_top.tcl cnn_t32,2026-09-23)"),
    "acc_cnn_t32_dw": ("fpga/ooc/ooc_acc_cnn_t32_dw_util.rpt", 125291,
                       "aivado_acc_flat @cnn_t32_dw(ooc_acc_top.tcl cnn_t32_dw,2026-09-23)"
                       "—— ★加性假设的独立检验:acc_cnn_t32 90,826 + dw_shell 33,638 = 124,464,"
                       "实测 125,291,差 +827(0.66%);两个加数都没参与过任何拟合"),
    "acc_cnn_t64": ("fpga/ooc/ooc_acc_cnn_t64_util.rpt", 111845,
                    "aivado_acc_flat @cnn_t64(ooc_acc_top.tcl cnn_t64,2026-09-23)"),
    "acc_llm_t16": ("fpga/ooc/ooc_acc_llm_t16_util.rpt", 159795,
                    "aivado_acc_flat @llm_t16(ooc_acc_top.tcl llm_t16,2026-09-23)"),
    "convint8":    ("fpga/ooc/ooc_ci8_util.rpt", 79354, "convi8pc_shell @Tout32/Tin32"),
    "depthwise":   ("fpga/ooc/ooc_dw_util.rpt", 33638, "dw_shell @Tout32"),
    "convdw":      ("fpga/ooc/ooc_convdw_util.rpt", 114625, "convdw_shell(融合)@Tout32"),
    #   仅供参考、**不参与成本模型**:pool 在 transformer 档(POOL_T8)的单算子面积。
    #     量它的原因是 pool 是唯一没有裁剪宏的算子(没有 DISABLE_POOL),于是 LLM/ViT 那几颗 bit
    #     里它是**裁不掉的死算子**。4,359 LUT / 14 DSP = 那几颗 bit(183,365 LUT)的 2.4%。
    #     ⚠**别拿它去分解 CNN 那档的"pool/互联 11,472"** —— CNN 用 POOL_T32,档位不同、面积不同。
    #     混档会把面积记到错误的算子上。
    "pool_t8":     ("fpga/ooc/ooc_pool_util.rpt", 4359,
                    "pool_shell @POOL_T8(transformer 档,ooc_pool.tcl,2026-09-23);"
                    "WNS(OOC,100MHz)=+2.391;仅作「要不要补 DISABLE_POOL」的决策输入"),
}


#   2026-09 那一批反解出的 SoC 基座(LUT;两点的均值,见 main 末尾的打印),上面那张表按它复算。
BASE_2609 = {"int8": 25370, "fp16": 23570}


#   ---- 整条 C_LUTeq:四类资源(LUT, FF, DSP, BRAM36 tile),按纯 PS 平台标定 ----
#   上面两张表是 2026-09 那一批(CNN 走 PL DDR4 / MIG 的平台)的 LUT 数字,留作那次标定的复算。
#   交付的 bit 全部是纯 PS 平台(fpga/zcu102_psddr,没有 MIG),B5 之后的 RTL 的 DMA 和查表也不同,
#   所以 dse 的成本常数(CAL_SOC_BASE_* / CAL_ACC_*)用下面这一批标定:
#     整片   = B5 最终 head 重建的 9 颗纯 PS bit 的 post-route(run_cnn_ps.ps1,);
#     加速器 = 同一 head 的 OOC 综合(ooc_acc_top.tcl 的四个配置,经 scripts/rtl_netlist_baseline.py 跑出的 _util.rpt)。
#   报告都在仓库里:formal/board/data-2026-12-06/b5cnn/reports/(上板记录同一个目录)。
PS_REPORTS = "formal/board/data-2026-12-06/b5cnn/reports"
#   加速器 OOC(层次报告 (top) 行):键 = dse 的 (精度, Tout, Tin, 额外算子)
PS_OOC = {
    ("int8", 32, 32, ()): ("ooc_acc_cnn_t32_util.rpt", (91406, 86243, 1157, 85.5)),
    ("int8", 32, 64, ()): ("ooc_acc_cnn_t64_util.rpt", (112287, 140498, 2181, 246.5)),
    ("int8", 32, 32, ("depthwise",)): ("ooc_acc_cnn_t32_dw_util.rpt", (125897, 95285, 1236, 153.0)),
    ("fp16", 16, 16, ()): ("ooc_acc_llm_t16_util.rpt", (157330, 55422, 538, 222.0)),
}
#   整片 post-route。「标定」= 用来反解基座的那颗(每种精度一颗,宏集与 OOC 配置相同的那颗);其余都是留出的。
PS_FULL = [
    # (bit, 用它的清单, 精度, Tout, Tin, 额外算子, 角色, (LUT, FF, DSP, BRAM36))
    ("cnn_pso_p32", "vgg16_t32、resnet50_t32", "int8", 32, 32, (), "标定", (107885, 109496, 1161, 97.5)),
    ("cnn_pso_p32f", "resnet20", "int8", 32, 32, (), "留出", (107727, 108515, 1161, 83.5)),
    ("cnn_pso_p64", "vgg16、resnet50", "int8", 32, 64, (), "留出", (128843, 173757, 2185, 272.5)),
    ("cnn_pso_pdw", "mobilenetv2", "int8", 32, 32, ("depthwise",), "留出", (142368, 118599, 1240, 165.0)),
    ("llm_pso", "qwen05b、qwen05b_base", "fp16", 16, 16, (), "标定", (174829, 94089, 542, 234.0)),
    ("deit_pso", "deit_small、vit_small", "fp16", 16, 16, (), "留出", (175394, 94019, 542, 234.0)),
    ("gpt2_pso", "gpt2_small、gemma3_270m", "fp16", 16, 16, (), "留出", (175350, 94342, 542, 234.0)),
    ("llm_mx_pso", "qwen05b_mx、mx_selftest", "fp16", 16, 16, ("mx",), "留出", (182648, 97658, 607, 242.0)),
]


def read_res4(path):
    """从一份 report_utilization 报告取 (LUT, FF, DSP, BRAM36 tile);平铺报告和层次报告都认。拿不到返回 None。"""
    if not os.path.exists(path):
        return None
    t = io.open(path, encoding="utf-8", errors="replace").read()
    m = re.search(r"^\|\s*\S+\s*\|\s*\(top\)\s*\|(.+)$", t, re.M)
    if m:      # 层次报告:Total LUTs | Logic LUTs | LUTRAMs | SRLs | FFs | RAMB36 | RAMB18 | URAM | DSP Blocks
        c = [x.strip() for x in m.group(1).split("|")]
        return (int(c[0]), int(c[4]), int(c[8]), int(c[5]) + int(c[6]) / 2.0)

    def g(name):
        mm = re.search(r"^\|\s*" + name + r"\s*\|\s*([\d.]+)\s*\|", t, re.M)
        return float(mm.group(1)) if mm else None
    v = (g(r"CLB LUTs\*?"), g(r"CLB Registers"), g(r"DSPs"), g(r"Block RAM Tile"))
    return None if None in v else (int(v[0]), int(v[1]), int(v[2]), v[3])


def _ps_estimate(dse, prec, tout, tin, extra, mx_rows=1):
    """dse 的四类资源估算;MX 档 = 不带 MX 的估算 + dse 的 MX 面积(扫描 mx_t16i16_b0;mx_rows 行时按登记表的每行面积加)。"""
    if "mx" in extra:
        est = dict(dse.soc_resources_calibrated(prec, tout, tin))
        a = next(t for t in dse.mx_tiers(tout) if (t.get("rows") or 1) == mx_rows)["area"]
        return {k: est[k] + a[k] for k in est}
    return dse.soc_resources_calibrated(prec, tout, tin, extra_ops=extra)


def luteq_section(dse, check):
    """整条 C_LUTeq:dse 的估算(2026-12-06 按纯 PS 平台标定)对 9 颗纯 PS bit 的 post-route。"""
    if check:
        miss = diff = 0
        rows = [(os.path.join(ROOT, PS_REPORTS, "post_route_util_%s.rpt" % b), v, b) for b, _m, _p, _t, _i, _x, _r, v in PS_FULL]
        rows += [(os.path.join(ROOT, PS_REPORTS, rel), v, "OOC %s" % (k,)) for k, (rel, v) in PS_OOC.items()]
        for path, v, n in rows:
            r = read_res4(path)
            if r is None:
                miss += 1
                print("  ★缺报告 %s" % os.path.relpath(path, ROOT))
            elif tuple(r) != tuple(v):
                diff += 1
                print("  ★对不上 %-22s 内嵌 %s 报告 %s" % (n, v, r))
        print("=== 四类资源(纯 PS 一批):内嵌数字 vs 仓库里的报告:缺 %d 份,对不上 %d 处 ===" % (miss, diff))
        print()
    #   基座 = 标定那颗的整片 − 同宏集的加速器 OOC;dse 里的常数应当就是它(防抄错)
    print("=== SoC 基座(整片 post-route − 加速器 OOC,纯 PS 平台,2026-12-06)===")
    for b, _m, prec, tout, tin, extra, role, full in PS_FULL:
        if "mx" in extra:
            continue
        acc = PS_OOC[(prec, tout, tin, extra)][1]
        base = tuple(f - a for f, a in zip(full, acc))
        print("  %-13s %-5s %s  基座 LUT %6s  FF %6s  DSP %2d  BRAM36 %5g"
              % (b, prec, role, f"{base[0]:,}", f"{base[1]:,}", base[2], base[3]))
        if role == "标定":
            want = (dse.CAL_SOC_BASE_LUT[prec], dse.CAL_SOC_BASE_RES[prec]["ff"], dse.CAL_SOC_BASE_RES[prec]["dsp"],
                    dse.CAL_SOC_BASE_RES[prec]["bram36"])
            if tuple(want) != base:
                print("    ★dse 里的基座 %s 与这里反解的不一样" % (want,))
    print()
    print("=== 整条 C_LUTeq = LUT + 0.5·FF + 521.5·DSP + 586·BRAM36:dse 的估算 对 纯 PS bit 的 post-route ===")
    print("%-13s %-4s %-10s | %9s %9s %6s %7s %11s | %9s %9s %6s %7s %11s | %8s %8s"
          % ("bit", "角色", "阵列", "估 LUT", "估 FF", "估 DSP", "估 BRAM", "估 C_LUTeq",
             "LUT", "FF", "DSP", "BRAM", "C_LUTeq", "误差", "只算 LUT"))
    held = []
    for b, _m, prec, tout, tin, extra, role, meas in PS_FULL:
        est = _ps_estimate(dse, prec, tout, tin, extra)
        ce, cm = dse.luteq(**est), dse.luteq(*meas)
        e = 100.0 * (ce - cm) / cm
        el = 100.0 * (est["lut"] - meas[0]) / meas[0]
        if role == "留出":
            held.append(abs(e))
        print("%-13s %-4s %-10s | %9s %9s %6s %7g %11s | %9s %9s %6s %7g %11s | %+7.2f%% %+7.2f%%"
              % (b, role, "%dx%d %s" % (tin, tout, prec), f"{est['lut']:,}", f"{est['ff']:,}", f"{est['dsp']:,}", est["bram36"],
                 f"{ce:,.0f}", f"{meas[0]:,}", f"{meas[1]:,}", f"{meas[2]:,}", meas[3], f"{cm:,.0f}", e, el))
    print("留出的 %d 颗:|误差| %.2f%% – %.2f%%(标定那两颗按构造是 0)" % (len(held), min(held), max(held)))
    print("  p32f 是 ResNet-20 的 floor 变体(GAP 放在池化上),BRAM 比标定那颗少 14 个 tile;")
    print("  p64 的 FF / BRAM 比「基座 + cnn_t64 的 OOC」多 1 万个 / 14 个 tile;p32、pdw 两颗反解出的基座只差几个 LUT,")
    print("  所以多出来的不在 SoC 基座里,是 64×32 那颗加速器在整片里比 OOC 大(具体在哪个实例没有拆)。")
    print()
    current_section(dse, check)
    per_resource_section(dse)
    tout8_section(dse, check)


#   ---- FP16 8×8:没有 OOC,整片反解(dse.CAL_ACC_LUT / CAL_ACC_RES 的 ("fp16", 8, 8) 那条)----
#   标定 = 12-06 同一棵树、和 llm_pso 同一天建的纯 PS 整片 llm_t8_pso(报告在仓库里);它减 fp16 基座就是加速器那一项,
#   所以它按构造误差 0。留出 = 12-16 重建的 deit_t8_pso(数字同 scripts/paper_exp/cost_err_rebuilt.py,报告在重建分支,不在仓库)。
T8_REPORT = "formal/board/data-2026-12-06/calib/reports/post_route_util_llm_t8_pso.rpt"
T8_FULL = [("llm_t8_pso", "标定", (107226, 52047, 238, 237.0)),
           ("deit_t8_pso", "留出", (107499, 51943, 242, 237.0))]


def tout8_section(dse, check):
    if check:
        r = read_res4(os.path.join(ROOT, T8_REPORT))
        print("=== FP16 8×8:内嵌 llm_t8_pso vs 仓库里的报告:%s ===" % ("对上" if r is not None and tuple(r) == T8_FULL[0][2] else "★对不上 %s" % (r,)))
    est = dse.soc_resources_calibrated("fp16", 8, 8)
    ce = dse.luteq(**est)
    print("=== FP16 8×8(整片反解,没有 OOC):dse 的估算 LUT %s / FF %s / DSP %d / BRAM36 %g,C_LUTeq %s ==="
          % (f"{est['lut']:,}", f"{est['ff']:,}", est["dsp"], est["bram36"], f"{ce:,.1f}"))
    for b, role, meas in T8_FULL:
        cm = dse.luteq(*meas)
        e = _res_err(est, meas)
        print("  %-12s %s  实 C_LUTeq %11s  误差 %+6.2f%%(LUT %+.2f%% / FF %+.2f%% / DSP %+.2f%% / BRAM %+.2f%%)"
              % (b, role, f"{cm:,.1f}", 100.0 * (ce - cm) / cm, e[0], e[1], e[2], e[3]))
    print("  DSP 的 −1.65%:12-16 重建的 FP16 bit 都比 12-06 那批多 4 个 DSP(16×16 的 deit_pso 也是 546 对 542),不是 8×8 特有的。")
    print()


#   ---- 交付的那几颗:常数是上面那一批标的,这里整批当留出 ----
#   交付的 bit 比标定那批多两次重建(缓存维护修复 6f5128f4、CSR err 上升沿 2c3289d8),
#   LUT / FF 只有布局布线的起伏(几百),BRAM / DSP 不变。不拿它们重标(标定点一换,dse.py 与 Lean Dse.lean 的常数要一起改,
#   换来的只是这几百 LUT);论文表 IV 报的是这一批,误差用的是 12-06 的常数。
CUR_REPORTS = {
    "formal/board/data-2026-12-07/csrfix/reports": ("cnn_pso_p32", "cnn_pso_p32fb64", "cnn_pso_p64", "cnn_pso_pdw"),
    "formal/board/data-2026-12-08/mxrows/reports": ("llm_mx_pso",),
    "formal/board/data-2026-12-07/cachefix/reports": ("llm_pso", "deit_pso", "gpt2_pso"),
}
#   ResNet-20 交付的是 64 KB 权重缓存那颗(p32fb64,DSE 选的),它的估算按 DSE 选的缓存计 BRAM(soc_luteq_cost 的 buf),
#   用的层表是 models/nets/resnet20.json;其余各颗按 OOC 那一档自己的缓存(和交付一样)。
CUR_FULL = [
    # (bit, 用它的清单, 精度, Tout, Tin, 额外算子, 缓存字节 / None, (LUT, FF, DSP, BRAM36)),和报告逐项核对
    ("cnn_pso_p32", "vgg16_t32、resnet50_t32", "int8", 32, 32, (), None, (108200, 109506, 1161, 97.5)),
    ("cnn_pso_p32fb64", "resnet20", "int8", 32, 32, (), 65536, (107790, 108626, 1161, 41.0)),
    ("cnn_pso_p64", "vgg16、resnet50", "int8", 32, 64, (), None, (128943, 173502, 2185, 272.5)),
    ("cnn_pso_pdw", "mobilenetv2", "int8", 32, 32, ("depthwise",), None, (142451, 118615, 1240, 165.0)),
    ("llm_pso", "qwen05b、qwen05b_base", "fp16", 16, 16, (), None, (174866, 94086, 542, 234.0)),
    ("deit_pso", "deit_small、vit_small", "fp16", 16, 16, (), None, (175502, 94020, 542, 234.0)),
    ("gpt2_pso", "gpt2_small、gemma3_270m", "fp16", 16, 16, (), None, (174897, 94348, 542, 234.0)),
    ("llm_mx_pso", "qwen05b_mx、mx_selftest", "fp16", 16, 16, ("mx",), None, (201446, 109138, 1055, 298.0)),
]
#   MX 阵列的行数(MX_ROWS):交付的 MX bit 是 8 行(对照的 1 行那颗是 183,008 / 97,678 / 607 / 242);
#   8 行的每行面积是用这颗和 1 行那颗之差标的(models/precision_formats.json 的 engines.mx.rows),所以这一行不算留出。
CUR_MX_ROWS = {"llm_mx_pso": 8}


def current_section(dse, check):
    """交付的 8 颗(2026-12-07 重建的那批;ResNet-20 是 64 KB 那颗)对 dse 的估算;常数不动,全部当留出。"""
    where = {b: d for d, bs in CUR_REPORTS.items() for b in bs}
    if check:
        bad = 0
        for b, _m, _p, _t, _i, _x, _buf, v in CUR_FULL:
            r = read_res4(os.path.join(ROOT, where[b], "post_route_util_%s.rpt" % b))
            if r is None or tuple(r) != tuple(v):
                bad += 1
                print("  ★%s 内嵌 %s 报告 %s" % (b, v, r))
        print("=== 现在交付的 8 颗:内嵌数字 vs 仓库里的报告:%d 处不对 ===" % bad)
    print("=== 现在交付的 bit(2026-12-07 两轮重建后,MX 那颗 2026-12-08 换成 8 行)对 dse 的估算;常数是 12-06 那批标的,除 MX 8 行那颗(每行面积就是拿它标的)外都是留出 ===")
    errs = []
    for b, _m, prec, tout, tin, extra, buf, meas in CUR_FULL:
        est = _ps_estimate(dse, prec, tout, tin, extra, CUR_MX_ROWS.get(b, 1))
        if buf is not None:      # 按 DSE 选的缓存计 BRAM(只有 resnet20 这一颗)
            net = json.load(io.open(os.path.join(ROOT, "models", "nets", "resnet20.json"), encoding="utf-8"))
            est = dict(est, bram36=dse.soc_bram_cost(net, tout, tin, buf))
        ce, cm = dse.luteq(**est), dse.luteq(*meas)
        e = 100.0 * (ce - cm) / cm
        errs.append(abs(e))
        print("  %-13s LUT %9s  FF %9s  DSP %5s  BRAM %6g | C_LUTeq 估 %11s  实 %11s  %+6.2f%%"
              % (b, f"{meas[0]:,}", f"{meas[1]:,}", f"{meas[2]:,}", meas[3], f"{ce:,.0f}", f"{cm:,.0f}", e))
    print("  8 颗 |误差| %.2f%% – %.2f%%" % (min(errs), max(errs)))
    print()


#   ---- 逐项资源:C_LUTeq 拆回四项(改进清单第 53 条,第三份审稿意见要表 VII 逐项给)----
#   估算的来源(dse.soc_resources_calibrated):LUT = 标定的分解式;FF / DSP / BRAM = 基座(CAL_SOC_BASE_RES)+
#   加速器 OOC(CAL_ACC_RES,四个实测档)+ MX 面积(mx_tiers 的 area)。所以 FF 是**按档查表**的:
#     · 只有 OOC 量过的四档(INT8 32×32 / 64×32 / 32×32+dw、FP16 16×16)有值,别的档 C_LUTeq 返回 None,不外推;
#     · 不随片上缓存大小变(缓存只改 BRAM:soc_bram_cost 按 buf 计);
#     · 加宽装载(ACC_CONV_WT_RD512 / ACC_GEMM_WT_RD512 / HP2-3 两条链)的 FF 用 platform_rd.json 的 area_per_256(OOC 差)和
#       一条链的实测增量加,没有整片 bit 量过(MX 读口 512 那一档除外,它的 extra_area 是两颗整片之差);
#     · 64×32 那颗加速器放进整片后比 OOC 多约 1 万个 FF(见上面 p64 那行),这一项没进模型。
def _res_err(est, meas):
    ks = ("lut", "ff", "dsp", "bram36")
    return [100.0 * (est[k] - m) / m for k, m in zip(ks, meas)]


def per_resource_section(dse):
    """把 C_LUTeq 的误差拆成 LUT / FF / DSP / BRAM 四项;每颗 bit 打一行,末尾按项给留出 bit 的最大 |误差|。"""
    w = (1.0, dse.LUTEQ_W_FF, dse.LUTEQ_W_DSP, dse.LUTEQ_W_BRAM36)
    print("=== 逐项资源:dse 的估算 对 post-route(误差 = 估 − 实,占比 = 该项折算后占实测 C_LUTeq 的份额)===")
    print("%-16s %-4s | %8s %8s %8s %8s | %18s" % ("bit", "批", "LUT", "FF", "DSP", "BRAM36", "占比 LUT/FF/DSP/BRAM"))
    worst = {}
    rows = [(b, "12-06", role, _ps_estimate(dse, prec, tout, tin, extra), meas)
            for b, _m, prec, tout, tin, extra, role, meas in PS_FULL]
    for b, _m, prec, tout, tin, extra, buf, meas in CUR_FULL:
        est = _ps_estimate(dse, prec, tout, tin, extra, CUR_MX_ROWS.get(b, 1))
        if buf is not None:
            net = json.load(io.open(os.path.join(ROOT, "models", "nets", "resnet20.json"), encoding="utf-8"))
            est = dict(est, bram36=dse.soc_bram_cost(net, tout, tin, buf))
        rows.append((b, "现行", "标定" if b in CUR_MX_ROWS else "留出", est, meas))
    for b, batch, role, est, meas in rows:
        e = _res_err(est, meas)
        cm = dse.luteq(*meas)
        sh = [100.0 * wi * m / cm for wi, m in zip(w, meas)]
        print("%-16s %-4s | %+7.2f%% %+7.2f%% %+7.2f%% %+7.2f%% | %3.0f / %2.0f / %2.0f / %2.0f %%%s"
              % (b, batch, e[0], e[1], e[2], e[3], sh[0], sh[1], sh[2], sh[3], "" if role == "留出" else "  (" + role + ")"))
        if role == "留出":
            for k, v in zip(("LUT", "FF", "DSP", "BRAM36"), e):
                worst.setdefault(batch, {}).setdefault(k, []).append(abs(v))
    for batch, d in worst.items():
        print("  %s 留出 %d 颗,逐项最大 |误差|:%s" % (batch, len(d["LUT"]), ",".join(
            "%s %.2f%%" % (k, max(v)) for k, v in d.items())))
    print("  FF 是按档查表的(基座 + 四个 OOC 档 + MX 面积):不随缓存大小、不随加宽装载(只有 OOC 差 / 一条链的实测增量)变,")
    print("  没量过的档不出数;64×32 那颗整片比 OOC 多的约 1 万个 FF 不在模型里。BRAM 跟缓存走(soc_bram_cost),")
    print("  p32f 的 +16.8% 是 ResNet-20 floor 变体少了 14 个 tile(估算按默认缓存),现行交付那颗按 DSE 选的 64 KB 计,误差 0。")
    print()


def read_luts(rel):
    """从 report_utilization 报告取 CLB LUTs;层次报告取 (top) 行。拿不到返回 None。"""
    p = os.path.join(ROOT, rel)
    if not os.path.exists(p):
        return None
    t = io.open(p, encoding="utf-8", errors="replace").read()
    m = re.search(r"^\|\s*\S+\s*\|\s*\(top\)\s*\|\s*(\d+)\s*\|", t, re.M)
    if m:
        return int(m.group(1))
    m = re.search(r"^\|\s*CLB LUTs\*?\s*\|\s*(\d+)", t, re.M)
    return int(m.group(1)) if m else None


def main():
    try:                                               # 输出编码要先设:--help 在 parse_args 里就打印,晚了在 cp1252 的管道上会报 UnicodeEncodeError
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    except (AttributeError, ValueError):
        pass
    ap = argparse.ArgumentParser(description="硬件成本(LUT)估算误差")
    ap.add_argument("--check", action="store_true", help="与报告文件交叉核对内嵌数字")
    a = ap.parse_args()
    #   公开发行版(有 docs/NOT-IN-RELEASE.txt)不带实验数据:这一项对的是布线后的报告和 OOC 扫描结果,
    #   没有那些文件就没法对 —— 报 SKIP(退出码 2),不算通过也不算失败。内部仓库不受影响。
    if os.path.isfile(os.path.join(ROOT, "docs", "NOT-IN-RELEASE.txt")) and not os.path.isdir(os.path.join(ROOT, "formal", "board")):
        print("SKIP: the post-route reports this check compares against are experiment data and are not part of this release")
        return 2
    try:
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    except (AttributeError, ValueError):
        pass
    import dse

    if a.check:
        print("=== 2026-09 那一批:内嵌数字 vs 本地报告 ===")
        miss = diff = 0
        for name, rel, _p, _t, _i, _c, meas, _n in FULL:
            v = read_luts(rel)
            if v is None:
                miss += 1
            elif v != meas:
                diff += 1
                print("  ★对不上 %-26s 内嵌 %s 报告 %s" % (name, f"{meas:,}", f"{v:,}"))
        for k, (rel, meas, _n) in OOC.items():
            v = read_luts(rel)
            if v is None:
                miss += 1
            elif meas and v != meas:
                diff += 1
                print("  ★对不上 %-26s 内嵌 %s 报告 %s" % (k, f"{meas:,}", f"{v:,}"))
        print("  本地缺 %d 份报告(gitignore 不入库,正常),对不上 %d 处" % (miss, diff))
        print()

    #   2026-09 那一批的基座(当时 dse.CAL_SOC_BASE_LUT 的值;现在 dse 用纯 PS 平台的,见 luteq_section)。
    #   基座按平台分:CNN 板(DDR4/MIG)与 PS-DDR 板(走 PS 的 DDR 控制器)外设不同,
    #   实测反解也确实差 ~1.8K:CNN 25,350/25,386;PS-DDR 23,457/23,677。
    base, base_fp16 = BASE_2609["int8"], BASE_2609["fp16"]
    acc32, acc64 = OOC["acc_cnn_t32"][1], OOC["acc_cnn_t64"][1]
    acc32dw = OOC["acc_cnn_t32_dw"][1]
    accllm = OOC["acc_llm_t16"][1]
    ci8, dwl, cdw = OOC["convint8"][1], OOC["depthwise"][1], OOC["convdw"][1]
    misc = acc32 - ci8                      # pool + 两个 crossbar + resizer

    def decomposed(comp, tout, tin):
        if comp == "convint8":
            return base + acc32
        if comp == "convint8+depthwise":
            #   这一档的加速器整体也 OOC 实测过了 -> 直接用实测,不用"acc32 + dw 单算子"去加。
            #     加性版是 base+124,464 = 149,834(整片 -0.57%);用实测 125,291 -> 150,661(-0.02%)。
            #     加性仍然成立(0.66%),但既然有实测就用实测。
            return base + (acc32dw if acc32dw else acc32 + dwl)
        if comp == "convdw":
            return base + misc + cdw
        if comp == "convint8_t64":
            return base + acc64
        if comp == "matrix_elem":
            return base_fp16 + accllm if accllm else None
        return None

    print("=== 2026-09 那一批(CNN 走 PL DDR4 / MIG 的平台)只算 LUT:现行式子(粗式子)vs 分解模型(当时的基座)===")
    print("%-26s %5s %5s %11s %11s %9s | %11s %9s  %s"
          % ("bit", "Tout", "Tin", "现行式子", "实测", "误差", "分解模型", "误差", "说明"))
    e_old, e_new = [], []
    for name, rel, prec, tout, tin, comp, meas, note in FULL:
        est_old = dse.SOC_BASE_LUT + dse.OP_BASE_LUT[prec] + tout * tout * dse.PE_LUT[prec]
        eo = 100.0 * (est_old - meas) / meas
        e_old.append(abs(eo))
        est_new = decomposed(comp, tout, tin)
        if est_new:
            en = 100.0 * (est_new - meas) / meas
            e_new.append(abs(en))
            print("%-26s %5d %5d %11s %11s %+8.1f%% | %11s %+8.2f%%  %s"
                  % (name, tout, tin, f"{est_old:,}", f"{meas:,}", eo, f"{est_new:,}", en, note))
        else:
            print("%-26s %5d %5d %11s %11s %+8.1f%% | %11s %9s  %s"
                  % (name, tout, tin, f"{est_old:,}", f"{meas:,}", eo, "(缺 OOC)", "", note))
    print()
    print("现行式子   |误差| 平均 %.1f%%,最大 %.1f%%" % (sum(e_old) / len(e_old), max(e_old)))
    if e_new:
        print("分解模型   |误差| 平均 %.2f%%,最大 %.2f%%" % (sum(e_new) / len(e_new), max(e_new)))
    print("论文声称的 FPGA 硬件成本估算误差:4.1%–9.6%")
    print()
    print("分解:整片 = SoC 基座 + 加速器面积。基座按平台反解:")
    print("      CNN 板    %s / %s(差 %d)-> 用 %s" % (f"{116176-acc32:,}", f"{137231-acc64:,}",
          (116176-acc32)-(137231-acc64), f"{base:,}" if base else "?"))
    print("      PS-DDR 板 %s / %s(差 %d)-> 用 %s" % (f"{183252-accllm:,}", f"{183472-accllm:,}",
          (183252-accllm)-(183472-accllm), f"{base_fp16:,}" if base_fp16 else "?"))
    print("      加速器(cnn_t32)= convint8 %s + pool/互联 %s" % (f"{ci8:,}", f"{misc:,}"))
    print("★加性假设的独立检验(2026-09-23):acc_cnn_t32 %s + dw_shell %s = %s,"
          % (f"{acc32:,}", f"{dwl:,}", f"{acc32 + dwl:,}"))
    print("  而把 dw 那一档的加速器整体 OOC 实测出来是 %s —— 差 %+d(%.2f%%)。"
          % (f"{acc32dw:,}", acc32dw - (acc32 + dwl),
             100.0 * ((acc32 + dwl) - acc32dw) / acc32dw))
    print("  两个加数都没参与过任何拟合,所以这是「算子面积可以相加」的独立证据(而不是假设)。")
    print("⚠ 拟合点 = CNN from_src(t32)与 CNN t64_bigwt;其余各行都是【预测】。")
    print()
    luteq_section(dse, a.check)
    gaps_section(dse)
    fmt_lib_section(dse)
    return 0


#   ---- 成本缺口(补):MX 算子面积、DSP 随 Tout、BRAM 随缓存 ----
#   原料:fpga/ooc/op_sweep_2026-12-03.csv(入库)+ 两颗整片 post-route(的纯 PS 那批,宏集只差 ACC_MX_OP):
#     zcu102_llm_mx_pso  LUT 182,648 / DSP 607 / BRAM36 242(formal/board/data-2026-12-06/b5cnn/reports/post_route_util_llm_mx_pso.rpt)
#     zcu102_llm_pso     LUT 174,829 / DSP 542 / BRAM36 234(同目录 post_route_util_llm_pso.rpt)
#   (的 r42 那一对是 197,280 / 617 / 179 与 189,533 / 552 / 171,差 7,747 / 65 / 8。)
MX_FULL = {"with_mx": (182648, 607, 242), "without_mx": (174829, 542, 234)}
#   四颗实验档 CNN bit 的 post-route DSP(docs/DSE-逐算子标定.md §5.2.2;PL 平台、B5 之前的 RTL):(Tout, Tin) -> DSP
DSP_EXP_BITS = {(8, 16): 185, (16, 16): 341, (16, 32): 597, (32, 64): 2189}


def _sweep(tag, key):
    import csv
    path = os.path.join(ROOT, "fpga", "ooc", "op_sweep_2026-12-03.csv")
    for r in csv.DictReader(open(path, encoding="utf-8")):
        if r["tag"] == tag and r.get(key):
            return float(r[key])
    return None


def gaps_section(dse):
    print("=== 成本缺口:MX 算子面积 / DSP 随 Tout / BRAM 随缓存 ===")
    t = dse.mx_tiers(16)[0]["area"]
    d = [a - b for a, b in zip(MX_FULL["with_mx"], MX_FULL["without_mx"])]
    print("MX 算子(dse 用扫描 mx_t16i16_b0):LUT %s / DSP %d / BRAM36 %g;整片两颗 bit 相减 %s / %d / %d(LUT %+.2f%%)"
          % (f"{t['lut']:,}", t["dsp"], t["bram36"], f"{d[0]:,}", d[1], d[2], 100.0 * (t["lut"] - d[0]) / d[0]))
    print("DSP:式子(纯 PS、B5 之后)vs 2026-12-03 的扫描(convint8 + pool + 当时的基座 7)vs 实验档 bit 的 post-route(PL 平台)")
    print("  式子比后两列少 4 个:纯 PS 的基座是 4(少 3),B5c 的逐通道参数表读命令少 1 个;纯 PS 的 p32 / p64 两颗是 1,161 / 2,185,与式子相同")
    for (tout, tin) in [(8, 16), (16, 16), (16, 32), (32, 32), (32, 64)]:
        c, p = _sweep("convint8_t%di%d_b0" % (tout, tin), "dsp"), _sweep("pool_t%di%d_b0" % (tout, tout), "dsp")
        sw = int(c + p + 7) if c is not None and p is not None else None
        print("  INT8 %2d×%-2d 式子 %5d  扫描 %5s  bit %5s" % (tin, tout, dse.soc_dsp_cost_prec("int8", tout, tin),
                                                          sw, DSP_EXP_BITS.get((tout, tin), "-")))
    for tout in (8, 16, 32):
        m, e = _sweep("matrix_t%di%d_b0" % (tout, tout), "dsp"), _sweep("elem_t%di%d_b0" % (tout, tout), "dsp")
        print("  FP16 %2d×%-2d 式子 %5d  扫描 %5d" % (tout, tout, dse.soc_dsp_cost_prec("fp16", tout, tout), int(m + e + 7)))
    print("  FP16 式子 = 扫描 − 10:纯 PS 的基座少 3,B5 矩阵组读循环里删掉 7 个乘法器(交付的 16 档 bit 是 542)")
    print("BRAM36 随缓存(INT8 卷积,扫描的旋钮 = 权重、激活两块缓存同一个值):")
    for (tout, tin) in [(32, 32), (32, 64)]:
        row = ["%s %g" % (dse._kb(b), dse._ci8_bram(tout, tin, b)) for b in dse.BUF_CHOICES]
        print("  %2d×%-2d 加速器 BRAM:%s" % (tin, tout, ",".join(row)))
    print("  核对:32×32 在 256 KB = %g,整加速器 cnn_t32(OOC)= %g;64×32 在 1 MB = %g,整加速器 cnn_t64 = %g"
          % (dse._ci8_bram(32, 32, 1 << 18), dse.CAL_ACC_RES[("int8", 32, 32, ())]["bram36"],
             dse._ci8_bram(32, 64, 1 << 20), dse.CAL_ACC_RES[("int8", 32, 64, ())]["bram36"]))
    print("  ⚠ cnn_t64 的宏集是「权重 1 MB、激活默认」,扫描的旋钮两块一起变,所以 1 MB 那点扫描偏大 %g 个 tile;DSE 按扫描计价(偏保守)。"
          % (dse._ci8_bram(32, 64, 1 << 20) - dse.CAL_ACC_RES[("int8", 32, 64, ())]["bram36"]))
    print()



def fmt_lib_section(dse):
    """共享格式库(mx-all aee2292b)的阵列面积:按 Tout 线性缩放这条假设在量过的点上差多少;非阵列部分怎么来的。"""
    lib = dse.precision_registry()["engines"]["mx"].get("fmt_lib")
    if not lib:
        return
    print("=== MX 格式库面积(共享格式库 common/fmt 的乘加阵列,OOC、只算阵列;%s)===" % lib["src"])
    pts = {p["name"]: p for p in lib["points"]}
    for big, base in (("all_t8", "all_t16"), ("all_t32", "all_t16"), ("legacy_t32", "legacy_t16")):
        b, s = pts[big], pts[base]
        k = b["tout"] / 16.0
        print("  线性缩放核对 %-10s 量 %7s LUT / %6s FF / %4d DSP;由 %s × %.2g 推 %7s / %6s / %4d(LUT %+.2f%%)"
              % (big, f"{b['lut']:,}", f"{b['ff']:,}", b["dsp"], base, k, f"{int(round(s['lut'] * k)):,}",
                 f"{int(round(s['ff'] * k)):,}", int(round(s["dsp"] * k)), 100.0 * (s["lut"] * k - b["lut"]) / b["lut"]))
    na = lib["non_array"]
    t = dse.mx_tiers(16)[0]["area"]
    print("  非阵列部分 %s LUT / %s FF / %d DSP / %d BRAM36 = 现有 GEMM/MX(%s / %s / %d / %d)减 mx_dot64 和 mx_to_fp16(%s)"
          % (f"{na['lut']:,}", f"{na['ff']:,}", na["dsp"], na["bram36"], f"{t['lut']:,}", f"{t['ff']:,}", t["dsp"], t["bram36"], na["src"]))
    a = dse.mx_lib_area(["mxint8", "mxfp4"], 16)
    print("  同样两种格式(MXINT8 + MXFP4)、Tout 16:格式库方案 %s LUT / %d DSP,现有 GEMM/MX %s LUT / %d DSP —— 格式库是 Tout 列 × 32 的阵列"
          "(一拍出 Tout 个输出),GEMM/MX 是一条 64 路点积;两者不是同一个结构,所以不拿一个去核对另一个。"
          % (f"{a['lut']:,}", a["dsp"], f"{t['lut']:,}", t["dsp"]))
    print()


if __name__ == "__main__":
    sys.exit(main())
