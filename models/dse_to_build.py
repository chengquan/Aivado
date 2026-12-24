#!/usr/bin/env python3
"""dse_to_build.py —— DSE 的选择 → 构建配置(构建脚本 recipe + Verilog 宏)→ 生成整套 SoC 工程。

把 dse.py 选出的 (精度, Tout, Tin) 映射到仓库里板验过的构建脚本和它的宏集,所以照生成的工程建出来的 bit 就是
上板验过的那一颗(DSE 的推荐和部署清单不是同一颗时,scripts/check_recipe_vs_deploy.py 会列出来并要求写明理由)。
`python aivado.py generate` 调的就是这里。用法:
  python dse_to_build.py models/nets/<model>.json                    # 看 DSE 选的配置和对应的构建脚本
  python dse_to_build.py models/nets/<model>.json --generate <dest>  # 生成整套工程
"""
import os, sys, os, json
try:                                    # Windows 控制台默认 cp1252,中文 print 会崩 → 强制 UTF-8
    sys.stdout.reconfigure(encoding="utf-8")
    sys.stderr.reconfigure(encoding="utf-8")
except Exception:
    pass
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import dse
T = dse.T                               # 中英输出(dse 已经把 scripts/aivado_i18n 接上了)


#   读规格时出错给一两行说明,不抛 traceback。
def _load_spec(path, what=None):
    #   同一份:路径不在 / 给了目录 / 空文件 / JSON 坏了 / 带 BOM / UTF-16 都在 dse._load_spec(scripts/aivado_io.py)里处理;
    #   models/nets/ 里的裸名也认。最外层的类型不在这里查(层表检查的 S1 说得更具体)。
    return dse._load_spec(dse.resolve_net_arg(path), what or T("层表", "layer table"), expect=None)


def check_model_for_generate(model, what):
    """generate 之前的把关:和 `dse` 同一套层表检查(空层表、负尺寸、没建过模的层、混着 CNN 和 transformer 的层表都拒绝)。
    返回 True = 可以生成;False 时原因已经印到 stderr。"""
    import check_config
    if not check_config.report(check_config.check_net(model), what):
        return False
    check_config.report_warnings(check_config.check_net_warnings(model), what)
    unmod = sorted({L.get("type", "?") for L in model["layers"]
                    if dse._normalize_layer_type(L)[1] not in dse._MODELED_TYPES})
    if unmod:
        sys.stderr.write(T("★%s 里有算子库没有的层类型:%s。DSE 没法给它们选硬件,生成的 SoC 里也不会有对应的算子,所以不生成。\n"
                           "  可用的类型:%s\n",
                           "★%s contains layer types the operator library does not have: %s. The DSE cannot pick hardware "
                           "for them and the generated SoC would not contain an operator for them, so nothing is generated.\n"
                           "  available types: %s\n") % (what, ", ".join(unmod), ", ".join(dse._MODELED_TYPES)))
        return False
    if not dse.weights_fit_zcu102(model):
        wt, _ = dse.weight_bytes_lower(model)
        sys.stderr.write(T("★注意:这个模型的权重(下界 %s MiB)放不进这套 SoC 的权重窗口(%d MiB)。工程照样生成(RTL 与模型大小无关),"
                           "但它在 ZCU102 上跑不了这个模型;细节见 `python aivado.py dse` 报告的末尾。\n",
                           "★note: the weights of this model (lower bound %s MiB) do not fit the weight window of this SoC (%d MiB). "
                           "The project is still generated (the RTL does not depend on the model size), but it cannot run this "
                           "model on the ZCU102; see the end of the `python aivado.py dse` report.\n")
                         % ("{:,.0f}".format(wt / 1048576.0), dse.WT_WINDOW_BYTES // 1048576))
    return True


EXPORT_TOUT_TIERS = (8, 16, 32)      # 导出器(gui/export_project.py --tout-tier)有 RTL 档位的阵列 Tout


class FixedHwError(Exception):
    """用户钉的硬件导不出来(str(e) 是给用户看的话)。"""


def pick(model, fixed=None):
    """跑 DSE(带 ZCU102 预算)选统一硬件 Tout + 精度。
    fixed:用户钉的硬件({"Tout": 16, "Tin": 16} 这种,dse.parse_fixed_hw 的结果)。钉了 Tout 就只看那一档,
    而且不按预算筛 —— 用户问的就是这套硬件,装不装得下由调用的地方去提醒;没钉的那一维照旧在预算内选最快的。"""
    fx = fixed or {}
    per_layer = dse.explore(model, fixed_hw=fixed)
    prec = dse.model_precision(model)
    touts = [fx["Tout"]] if "Tout" in fx else dse.tout_tiers(model)[0]   # 档位按板子预算自动枚举(dse.tout_tiers),不写死 8/16/32
    if "Tin" in fx and not dse.tin_tunable(model) and "Tout" in fx and fx["Tin"] != fx["Tout"]:
        raise FixedHwError(T("这个模型的算子(transformer 一族)没有 base_Tin 这个旋钮,阵列只能是 Tin = Tout;收到 Tout=%d Tin=%d",
                             "the operators of this model (transformer family) have no base_Tin knob, the array must have Tin = Tout; "
                             "got Tout=%d Tin=%d") % (fx["Tout"], fx["Tin"]))
    best = None
    for tout in touts:
        tins = dse.tin_choices_for(model, tout)        # 没 base_Tin 旋钮的只许 Tin=Tout
        if "Tin" in fx:
            tins = [fx["Tin"]] if (dse.tin_tunable(model) or fx["Tin"] == tout) else []
        for tin in tins:
            if not (tout <= tin <= 2 * tout): continue
            #   Tin 也要过预算:Tin=64 的阵列实测比 Tin=32 贵 21K LUT(137,231 vs 116,176)。
            #     只按 Tout 过滤等于默认宽阵列不花钱。钉了 Tout 时不筛(见上)。
            if "Tout" not in fx and not dse.fits_zcu102(model, tout, tin): continue
            tot = sum(min(dse.layer_cost(pl["layer"], tout, tin, fx.get("buf", dse.BUF_CHOICES[-1]), fx.get("DRAM_DW", 256), r[1])["latency"]
                          for r in dse.reuse_options(pl["layer"], None)) for pl in per_layer)
            if best is None or tot < best[0]: best = (tot, tout, tin)
    if best is None:
        raise FixedHwError(T("钉的硬件 %s 在预算内没有可用的阵列(Tin 要满足 Tout <= Tin <= 2·Tout,而且装得下)。把 Tout 也钉上,或换一个 Tin",
                             "no usable array within the budget for the pinned hardware %s (Tin must satisfy Tout <= Tin <= 2*Tout and fit). "
                             "Pin Tout as well, or pick another Tin") % fx)
    _, tout, tin = best
    return prec, tout, tin

# ---- DISABLE_* 由 keys 推导,别手写 ----------------------------------------
#   从 keys 推导:顶层里可门控、而这个模型用不到的算子一律关掉。手写一张表会在加新算子时漏补,
#     多带的算子会吃时序(多一个 depthwise 让 64×32 + 1 MB 那档的 WNS 从 +0.003 掉到 −1.385 ns);
#     推导出来的,新算子只要有 DISABLE 守卫就自动关。
#
#   GUARDABLE = 各扁平顶层里【真有 `ifndef DISABLE_<KEY>` 守卫】的算子(与 RTL 对账,别凭记忆):
#     aivado_acc_flat_pc.v  (CNN 线) : conv / elem / matrix / depthwise
#     aivado_acc_flat_fuse.v(CNN+融合): conv / elem / matrix
#     aivado_acc_flat.v     (LLM 线) : conv / convint8
#   convint8 与 pool 在 CNN 顶层【没有守卫】(CNN 恒需),所以不在推导范围内。
#   哪个顶层带哪些 DISABLE 守卫,扫 RTL 得出,不写表:守卫是 gen_acc_top --disable-guards 生成的,会随生成命令变。
TOP_OF_FAMILY = {          # 各构建族用的扁平顶层(构建配方事实,见对应 build_*.tcl 的白名单)
    "CNN":         "aivado_acc_flat_pc.v",
    "CNN_FUSE":    "aivado_acc_flat_fuse.v",
    "Transformer": "aivado_acc_flat.v",
}

def disable_defines(family, keys):
    """顶层里可门控、但本模型 keys 用不到的算子 -> DISABLE_<KEY>。守卫清单从 RTL 扫出。"""
    _here = os.path.dirname(os.path.abspath(__file__))
    _top  = os.path.join(_here, "..", "src", "operator", "top", TOP_OF_FAMILY[family])
    sys.path.insert(0, os.path.join(_here, "..", "src", "operator", "top"))
    from gen_acc_top import guardable_keys
    return ["DISABLE_%s" % k.upper() for k in guardable_keys(_top) if k not in keys]

# ---- 选定的格式 → 构建宏(docs/B6-逐算子精度-设计.md §3.4)-------------------------
#   规则:每个能裁的角色(gui/ops_builtin.json 的 fmt_params)看选定的格式:都在交付的选择(formats 的 default)之内
#     → 什么都不写(交付 bit 的宏集一个字不变);超出时写 <macro>=16'hXXXX,掩码 = 交付的 ∪ 选定的(交付的格式留着,
#     旧固件在新 bit 上照样能跑,也和上过板的那颗同一个掩码:MX 档加 NVFP4 = 0x3080,build_llm_mx_nv_pso.tcl)。
#     选的格式超出 RTL 的全集 → 报错退出。
def dse_precision_assign(model, fixed=None):
    """weight_format = "dse":DSE 的精度搜索(dse.unified_best,按层表 precision 段的类别和实测精度、容许损失)选的方案
    → {类别: 格式配方名}(例 GPT-2 {"qkv": "mxint8", …, "head": "fp16"});层表没有 precision 段、或只能不换格式时返回 None。
    固件生成器(gen_llm_firmware)按它决定每类层走 MX 还是 FP16 GEMM、权重包按它打;这里按它定 bit 的 MX 格式集合。"""
    import contextlib
    import io as _io
    with contextlib.redirect_stdout(_io.StringIO()):
        ub = dse.unified_best(model, [{"layer": l} for l in model["layers"]], fixed or {})
    if ub is None or not ub.get("cand") or not ub["cand"].get("assign"):
        return None
    return dict(ub["cand"]["assign"])


def weight_format_names(model, fixed=None):
    """层表 weight_format → 配方名列表。"dse" = 用 DSE 精度搜索选的方案里出现的那些格式(dse_precision_assign)。"""
    wf = model.get("weight_format") or []
    if isinstance(wf, str) and wf.lower() == "dse":
        a = dse_precision_assign(model, fixed) or {}
        return sorted(set(a.values()))
    return [str(x).lower() for x in ([wf] if isinstance(wf, str) else wf)]


def mx_weight_formats(model):
    """层表 weight_format(一个配方名,或一组,或 "dse")里要 GEMM 的 MX 档执行的那些 → 它们的权重格式名(acc_fmt.vh)。
    配方按 models/precision_formats.json 的四个角色对 mx 的格式全集(dse.recipe_fits);对不上的(FP16、INT8 …)不算。"""
    reg = dse.precision_registry()["formats"]
    mx_full = dse.unit_formats()["mx"]["mx"]
    names = weight_format_names(model)
    return [reg[r]["wt"] for r in names if r in reg and dse.recipe_fits(reg[r], mx_full)]


def fmt_defines(fmt_sel):
    """fmt_sel = {单位: {CSR 算子: {角色: [格式名]}}} → 宏列表 ["MX_WT_FMT_SET=16'h3080", ...]。"""
    sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "mx"))
    from mx_formats import fmt_set_mask, WT_SCALE
    lib = json.load(open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "gui", "ops_builtin.json"),
                         encoding="utf-8"))
    out = []
    for unit, ops in sorted(fmt_sel.items()):
        for op, roles in sorted(ops.items()):
            fm = lib[unit]["formats"][op]
            for role, sel in sorted(roles.items()):
                bad = sorted(set(sel) - set(fm[role]))
                if bad:
                    raise ValueError(T("%s 的 %s 选了 RTL 编不进去的格式 %s(全集 %s)", "%s %s: %s cannot be built into the RTL (full set %s)")
                                     % (op, role, ", ".join(bad), ", ".join(fm[role])))
                dflt = fm.get("default", {}).get(role, fm[role])
                if set(sel) <= set(dflt):
                    continue
                macro = lib[unit]["fmt_params"][op][role]["macro"]
                if role == "wt_scale":   # 权重缩放的掩码按 WT_SCALE 编码、8 位(INT8 卷积的 CONV_WT_SCALE_SET)
                    out.append("%s=8'h%02X" % (macro, sum(1 << WT_SCALE[n] for n in set(dflt) | set(sel))))
                else:
                    out.append("%s=16'h%04X" % (macro, fmt_set_mask(list(dflt) + list(sel))))
    return out


#   MX 档的格式掩码 → 纯 PS 平台的构建脚本(宏集 = build_llm_mx_pso.tcl + 这个掩码)。只有交付的掩码(不写宏)和下面这几种有现成脚本;
#     DSE 选出别的组合(例如 NVFP4 和 MXFP6 一起要)时报错,说清要照哪一个脚本加一份 —— 不悄悄退回交付那颗(那颗编不进选的格式)。
MX_MASK_RECIPE = {
    "16'h3080": "fpga/zcu102_psddr/build_llm_mx_nv_pso.tcl",   # + NVFP4(B6-2)
    "16'h1880": "fpga/zcu102_psddr/build_llm_mx_f6_pso.tcl",   # + MXFP6 E2M3(B6-3)
}


#   GPT-2 / Gemma(gelu_new 表那颗)、DeiT / ViT(GELU 多项式那颗)各自的 MX 档 bit(2026-12-09,改进清单第 28 条):
#     宏集 = 那一族交付 bit 的宏集 + MX 那几个(ACC_MX_OP、MX_ROWS、MX_RD_DW、ACC_MX_RD512),掩码是交付的(MXINT8 | MXFP4)。
MX_FAMILY_RECIPE = {
    "gpt2": "fpga/zcu102_psddr/build_gpt2_mx_pso.tcl",
    "deit": "fpga/zcu102_psddr/build_deit_mx_pso.tcl",
}
#   同两族、MX 读口 256 位(DSE 钉了平台 256 位时选的那一档;不交付,DSE 排序实验的研究 bit,
#     docs/rtl-cleanup/2026-12-10-dse-validation.md §8):宏集 = 上面那份去掉 MX_RD_DW=512 / ACC_MX_RD512。
#     以前宏集没有 512 时 recipe 照样指 512 那份,宏集和入口对不上;LLM 族(Qwen)读口 256 的入口 12-08 起已经没有,照旧指交付那份。
MX_FAMILY_RECIPE_RD256 = {
    "gpt2": "fpga/zcu102_psddr/build_gpt2_mx256_pso.tcl",
    "deit": "fpga/zcu102_psddr/build_deit_mx256_pso.tcl",
}


#   FP16 GEMM 一拍两行(ACC_GEMM_WT_RD512 + GEMM_HP23,2026-12-09 定稿起缺省可选)时的入口脚本:那一族的宏集 + ACC_GEMM_WT_RD512。
#     DeiT / ViT 的 DSE 不选它(只快 0 ~ 2%,过不了 min_gain),没有入口;真选到时 recipe 是 GEMM_RD512_NO_ENTRY 那句话
#     (不是路径),check_recipe_vs_deploy 会红。
GEMM_RD512_RECIPE = {
    "gpt2": "fpga/zcu102_psddr/build_gpt2_rd512_pso.tcl",
    "llm": "fpga/zcu102_psddr/build_llm_rd512_pso.tcl",
}
GEMM_RD512_NO_ENTRY = "(没有入口:DeiT / ViT 的 FP16 GEMM 512 没建过 bit)"


def mx_recipe(defines, family="llm"):
    """宏集里 MX_WT_FMT_SET 的值 → 构建脚本;没有这个宏 = 交付的 build_llm_mx_pso.tcl(family = gpt2 / deit 时是那一族的 MX bit)。"""
    masks = [d.split("=", 1)[1] for d in defines if d.startswith("MX_WT_FMT_SET=")]
    if masks and family != "llm":
        raise ValueError(T("%s 族的 MX bit 只有交付掩码(MXINT8 | MXFP4)那一份构建脚本,DSE 选的格式要掩码 %s。"
                           "照 %s 加宏 MX_WT_FMT_SET 另写一份,再登记进 models/dse_to_build.py",
                           "the %s family MX bit has a build script only for the delivered mask (MXINT8 | MXFP4); the chosen "
                           "formats need mask %s. Copy %s, add the MX_WT_FMT_SET macro and register it in models/dse_to_build.py")
                         % (family, masks[0], MX_FAMILY_RECIPE[family]))
    if not masks:
        if "MX_RD_DW=512" not in defines and family in MX_FAMILY_RECIPE_RD256:
            return MX_FAMILY_RECIPE_RD256[family]
        return MX_FAMILY_RECIPE.get(family, "fpga/zcu102_psddr/build_llm_mx_pso.tcl")
    if masks[0] not in MX_MASK_RECIPE:
        raise ValueError(T("MX 档的格式掩码 %s 没有现成的构建脚本(有:%s)。照 fpga/zcu102_psddr/build_llm_mx_nv_pso.tcl 复制一份、"
                           "只改最后一个宏和 CFG / TAG,再登记进 models/dse_to_build.py 的 MX_MASK_RECIPE",
                           "the MX tier format mask %s has no build script yet (there are: %s). Copy "
                           "fpga/zcu102_psddr/build_llm_mx_nv_pso.tcl, change only the last macro and CFG / TAG, and register it in "
                           "MX_MASK_RECIPE of models/dse_to_build.py") % (masks[0], ", ".join(sorted(MX_MASK_RECIPE))))
    return MX_MASK_RECIPE[masks[0]]


# ---- INT8 卷积的片上缓存:用 DSE 选的那一档 ------------------------------------
#   RTL 不定义宏时,INT8 卷积算子(conv_shell.v / convdw_shell.v)的权重缓存按 Tout 取 2^20 / 2^21 / 2^22 位
#     (Tout ≤ 16 / 32 / 更大),激活缓存 2^20 位(128 KB);WT_BUF_LOG2_OVR / CI8_DAT_BUF_L2B 两个宏改它们。
#  导出的宏用 DSE 选的缓存档(pick_buffer),和 RTL 缺省一样时不写;DSE 的卷积式按板上两档缓存的逐层计数器标定
#     (docs/DSE-逐算子标定.md §5.4.12),缓存档的估计才可信。
def ci8_default_wt_log2(tout):
    """不定义 WT_BUF_LOG2_OVR 时 INT8 卷积权重缓存的位数 log2(conv_shell.v 的 WT_BUF_LOG2BITS 缺省值)。"""
    return 20 if tout <= 16 else 21 if tout <= 32 else 22


CI8_DEFAULT_DAT_LOG2 = 20        # 不定义 CI8_DAT_BUF_L2B 时 INT8 卷积激活缓存的位数 log2(128 KB)


def _log2_bits(nbytes):
    lg = (int(nbytes) * 8).bit_length() - 1
    if (1 << lg) != int(nbytes) * 8:
        raise FixedHwError(T("缓存 %d 字节不是 2 的幂,RTL 的缓存只能按 2 的幂位数配", "buffer %d bytes is not a power of two; the RTL "
                             "buffers are sized in powers of two bits") % nbytes)
    return lg


def largest_group(model, tout, tin, wt_bits=8):
    """层表里最大的「一组输出通道的权重」(ky·kx·cin_pad·Tout 个权重,按权重位宽 wt_bits 打包成字节;INT4 是一半,
    和 gen_firmware.split_of 的 `hw["wt_dw"] // 8` 一样)和那一层的名字。生成的固件要求一次调用的权重严格小于缓存,
    所以缓存至少要比它大,否则那一层在硬件上跑不了(DSE 的延迟式那时仍按一批一组估,见 Dse.lean 的 dse_batch_group_overflow)。"""
    big, who = 0, None
    for L in model.get("layers", []):
        lay, typ, _r = dse._normalize_layer_type(L)
        if typ not in ("conv", "fc"):
            continue
        im2col = bool(lay.get("im2col"))
        cin = lay.get("cin", 0) * ((lay.get("ky", 1) * lay.get("kx", 1)) if im2col else 1)
        k2 = 1 if (typ == "fc" or im2col) else lay.get("ky", 3) * lay.get("kx", 3)
        per_cog = k2 * dse.ceil_div(cin, tin) * tin * tout * wt_bits // 8
        if per_cog > big:
            big, who = per_cog, L.get("name", "?")
    return big, who


def pick_buffer(model, tout, tin, fixed=None, wt_bits=8):
    """DSE 给这个阵列选的 INT8 卷积权重缓存(字节)。规则和 `dse.unified_best` 同一条:层表走一遍的拍数最小,一样时取 C_LUTeq 小的,
    只在预算内的档里选;用户钉了 buf 就用钉的,钉了 Tout 就不按预算筛(和 unified_best 一样)。
    装不下最大一组权重的档跳过(unified_best 不查这一条;交付的 12 张层表上它选的都装得下)。"""
    import contextlib
    import io as _io
    fx = fixed or {}
    if "buf" in fx:
        return int(fx["buf"])
    big, _who = largest_group(model, tout, tin, wt_bits)
    with contextlib.redirect_stdout(_io.StringIO()):
        ub = dse.unified_best(model, [{"layer": l} for l in model["layers"]], fx)
    if ub is None:
        return dse.BUF_CHOICES[-1]
    if (ub["tout"], ub["tin"]) == (tout, tin) and ub.get("buf") and ub["buf"] > big:
        return int(ub["buf"])
    recs = [r for r in ub["recs"] if (r["tout"], r["tin"]) == (tout, tin) and r["buf"] > big
            and ("Tout" in fx or r["budget"]["ok"]) and dse.rd_key(r.get("rd")) == dse.rd_key(ub.get("rd"))]
    if not recs:
        return dse.BUF_CHOICES[-1]
    best = min(recs, key=lambda r: (r["obj"]["value"], r["luteq"] if r["luteq"] is not None else float("inf")))
    return int(best["buf"])


def pick_mx_tier(model, tout, fixed=None):
    """DSE 给 MX 算子选的 (阵列行数 MX_ROWS, 读口位宽 MX_RD_DW)。规则和 `dse.unified_best` 同一条
    (按层表的目标函数,一样快时取 C_LUTeq 小的;只在标定过面积的档里选)。这一套硬件没用 MX、或 DSE 选的阵列不是 tout 时返回 (1, 256)。"""
    import contextlib
    import io as _io
    with contextlib.redirect_stdout(_io.StringIO()):
        ub = dse.unified_best(model, [{"layer": l} for l in model["layers"]], fixed or {})
    if ub is None or ub["tout"] != tout or ub.get("mx_tier") is None:
        return 1, 256
    return int(ub["mx_tier"].get("rows") or 1), int(ub["mx_tier"].get("rd_dw") or 256)


def pick_rd(model, tout, fixed=None, mx=None, tin=None):
    """DSE 选的平台读通路和各算子装载宽度(dse.rd_options 的一项)。DSE 选的阵列不是 tout 时返回今天的 256 位平台。
    tin:build_config 定的阵列 Tin(pick 按 256 位平台选阵列,unified_best 连读通路一起选,两边的 Tin 可能不同:
      2026-12-09 两条宽装载缺省可选以后 ResNet-20 就是这样,unified_best 取 64×32 + 卷积 512(比 32×32 + 卷积 512 快 0.1%),
      pick 仍是 32×32)。不同时在 (tout, tin) 那一档的记录里按同一条规矩(min_gain)重选,读通路才和建出来的阵列配套。
    mx=False:这颗 bit 不带 MX(规格里没写 MX 权重),而 DSE 的最好方案用了 MX(例 Qwen FP16 的规格,DSE 选 MX 8 行 + 读口 512):
      那个 512 是给 MX 读口的,不能照搬;在同一阵列、不用 MX 的方案里按同一条规矩(min_gain)重选。"""
    import contextlib
    import io as _io
    fx = fixed or {}
    with contextlib.redirect_stdout(_io.StringIO()):
        ub = dse.unified_best(model, [{"layer": l} for l in model["layers"]], fx)
    if ub is None or ub["tout"] != tout:
        return dict(dse.RD_DEFAULT)
    tin = ub["tin"] if tin is None else tin
    if (mx is False and ub.get("mx_tier") is not None) or tin != ub["tin"]:
        rs = [r for r in ub["recs"] if r["selectable"] and (r["tout"], r["tin"]) == (tout, tin)
              and (r["tier"] is None if mx is False else True)]
        mg = 0.0 if "rd" in fx else float(dse.platform_registry()["min_gain"]["value"])
        best = dse._rd_pick(rs, mg)          # 和 unified_best 同一条取法(最窄的够用的那一档)
        return dict((best or {}).get("rd") or dse.RD_DEFAULT)
    return dict(ub.get("rd") or dse.RD_DEFAULT)


def rd_defines(rd, mx_rd_dw=256, tout=16, gemm=False):
    """读通路 → 宏。平台 256 位、装载原生(今天)一个都不写,导出的宏集和交付 bit 的入口脚本逐字一致。
    各算子装载加宽了就写 <OP>_WT_RD_DW=<位数>(GEMM 只在超过原生 16·Tout 位时写)。平台 512 再写平台宏,按接法取名
    (models/platform_rd.json):只有 MX 读口用 512 → 交付的 MX_RD_DW=512 + ACC_MX_RD512(build_llm_mx_pso.tcl 同名);
    GEMM 模型只加宽平台 → ACC_WT_HP3(板上 HP3 那颗);用到加宽装载 → 平台通用的 ACC_RD512。
    tout = GEMM 的阵列档(决定原生位宽),gemm = 这是 GEMM / LLM 那一路的 bit。"""
    reg = dse.platform_registry()
    bits, _gw, cw = dse.rd_key(rd, tout)
    gw = dse.gemm_wt_bits(rd, tout)
    d = []
    if mx_rd_dw != 256:
        d.append(f"MX_RD_DW={mx_rd_dw}")
    others = []
    if gemm and gw > dse.gemm_native_bits(tout):
        others.append(("gemm_wt", gw))
    if not gemm and cw != 256:
        others.append(("conv_wt", cw))
    gemm_wide = any(op == "gemm_wt" for op, _w in others)
    if bits > 256:
        if mx_rd_dw != 256 and not others:
            d += list(reg["platform"]["mx_alias"]["macros_512"])
        elif gemm and not others:
            d += list(reg["platform"]["hp3_alias"]["macros_512"])
        elif gemm_wide:
            #   GEMM 加宽装载:ACC_GEMM_WT_RD512 一个宏(RTL 从它推出平台的 ACC_RD512 和两行的 GEMM_WT_RD_DW);MX 读口也 512 时两家共用平台读口
            if mx_rd_dw != 256:
                d += list(reg["platform"]["mx_alias"]["macros_512"])
            d += list(reg["intake"]["gemm_wt"]["macros_512"])
        elif any(op == "conv_wt" for op, _w in others) and reg["intake"]["conv_wt"].get("macros_512"):
            #   卷积 512 装载:ACC_CONV_WT_RD512 一个宏(acc_rd512.vh 从它推出 ACC_RD512 和 CONV_WT_RD_DW = 512;
            #     和构建入口 build_cnn_pso_*rd512.tcl 同一写法,recipe 的宏集才对得上)
            d += list(reg["intake"]["conv_wt"]["macros_512"])
        else:
            d += list(reg["platform"]["macros_512"])
    for op, w in others:
        if op == "gemm_wt" and bits > 256:
            continue        # 已经由 ACC_GEMM_WT_RD512 表达
        if op == "conv_wt" and bits > 256 and reg["intake"]["conv_wt"].get("macros_512"):
            continue        # 已经由 ACC_CONV_WT_RD512 表达
        d.append("%s=%d" % (reg["intake"][op]["macro"], w))
    return d


def pick_mx_rows(model, tout, fixed=None):
    """pick_mx_tier 的行数那一半(老的调用方用)。"""
    return pick_mx_tier(model, tout, fixed)[0]


MX_KMAX_DEFAULT = 8192    # mx_shell 的 KMAX 缺省(交付的选择;激活缓存每行 8192 个 int8)
MX_KMAX_LIMIT = 32768     # RTL 允许的最大值(mx_shell 的 KMAX_LOG2 <= 15)


def pick_mx_kmax(model):
    """MX 激活缓存要多大(mx_shell 的 KMAX):层表里最长的一行(proj 的 cin)向上取 2 的幂,不小于缺省 8192
    (再小也省不了 BRAM:缓存宽 512 位,深度 128 以下仍占同样多的块)。超过 32768 时 MX 装不下这个模型,报错。"""
    kmax_need = max([int(l.get("cin") or 0) for l in model["layers"] if l.get("type") == "proj"] or [0])
    k = MX_KMAX_DEFAULT
    while k < kmax_need:
        k *= 2
    if k > MX_KMAX_LIMIT:
        raise ValueError("MX 算子一行最长 %d 个权重(mx_shell 的 KMAX 上限),层表里有 cin = %d 的投影" % (MX_KMAX_LIMIT, kmax_need))
    return k


def buffer_defines(model, tout, tin, wt_buf, wt_bits=8):
    """DSE 选的缓存 → 宏(和 RTL 缺省一样时不写,导出的宏集和交付 bit 的入口脚本逐字一致)。
    钉的缓存装不下最大一组权重时报错、不导出(那一层在硬件上跑不了)。"""
    big, who = largest_group(model, tout, tin, wt_bits)
    if big >= wt_buf:
        raise FixedHwError(T("权重缓存 %s 装不下层 %s 的一组输出通道(%s 字节;生成的固件要求一次调用的权重严格小于缓存),"
                             "这一层在硬件上跑不了;换大一档缓存",
                             "the %s weight buffer cannot hold one output-channel group of layer %s (%s bytes; the generated "
                             "firmware needs one call's weights strictly below the buffer), so that layer cannot run on the "
                             "hardware -- pick a larger buffer")
                           % (dse._kb(wt_buf), who, "{:,}".format(big)))
    d = []
    wt_lg = _log2_bits(wt_buf)
    if wt_lg != ci8_default_wt_log2(tout):
        d.append(f"WT_BUF_LOG2_OVR={wt_lg}")
    dat_lg = _log2_bits(dse.CONV_DAT_BUF_BYTES)          # DSE 的激活缓存(现在不搜,固定 128 KB = RTL 缺省)
    if dat_lg != CI8_DEFAULT_DAT_LOG2:
        d.append(f"CI8_DAT_BUF_L2B={dat_lg}")
    return d


#   交付过的 INT8 构建入口脚本,按 (Tin ≠ Tout, 权重缓存位数 log2) 找;DSE 选的缓存没有现成脚本时 recipe 指同阵列的那一个,
#     另给 recipe_note 说明差哪个宏(导出的工程用的是 DSE 的宏,不受影响)。
CNN_RECIPES = {
    (True, 23): "fpga/zcu102_psddr/build_cnn_pso_p64.tcl",        # 64×32 + 1 MB(VGG-16 / ResNet-50 交付)
    (True, 22): "fpga/zcu102_psddr/build_cnn_pso_p64b512.tcl",    # 64×32 + 512 KB(板上对照,不交付)
    (False, 22): "fpga/zcu102_psddr/build_cnn_pso_p32b512.tcl",   # 32×32 + 512 KB(板上对照:VGG-16 比 256 KB 快 6.0%)
    (False, 21): "fpga/zcu102_psddr/build_cnn_pso_p32.tcl",       # 32×32 + 256 KB(RTL 缺省)
    #   32×32 + 64 KB 不登记:板上那颗 build_cnn_pso_p32fb64.tcl 是 ResNet-20 的 floor 变体(多 POOL_AVG_FLOOR、不带三个
    #     per-channel 修复),别的网不能照它建;落到上面的 p32 脚本 + recipe_note(WT_BUF_LOG2_OVR=19)才对。
}
#   DSE 给卷积选了 INT4 权重(配方 int4w)时的入口脚本:同一套宏 + CONV_WT_FMT_SET=16'h0001(2026-12-09 起交付给 VGG-16 / ResNet-50)
CNN_RECIPES_W4 = {
    (True, 23): "fpga/zcu102_psddr/build_cnn_pso_p64w4.tcl",      # 64×32 + 1 MB + INT4 权重(vgg16 / resnet50 交付)
    (True, 22): "fpga/zcu102_psddr/build_cnn_pso_p64w4b512.tcl",  # 64×32 + 512 KB + INT4 权重(DSE 给 VGG-16 选的;对照,不交付)
    (False, 21): "fpga/zcu102_psddr/build_cnn_pso_p32w4.tcl",     # 32×32 + 256 KB + INT4 权重(vgg16_t32 / resnet50_t32 交付)
}
#   DSE 给卷积选了 512 位权重装载(平台 512 + ACC_CONV_WT_RD512,2026-12-09 定稿起缺省可选)时的入口脚本:同一套宏 + ACC_CONV_WT_RD512
#     (tcl 变量 CONV_HP23)。没登记的组合落到上面两张表的那一个 + recipe_note(说要加哪个宏)。
CNN_RECIPES_RD512 = {
    (True, 23): "fpga/zcu102_psddr/build_cnn_pso_p64rd512.tcl",     # 64×32 + 1 MB + INT8 + 卷积 512(vgg16_rd512 / resnet50_rd512,INT8 下 DSE 的选择)
}
CNN_RECIPES_W4_RD512 = {
    (True, 23): "fpga/zcu102_psddr/build_cnn_pso_p64w4rd512.tcl",       # 64×32 + 1 MB + INT4 + 卷积 512(resnet50 / vgg16 交付)
    (True, 22): "fpga/zcu102_psddr/build_cnn_pso_p64w4b512rd512.tcl",   # 64×32 + 512 KB + INT4 + 卷积 512(DSE 给 VGG-16 选的;不在必建清单)
}


#   INT8 卷积的权重格式(gui/ops_builtin.json 的 convint8 fmt_params.wt,宏 CONV_WT_FMT_SET):RTL 一颗 bit 只编进一种
#     (conv_top 里 INT8 档的 WT_FMT_SET 既不是 INT8 也不是 INT4 时展开失败,没有运行期切换),所以不像 MX 那样写「交付的 ∪ 选定的」,
#     只写选定的那一种;选 INT8(交付缺省)时不写。
CONV_WT_FMT_MASK = {"int4w": "16'h0001"}


def pick_conv_wt_fmt(model, fixed=None):
    """DSE 给 INT8 卷积 / 全连接层选的权重格式(配方名:"int8" / "int4w")。层表 weight_format 写了就用写的(清单对照用,
    例如 INT8 的对照清单钉 "int8");没写时取 dse.unified_best 的精度方案(层表 precision 段量过、容许损失内、最快的那个)。"""
    import contextlib
    import io as _io
    wf = model.get("weight_format")
    if isinstance(wf, str) and wf.lower() in ("int8", "int4w"):
        return wf.lower()
    if not model.get("precision"):
        return "int8"
    with contextlib.redirect_stdout(_io.StringIO()):
        ub = dse.unified_best(model, [{"layer": l} for l in model["layers"]], fixed or {})
    a = ((ub or {}).get("cand") or {}).get("assign") or {}
    fm = sorted(set(a.values()))
    if len(fm) > 1:
        raise FixedHwError(T("DSE 给不同的卷积层选了不同的权重格式(%s),一颗 bit 只能编进一种",
                             "the DSE picked different weight formats for different conv layers (%s); a bit holds only one")
                           % ", ".join(fm))
    return fm[0] if fm else "int8"


def pin_conv_wt_fmt(model):
    """层表钉了卷积权重格式(weight_format = "int8" / "int4w")时,精度搜索只留这一种:阵列、缓存、读口都按钉的格式选
    (INT8 的对照清单钉 "int8",它的 bit 要和 INT4 交付前那颗一样,不能让 INT4 的拍数去挑缓存)。没钉就原样返回。"""
    wf = model.get("weight_format")
    if not (isinstance(wf, str) and wf.lower() in ("int8", "int4w") and model.get("precision")):
        return model
    wf = wf.lower()
    if wf == "int8":
        return {k: v for k, v in model.items() if k != "precision"}
    pr = dict(model["precision"])
    pr["measured"] = [m for m in pr.get("measured", []) if set((m.get("formats") or {}).values()) == {wf}]
    return dict(model, precision=pr)


def build_config(model, fixed=None):
    """DSE 选的 (精度, 阵列, 读通路) → 板验过的 build recipe + 宏集(_build_config)。平台读通路比 256 窄(128 / 64)时
    DRAM_DW 跟着窄:去掉 TS_WIDE(纯 PS 板级顶层按它定 DW = 256,不带就是 128;64 另加 TS_DW64),导出 / 画布的 dram_dw 用这个位宽。"""
    model = pin_conv_wt_fmt(model)
    cfg = _build_config(model, fixed)
    pw = dse.rd_key(pick_rd(model, cfg["tout"], fixed, mx=None if "mx" in cfg["keys"] else False, tin=cfg["tin"]))[0]
    cfg["dram_dw"] = min(pw, 256)
    if pw < 256:
        cfg["defines"] = [d for d in cfg["defines"] if d != "TS_WIDE"]
        if pw == 64:
            cfg["defines"].append("TS_DW64")    # 板级顶层 DW = 64(zcu102_top_psonly.v 的 g_hp64:64 → 128 升宽后进 HP0)
    return cfg


def _build_config(model, fixed=None):
    prec, tout, tin = pick(model, fixed)
    name = model.get("name","").lower()
    if prec == "int8":   # CNN(conv/pool[/depthwise])—— 宏集对齐纯 PS 平台的两个入口脚本(32×32 / 64×32 两档,见下面 recipe)
        # 有 depthwise 层就必须带上 depthwise 算子。阵列的 Tin 是【跨通道归约】维,而 depthwise
        #   没有归约 —— 借 convint8 的 32×32 阵列只有对角 32 个乘法器在干活(浪费 97%),
        #   MobileNetV2 上实测 26.54 ms → 11.61 ms(2.29 倍)就是这一条带来的;少了它,导出的工程跑不了 17 个 depthwise 层。
        has_dw = any(l.get("depthwise") for l in model.get("layers", []))
        # 有 depthwise 层时用融合算子 convdw,它替换掉 convint8 + depthwise
        #   两个算子(不是三个并列)。依据:独立的融合算子要再复制一套 1x1 通路,
        #   OOC 实测 79,352 LUT / 1,120 DSP -> 整片 DSP 93.8% 布不下;而替换形态
        #   OOC 实测只多 1.4% LUT / +9 DSP,且时序零新增关键路径(见 docs §8.11)。
        #   -DFUSE_OFF 之类的退路不在这里:convdw 的 fuse_en=0 时与 ConvInt8 逐位相同(已验三次)。
        keys = (["convdw", "pool"] if has_dw else ["convint8", "pool"])
        #   DSE 选的 tin 一路传到宏(CI8_TIN_T{tin} / TIN_T{tin})、画布和导出器,不能用 tout 代替(那样 VGG-16 会建成 32×32)。
        #   Tin ≠ Tout 的构建脚本是 `build_cnn_pso_p64.tcl`(64×32 + 1 MB 权重缓存 + 三个 per-channel 修复;
        #     VGG-16 和 ResNet-50 交付的就是这颗)。CI8_ARR_TIN / CI8_ARR_TOUT 是矩形阵列本身。
        #   缓存:WT_BUF_LOG2_OVR(权重)/ CI8_DAT_BUF_L2B(激活)用 DSE 选的那一档(pick_buffer),和 RTL 缺省一样时不写。
        #     VGG-16 / ResNet-50 的 DSE 选 64×32 + 1 MB,宏和交付的入口脚本逐字一致。
        same_tin = (tin == tout)
        #   卷积权重格式:DSE 选了 INT4(int4w)就写 CONV_WT_FMT_SET,recipe 换成 INT4 的入口脚本(融合档没有 INT4,不在这里);
        #     先定格式再挑缓存:一组权重的字节数按 4 位 / 8 位打包算(2026-12-16 前一律按 8 位,INT4 的 128 KB 档被误拒)
        wfmt = "int8" if has_dw else pick_conv_wt_fmt(model, fixed)
        wt_bits = 4 if wfmt == "int4w" else 8
        wt_buf = pick_buffer(model, tout, tin, fixed, wt_bits)
        buf_defs = buffer_defines(model, tout, tin, wt_buf, wt_bits)
        arr_defs = ([] if same_tin else [f"CI8_ARR_TIN={tin}", f"CI8_ARR_TOUT={tout}"]) + buf_defs
        #   卷积的权重装载 / 平台读通路:DSE 选了 512 才写(今天交付的 CNN bit 都是 256,不写)
        rd_defs = rd_defines(pick_rd(model, tout, fixed, tin=tin), tout=tout)
        arr_defs += rd_defs
        conv512 = any(d.split("=", 1)[0] in ("ACC_CONV_WT_RD512", "CONV_WT_RD_DW") for d in rd_defs)
        arr_defs += [f"CONV_WT_FMT_SET={CONV_WT_FMT_MASK[wfmt]}"] if wfmt in CONV_WT_FMT_MASK else []
        recipes = CNN_RECIPES_W4 if wfmt == "int4w" else CNN_RECIPES
        recipes_rd = (CNN_RECIPES_W4_RD512 if wfmt == "int4w" else CNN_RECIPES_RD512) if conv512 else {}
        rkey = (not same_tin, _log2_bits(wt_buf))
        recipe = ("fpga/zcu102_psddr/build_cnn_pso_fuse.tcl" if has_dw
                  else recipes_rd.get(rkey) or recipes.get(rkey,
                                   ("fpga/zcu102_psddr/build_cnn_pso_p64%s.tcl" if not same_tin
                                    else "fpga/zcu102_psddr/build_cnn_pso_p32%s.tcl") % ("w4" if wfmt == "int4w" else "")))
        rd_note = (conv512 and not has_dw and rkey not in recipes_rd)
        #   recipe 那个脚本的权重缓存和 DSE 选的不一样时说一声(融合档的入口脚本是 RTL 缺省缓存)
        rec_lg = {v: k[1] for k, v in list(CNN_RECIPES.items()) + list(CNN_RECIPES_W4.items()) + list(CNN_RECIPES_RD512.items())
                  + list(CNN_RECIPES_W4_RD512.items())}.get(recipe, ci8_default_wt_log2(tout))
        extra = ({} if rec_lg == _log2_bits(wt_buf) else
                 {"recipe_note": T("recipe 那个入口脚本的权重缓存是 %s,DSE 选的是 %s:照它建要把 WT_BUF_LOG2_OVR 改成 %d"
                                   "(导出的工程已经用 DSE 的宏);固件按 %s 切批(-DWT_CACHE_BYTES=%d / hw.wt_cache_bytes)",
                                   "the recipe script's weight buffer is %s, the DSE picked %s: to build from it set WT_BUF_LOG2_OVR=%d "
                                   "(the exported project already uses the DSE macros); the firmware must cut batches at %s "
                                   "(-DWT_CACHE_BYTES=%d / hw.wt_cache_bytes)")
                                 % (dse._kb((1 << rec_lg) // 8), dse._kb(wt_buf), _log2_bits(wt_buf), dse._kb(wt_buf), wt_buf)})
        cfg = {
          "family":"CNN",
          "array":(f"{tout}x{tout}" if same_tin else f"{tin}x{tout}"),
          "tout":tout, "tin":tin, "precision":prec, "conv_wt_format":wfmt,
          # ⚠recipe 是 DSE 的【推荐】(延迟最优),不等于【当前交付】:
          #   有 depthwise -> 推荐融合版 build_cnn_fuse.tcl(MobileNetV2 10.30ms),
          #   但交付走 build_cnn_dw.tcl 的 zcu102_cnn_dw.bit(11.25ms)—— 融合默认关闭,
          #   理由是 8.6% 的收益撑不起换交付面(见 docs/archive/交接-融合算子ConvDW-2026-09-13.md)。
          #   照 recipe 建出来的 bit 是能跑且更快的,只是与 models/deploy/*.json 指的不是同一颗。
          #   CNN 的 recipe 是**纯 PS 平台**的入口脚本(和交付清单同一个平台;PL DDR4 版 recipe 以前在 fpga/zcu102_cnn/,2026-12-09 删了;
          #     当时也没有部署清单):Tin≠Tout -> fpga/zcu102_psddr/build_cnn_pso_p64.tcl,否则 fpga/zcu102_psddr/build_cnn_pso_p32.tcl,算子侧宏集与以前的 PL 版逐字相同。
          #   融合档 也指纯 PS 的入口 build_cnn_pso_fuse.tcl(宏集同以前 PL 版的 build_cnn_fuse.tcl,平铺顶层 aivado_acc_flat_fuse.v;
          #     WNS +0.078,融合版固件 MobileNetV2 pred=217、1,093,239 拍,比交付的 pdw 那颗快 8.8%)。
          #     ⚠ 这颗没有独立的 convint8 / depthwise(convdw 顶替),交付的 mbv2_vpad.bin 在上面挂死,要用 -DUSE_FUSE_OP 的固件。
          "recipe":recipe,
          "keys":keys,
          "defines":["DRAM_WIDE","TS_WIDE","CI8_NARROW_ACC",
                     f"TOUT_T{tout}",f"POOL_T{tout}",f"CI8_TIN_T{tin}",f"TIN_T{tin}",
                     ] + arr_defs + disable_defines("CNN_FUSE" if has_dw else "CNN", keys) + [
                     "SOC_100MHZ","UART_BIT_DIV=99","SPLIT_POW2_SHIFT"],
          **extra,
        }
        if rd_note:
            #   卷积 512 装载没有现成的入口脚本(例 ResNet-20 的 32×32 / 64 KB:交付的是 floor 变体 build_cnn_pso_p32fb64rd512.tcl)
            cfg["recipe_note"] = ((cfg.get("recipe_note") + ";") if cfg.get("recipe_note") else "") + T(
                "recipe 那个入口脚本是 256 位卷积装载,DSE 选了 512:照它建要加宏 ACC_CONV_WT_RD512 和 tcl 变量 CONV_HP23 = 1",
                "the recipe script has the 256-bit conv intake, the DSE picked 512: to build from it add the macro "
                "ACC_CONV_WT_RD512 and the tcl variable CONV_HP23 = 1")
        return cfg
    else:                # transformer(matrix/elem/softmax/ln)—— 对齐两颗 **_mo** 交付 bit
        #   transformer 的构建脚本都带多笔在途的三个宏(ARB_MULTI_OUTSTANDING / SPLIT_MULTI_OUTSTANDING / XBAR_INORDER_ID,
        #     LLM 那颗另加 RSZ_OUT_RD_PIPE=1):交付的 bit 都带,三个缺一个 GPT-2 在板上挂死;不带的话 DeiT 是 325 ms 而不是 305 ms
        #     (docs/from-src-fabric性能缺口-定位与修复.md)。多笔在途不在 DSE 的搜索空间里,是构建脚本的固定选择;
        #     它还小 298 LUT(models/verify_hwcost.py 的内嵌表)。
        #
        #   哪个模型烧哪一颗(与 models/deploy/*.json 对账,别凭记忆;
        #   scripts/check_recipe_vs_deploy.py 会机械核对这条映射):
        #     DeiT / ViT     -> zcu102_deit_pso.bit(带 ELEM_GELU 的硬件 GELU)
        #     Gemma-3-270M   -> 和 GPT-2 共用 GPT-2 那颗(GELU 走 elem 的 tanh 式查表)
        #     GPT-2 / Qwen   -> zcu102_llm_pso.bit(**不带** ELEM_GELU,带 RSZ_OUT_RD_PIPE=1)
        #     GPT-2 用自己的那颗:zcu102_gpt2_pso.bit = LLM 那颗 + ELEM_GELU + ELEM_GELU_NEW
        #       (elem 查 gelu_new_lut.hex;一颗 bit 只有一张表,LLM 那颗的是 SiLU,Qwen 用)。
        #   MX 权重(规格里 weight_format = mxint8 / mxfp4…,或一组,或 "dse" = DSE 精度搜索选的方案):LLM / GPT-2 / DeiT 那一族的 bit + ACC_MX_OP(窗口 4 = MX 算子)= build_llm_mx_pso.tcl;
        #     选的格式超出交付的 MXINT8 / MXFP4 时再加 MX_WT_FMT_SET(fmt_defines)。
        #     加,对应清单 qwen05b_mx.json;scripts/check_recipe_vs_deploy.py 用 qwen05b 的规格加这个字段核对。
        mx_fmts = mx_weight_formats(model)
        mx_w = bool(mx_fmts)
        #   编码器(层表没有 lm_head:DeiT / ViT)用 DeiT 那颗的宏集(GELU 多项式);带 MX 时在它上面加 MX 那几个宏(build_deit_mx_pso.tcl)。
        #     以前「用了 MX 就是 LLM 那颗」—— 那时只有 Qwen 用 MX。
        encoder = not any(L.get("name") == "lm_head" for L in model.get("layers", []))
        llm_bit = (mx_w and not encoder) or any(k in name for k in ("gpt2", "gpt-2", "qwen", "gemma"))
        gpt2_bit = any(k in name for k in ("gpt2", "gpt-2", "gemma"))
        act_gelu = not llm_bit            # 与所指 bit 的宏集一致,不是按激活函数猜
        mo = ["ARB_MULTI_OUTSTANDING", "SPLIT_MULTI_OUTSTANDING", "XBAR_INORDER_ID"]
        d = ["DRAM_WIDE","TS_WIDE",f"TOUT_T{tout}","ACC_MAXI_DW=256",
             f"MATRIX_TOUT_T{tout}",f"EL_TOUT_T{tout}",
             *disable_defines("Transformer", ["matrix", "elem"]),
             "POOL_T8","s_WT_BUF_LOG2BITS=17","MCIF_CREDIT_2X","SOC_100MHZ","UART_BIT_DIV=99",
             *mo]
        if act_gelu:
            d.append("ELEM_GELU")
        else:
            d.append("RSZ_OUT_RD_PIPE=1")
            #   GELU_PIPE7:LLM / GPT-2 交付的 bit 一直带它(混合平台的脚本靠环境变量 GELU_PIPE7=1 给,纯 PS 的入口直接写进宏集)。
            #     时序用的流水级,DSE 不建模;写在这里是为了让 recipe、导出工程和交付的 bit 宏集一致。
            d.append("GELU_PIPE7")
        if gpt2_bit:
            d += ["ELEM_GELU", "ELEM_GELU_NEW"]
        if not mx_w:
            #   GEMM 的权重装载 / 平台读通路:DSE 选了 512 才写(今天交付的 bit 都是 256,不写)
            d += rd_defines(pick_rd(model, tout, fixed, mx=False), tout=tout, gemm=True)
        if mx_w:
            d.append("ACC_MX_OP")
            d += fmt_defines({"mx": {"mx": {"wt": mx_fmts}}})
            #   MX 阵列行数:DSE 选的(缺省 1 = RTL 缺省,不写;交付的 build_llm_mx_pso.tcl 是 8)
            rows, rd_dw = pick_mx_tier(model, tout, fixed)
            if rows != 1:
                d.append(f"MX_ROWS={rows}")
            #   读口 512 位(2026-12-09 起交付):RD_DW 宏 + 整片的两条 HP 链(rd_defines;256 = RTL 缺省,不写)
            d += rd_defines(pick_rd(model, tout, fixed), rd_dw, tout=tout, gemm=True)
            #   MX 激活缓存:层表里最长的一行超过 8192(例 Qwen2.5-1.5B 的 down_proj 8960)才写,缺省不写
            kmax = pick_mx_kmax(model)
            if kmax != MX_KMAX_DEFAULT:
                d.append(f"MX_KMAX={kmax}")
        return {
          "family":"Transformer", "array":f"{tout}x{tout}",
          "tout":tout, "tin":tout, "precision":prec,
          #   LLM 这一档用 100 MHz 慢角时序全清的那份脚本(build_llm_pso.tcl;前身是混合平台的 _soc100_clean,2026-12-09 删了 —— 宏集与 _mo 相同,只差实现策略和一个 Pblock;
          #     踩坑总账 §9.60)。这里和 models/deploy/*.json 的 `bit` 要同步改,scripts/check_recipe_vs_deploy.py 会核对。
          "recipe":(mx_recipe(d, "gpt2" if gpt2_bit else "llm" if llm_bit else "deit") if mx_w
                    else GEMM_RD512_RECIPE.get("gpt2" if gpt2_bit else "llm" if llm_bit else "deit", GEMM_RD512_NO_ENTRY) if "ACC_GEMM_WT_RD512" in d
                    else "fpga/zcu102_psddr/build_gpt2_pso.tcl" if gpt2_bit
                    else "fpga/zcu102_psddr/build_llm_pso.tcl" if llm_bit
                    else "fpga/zcu102_psddr/build_deit_pso.tcl"),
          #   transformer 的 recipe 也是**纯 PS 平台**的入口(和交付清单同一颗;宏集与以前混合平台的
          #     build_*_soc100*.tcl(2026-12-09 删了)逐字相同,另含 GELU_PIPE7 —— 混合版当时靠环境变量给它,DSE 不建模,只是多出的构建侧开关)。
          "keys":(["matrix","elem","mx"] if mx_w else ["matrix","elem"]), "defines":d,
        }

# ---- GUI 画布配置(DSE→画布 桥用):把 DSE 结果变成 _load_example(keys, tout_map, dram_dw) 的入参 ----
def canvas_config(model, fixed=None):
    """DSE 结果 → GUI 画布入参。keys=算子清单(由层类型判);tout_map=每算子档;dram_dw。
    与 _load_example(op_keys, tout_map, dram_dw) 对接;与 build_config 的 keys/array 一致。"""
    cfg = build_config(model, fixed)
    #   别再 `int(cfg["array"].split("x")[0])`:Tin≠Tout 时 array 是 "64x32",
    #     那样抠出来的是 Tin 不是 Tout(阵列档位会被当成 64)。用显式字段。
    tout, tin = cfg["tout"], cfg["tin"]
    keys = cfg["keys"]
    return {"keys": keys, "tout_map": {k: tout for k in keys}, "dram_dw": int(cfg.get("dram_dw", 256)),
            "tout": tout, "tin": tin, "family": cfg["family"]}

# ---- DSE 结果 → export_project.export() 的入参(CLI 与 GUI 共用这一份)----
def export_kwargs(model, fixed=None):
    """DSE 选配置 → `export_project.export(keys, dest, **kw)` 的 kw(含 keys)。

    这套参数只在这里算:若只有 generate_project(CLI)知道这套参数,GUI 的「DSE → 画布 → 导出」
      走的是另一条路(画布节点 → 档位推断),丢了 DSE 选的 Tin 和整套构建 defines,
      于是同一个模型 GUI 导出的和 `aivado generate` 不一样(例:resnet20 Tin 16 vs 32、vgg16 16 vs 64、
      tinystories 少 TOUT_T16/ELEM_GELU/ACC_MAXI_DW/MCIF_CREDIT_2X)。所以两边都从这里取。"""
    cfg = canvas_config(model, fixed)
    keys = cfg["keys"]
    defines = list(build_config(model, fixed).get("defines", []))
    why = unbuildable_defines(defines)
    if why:
        raise FixedHwError(why)
    return {
        "keys": list(keys),
        "tout_tier": int(cfg["tout"]),
        "bus_dw": 256,
        "dram_dw": int(cfg["dram_dw"]),
        #   per-op 的 base_Tin 用 DSE 选的 tin,不是 tout(否则 Tin = 64 传不出去)
        "op_tin": ({"convint8": int(cfg["tin"])} if "convint8" in keys else {}),
        # 把确切构建 defines 传给导出器:写进 build_stage2.tcl、run_sim.sh 的加速器侧、gui_hier/。
        "defines": defines,
    }


def unbuildable_defines(defines):
    """宏集是 RTL 故意展开失败的组合 → 给用户看的说明;否则 None。
    只有一种:GEMM 权重一拍多行(GEMM_WT_RD_DW=…)而没有平台 512 的第二条读口(ACC_GEMM_WT_RD512)——
      matrix_group.v 的 g_wt2_port_missing 例化不存在的模块 GEMM_WT_RD_DW_512_needs_ACC_GEMM_WT_RD512,fail-closed。
      rd_defines 只在平台 ≤ 256 位、GEMM 装载加宽时写出这个宏;DSE 自己不会选这种组合(rd_pins_needed:要平台 512),
      只有用户同时钉了 gemm_rows ≥ 2 和 rd ≤ 256 才会到这里(2026-12-10 抽取差分 F7)。导出 / generate / 保证合同都在这里拒绝,
      不写一个建不出来的工程;DSE 的估计照看(python aivado.py dse … --fixed-hw …)。"""
    ds = list(defines or [])
    gw = [d for d in ds if d.split("=", 1)[0] == "GEMM_WT_RD_DW"]
    if gw and "ACC_GEMM_WT_RD512" not in ds:
        return T("钉的读通路导不出来:GEMM 权重一拍多行(%s)要平台 512 位的第二条读口(ACC_GEMM_WT_RD512,models/platform_rd.json 的 "
                 "intake.gemm_wt:只在 Tout 16、平台 512 有 RTL),平台 256 位时 RTL 故意展开失败(matrix_group.v 的 "
                 "GEMM_WT_RD_DW_512_needs_ACC_GEMM_WT_RD512)。改钉 rd=512,或 gemm_rows=1;只看估计用 python aivado.py dse … --fixed-hw …",
                 "the pinned read path cannot be exported: GEMM weights several rows per beat (%s) need the second read port of the "
                 "512-bit platform (ACC_GEMM_WT_RD512, intake.gemm_wt in models/platform_rd.json: RTL only at Tout 16 on the 512-bit "
                 "platform); on a 256-bit platform the RTL refuses to elaborate on purpose (GEMM_WT_RD_DW_512_needs_ACC_GEMM_WT_RD512 in "
                 "matrix_group.v). Pin rd=512 or gemm_rows=1 instead; for the estimate only use python aivado.py dse ... --fixed-hw ...") % gw[0]
    return None


# ---- 一键:模型 JSON → DSE → 生成工程(headless,不经 GUI)----
def fixed_hw_notes(model, fixed, cfg):
    """用户钉了硬件时要说的几句(generate --fixed-hw 和 shell 的 write_project 共用)。返回一组字符串。"""
    out = []
    if not fixed:
        return out
    if not dse.fits_zcu102(model, cfg["tout"], cfg["tin"]):
        out.append(T("★注意:钉的阵列 Tin×Tout = %d×%d 超出 ZCU102 的预算(dse --fixed-hw 的报告里有 LUT / DSP 的估计)。工程照样导出 —— 你钉的就是它;"
                     "在 ZCU102 上多半布不下。",
                     "★note: the pinned array Tin×Tout = %d×%d exceeds the ZCU102 budget (the dse --fixed-hw report has the LUT / DSP "
                     "estimate). The project is exported anyway -- that is what you pinned; it will most likely not fit a ZCU102.")
                   % (cfg["tin"], cfg["tout"]))
    if fixed.get("DRAM_DW", 256) != 256:
        out.append(T("注意:DRAM_DW=%d 只影响估计。导出的工程里加速器到 DRAM 的数据通路固定是 256 位(交付的 bit 都是这样建的);"
                     "要别的位宽,在图形界面的画布上改 DRAM 节点再导出。",
                     "note: DRAM_DW=%d only affects the estimate. The exported project keeps the 256-bit accelerator-to-DRAM path "
                     "(as in every shipped bitstream); for another width edit the DRAM node on the GUI canvas and export from there.")
                   % fixed["DRAM_DW"])
    if any(k in fixed for k in ("rd", "gemm_rows", "conv_wt")):
        rd = pick_rd(model, cfg["tout"], fixed)
        if not dse.rd_in_tree(model, rd, cfg["tout"]):
            out.append(T("注意:钉的读通路(%s)本树的 RTL 还建不出来(%s):宏照样写进导出工程,但在这棵树里不起作用,"
                         "建出来的仍是 256 位那套。要等那边的 RTL 并进来。",
                         "note: the pinned read path (%s) cannot be built from this tree's RTL yet (%s): the macros are written into "
                         "the exported project but have no effect here; the build is still the 256-bit one until that RTL is merged.")
                       % (dse.rd_label(rd, cfg["tout"]), dse.rd_branch_text(model, rd, cfg["tout"])))
    if "buf" in fixed and cfg.get("family") == "CNN":
        #   钉的缓存进导出的宏(WT_BUF_LOG2_OVR),固件要按同一个大小切批
        out.append(T("注意:钉的权重缓存 %s 写进了导出工程的宏;固件要按同一个大小切批(-DWT_CACHE_BYTES=%d / hw.wt_cache_bytes)。",
                     "note: the pinned %s weight buffer goes into the exported macros; the firmware must cut batches at the same "
                     "size (-DWT_CACHE_BYTES=%d / hw.wt_cache_bytes).") % (dse._kb(fixed["buf"]), fixed["buf"]))
    elif "buf" in fixed:
        out.append(T("注意:buf=%d 对这个模型不起作用:矩阵引擎的缓存是固定的(s_WT_BUF_LOG2BITS=17),DSE 也不搜它。",
                     "note: buf=%d has no effect for this model: the matrix engine's buffer is fixed (s_WT_BUF_LOG2BITS=17) "
                     "and the DSE does not search it.") % fixed["buf"])
    return out


def generate_project(model, dest, fixed=None):
    """DSE 选配置(或用户钉的硬件 fixed)→ 调 gui/export_project.py 生成整套工程到 dest。返回 (cmd, cfg)。"""
    cfg = canvas_config(model, fixed)
    if cfg["tout"] not in EXPORT_TOUT_TIERS:
        #   DSE 能估 Tout=64(预算检查那张表里有这一行),但导出器的 RTL 档位只有 8 / 16 / 32(gui/export_project.py 的 --tout-tier)。
        raise FixedHwError(T("Tout=%d 导不出来:导出器的阵列档位只有 %s。Tout=%d 只能看估计(python aivado.py dse … --fixed-hw Tout=%d)",
                             "Tout=%d cannot be exported: the exporter has array tiers %s only. Tout=%d is estimate-only "
                             "(python aivado.py dse ... --fixed-hw Tout=%d)")
                           % (cfg["tout"], " / ".join(str(x) for x in EXPORT_TOUT_TIERS), cfg["tout"], cfg["tout"]))
    kw = export_kwargs(model, fixed)
    #   定理前提(models/premise_check.py):导出器自己还会查硬件那几项,这里有模型,多查层表那几项(累加器位宽、一组权重装得下……)
    import premise_check
    _pr = premise_check.lean_recheck(premise_check.check_export(model=model, **kw))   # 层表那几项也交 Lean 求值器再算一遍
    if not _pr.ok:
        raise FixedHwError(_pr.message())
    if _pr.evaluator and _pr.evaluator.get("items"):
        print(T("含层表的 ", "with the layer table, ") + premise_check.evaluator_line(_pr))
    ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    cmd = [sys.executable or "python", os.path.join(ROOT,"gui","export_project.py"),
           "--keys", ",".join(kw["keys"]), "--tout-tier", str(kw["tout_tier"]),
           "--bus-dw", str(kw["bus_dw"]), "--dram-dw", str(kw["dram_dw"])]
    #   --tin 只在真有 per-op 的 base_Tin 覆盖时才带(空的 `--tin {}` 印在导出命令里像是模板没填上)。
    if kw["op_tin"]:
        cmd += ["--tin", json.dumps(kw["op_tin"])]
    cmd += ["--defines", ",".join(kw["defines"]), "--dest", dest]
    return cmd, cfg

def write_model_record(model, src, dest, fixed=None, strict=None):
    """导出目录里留下「这是给哪个模型导出的、DSE 怎么选的」。
    不写的话导出的工程里没有模型的任何痕迹:ResNet-50 和 VGG16 导出的 README 逐字相同,过几天就分不清哪个目录是哪个模型的。
    写两个文件:model/net.json(层表原样一份)、model/DSE.txt(结论 + 选定硬件下逐层一行)。
    硬件由 DSE 选(没钉 fixed)时再写选择证书(models/selection_cert.py):selection_certificate.json + model/selection_table.txt。
    strict = 严格模式下 Lean 检查器的结果 (表, 证书, 结论)(--strict-assurance,改进清单 §22 第 51 条):证书和保证合同里记上结论。"""
    import contextlib
    import io
    d = os.path.join(dest, "model")
    os.makedirs(d, exist_ok=True)
    io.open(os.path.join(d, "net.json"), "w", encoding="utf-8").write(json.dumps(model, ensure_ascii=False, indent=1) + "\n")
    buf = io.StringIO()
    with contextlib.redirect_stdout(buf):
        print(T("模型:%s(层表来自 %s,原样留在同目录的 net.json)", "model: %s (layer table from %s, kept verbatim as net.json next to this file)")
              % (model.get("name", "?"), src))
        print(T("下面是导出当时 DSE 的结论和选定硬件下每层的估计;重新看完整报告:python aivado.py dse model/net.json",
                "below: the DSE conclusions at export time and the per-layer estimate on the chosen hardware; "
                "full report: python aivado.py dse model/net.json"))
        print()
        per_layer = dse.explore(model, fixed_hw=fixed)
        ub = dse.unified_best(model, per_layer, fixed)
        if fixed:
            print(T("硬件是导出时用户钉的:%s(不是 DSE 在预算内选的)", "the hardware was pinned by the user at export time: %s "
                    "(not chosen by the DSE within the budget)") % ", ".join("%s=%s" % kv for kv in fixed.items() if not str(kv[0]).startswith("_")))
        dse._report_conclusion(model, ub)
        dse._report_under_unified(ub, False)
    io.open(os.path.join(d, "DSE.txt"), "w", encoding="utf-8").write(buf.getvalue())
    #   选择证书(models/selection_cert.py):候选表 + 选中的记录 + δ + 登记表哈希;严格模式下加 Lean 检查器的结论
    sel_check = None
    import selection_cert
    if not fixed:
        if strict is not None:
            text, sel, verdict = strict
            sel_check = selection_cert.check_summary(verdict, sel)
            sel = dict(sel, check=sel_check)
        else:
            text, sel = selection_cert.build(model)
        selection_cert.write(dest, text, sel)
        #   保证级别(cost-checked / trusted-cost,改进清单第 67 条):按候选表判,合同里列出信任的代价项和 sha256
        sel_level = selection_cert.assurance_of(text, sel)
    else:
        sel_level = selection_cert.no_certificate("fixed-hw")
    #   保证合同(models/assurance_contract.py):导出器写的那份只知道硬件,这里有模型,按层表那几项重写一遍
    import assurance_contract
    import premise_check
    assurance_contract.write(dest, premise_check.check_export(model=model, **export_kwargs(model, fixed)),
                             selection_check=sel_check, selection_assurance=sel_level)
    print(T("[model] 模型层表和 DSE 结论留在 %s(net.json、DSE.txt)", "[model] layer table and DSE conclusions kept in %s (net.json, DSE.txt)") % d)


if __name__ == "__main__" and len(sys.argv) > 2 and sys.argv[2] == "--generate":
    import subprocess
    try:
        import aivado_io
    except ImportError:
        sys.path.append(os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "scripts"))
        import aivado_io
    _extra = sys.argv[4:]
    _force = "--force" in _extra
    #   --strict-assurance[=LEVEL]:LEVEL = cost-checked(缺省,A 级:Lean 重算每一项代价)或 trusted-cost(B 级也收)
    _strict = None
    for _x in _extra:
        if _x == "--strict-assurance" or _x.startswith("--strict-assurance="):
            _strict = _x.split("=", 1)[1] if "=" in _x else "cost-checked"
    _extra = [x for x in _extra if x != "--force" and not (x == "--strict-assurance" or x.startswith("--strict-assurance="))]
    if _strict is not None and _strict not in ("cost-checked", "trusted-cost"):
        sys.stderr.write("generate: --strict-assurance=%s: LEVEL is cost-checked or trusted-cost\n" % _strict)
        sys.exit(2)
    _fixed = None
    if "--fixed-hw" in _extra:
        _i = _extra.index("--fixed-hw")
        _v = _extra[_i + 1] if _i + 1 < len(_extra) else ""
        del _extra[_i:_i + 2]
        try:
            _fixed = dse.parse_fixed_hw(_v)
        except ValueError as _e:
            sys.stderr.write("generate: --fixed-hw " + str(_e) + "\n")
            sys.exit(2)
    if len(sys.argv) < 4 or sys.argv[3].startswith("-") or _extra:
        #   多写的选项直说不认,不悄悄忽略(`generate … --board genesys2` 不会按 Genesys2 选)。
        sys.stderr.write(T("用法:python aivado.py generate <层表.json|名字> <目标目录> [--fixed-hw K=V,…] [--force] [--strict-assurance](收到多余的:%s)\n"
                           "  不给 --fixed-hw 时按 ZCU102 的预算选硬件;别的板子的预算只能看估计:`python aivado.py dse --board`。\n",
                           "usage: python aivado.py generate <net.json|name> <dest_dir> [--fixed-hw K=V,...] [--force] [--strict-assurance] (unexpected: %s)\n"
                           "  without --fixed-hw the hardware is picked for the ZCU102 budget; other boards' budgets are estimate-only: "
                           "`python aivado.py dse --board`.\n") % (" ".join(_extra) or "-"))
        sys.exit(2)
    m = _load_spec(sys.argv[1])
    dest = sys.argv[3]
    #   目标在不存在的盘上 / 不可写的位置时,一两行说明(scripts/aivado_io.py),不让导出脚本抛异常栈。
    try:
        aivado_io.ensure_out_dir(dest, T("目标目录", "destination"), create=False)
    except aivado_io.UserError as _e:
        sys.stderr.write("generate: " + _e.message + "\n")
        sys.exit(_e.code)
    #   目标目录已经有东西时拒绝,要覆盖得明说 --force:直接往里写会得到新旧文件混在一起的工程。
    if os.path.isdir(dest) and os.listdir(dest) and not _force:
        sys.stderr.write(T("目标目录 %r 已经存在而且不是空的(里面有 %d 项)。generate 不往有东西的目录里写:\n"
                           "  换一个新目录;或者确认要覆盖,在命令最后加 --force(同名文件会被覆盖,别的文件留着)。\n",
                           "the destination %r already exists and is not empty (%d entries). generate does not write into a "
                           "directory that has content:\n"
                           "  pick a new directory, or add --force at the end to overwrite (files of the same name are replaced, "
                           "others are kept).\n") % (dest, len(os.listdir(dest))))
        sys.exit(1)
    _repo = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    try:
        _inside = os.path.commonpath([_repo, os.path.abspath(dest)]) == _repo
    except ValueError:                                   # 不同盘符
        _inside = False
    if _inside:
        #   相对路径是按当前目录解析的;在仓库根下敲 `generate x.json out` 就把四百多个文件导进了仓库。不拦,但说一声。
        sys.stderr.write(T("注意:目标目录 %s 在仓库里面。导出的工程是自成一体的(四百多个文件),放在仓库外更省事;"
                           "留在这里的话记得别把它提交进去。\n",
                           "note: the destination %s is inside the repository. The exported project is self-contained "
                           "(over four hundred files) and is easier to keep outside; if it stays here, do not commit it.\n")
                         % os.path.abspath(dest))
    if not check_model_for_generate(m, T("层表 %s", "layer table %s") % sys.argv[1]):
        sys.exit(1)
    _strict_res = None
    if _strict:
        #   严格模式(改进清单 §22 第 51 条):先把 DSE 的候选表交给 Lean 检查器(lake exe dsecert),不过就不生成
        if _fixed:
            sys.stderr.write(T("generate: --strict-assurance 检查的是 DSE 的选择;--fixed-hw 钉了硬件,没有可查的选择。两个只能用一个。\n",
                               "generate: --strict-assurance checks the DSE's selection; --fixed-hw pins the hardware, so there is "
                               "no selection to check. Use one or the other.\n"))
            sys.exit(2)
        import selection_cert
        _t, _s, _v = selection_cert.check_model(m)
        _pred = selection_cert.assurance_of(_t, _s)["level"]
        print(T("严格模式:Lean 检查器 %s,级别 %s(要求 %s;检查器版本 %s)", "strict assurance: Lean checker %s, level %s "
                "(required %s; checker version %s)") % (_v["status"], _v["level"], _strict, _v["checker_version"][:16]))
        _rank = {"cost-checked": 2, "trusted-cost": 1}
        if _v["status"] != "pass" or _v["level"] != _pred or _rank.get(_v["level"], 0) < _rank[_strict]:
            sys.stderr.write(_v["report"] + "\n")
            if _v["status"] == "unavailable":
                why = T("没有 Lean 检查器(WSL 里的 lake;formal/README.md 第 8 节),严格模式不生成",
                        "the Lean checker is not available (lake in WSL; formal/README.md section 8); strict mode does not generate")
            elif _v["status"] != "pass":
                why = T("Lean 检查器不认 DSE 的候选表 / 选择(上面是它的报告),不生成",
                        "the Lean checker rejects the DSE candidate table / selection (its report is above); not generating")
            elif _v["level"] != _pred:
                why = T("Lean 检查器给的级别 %s 和 Python 按表判的 %s 不一样(检查器 / 证书不同步),不生成",
                        "the Lean checker's level %s differs from the level %s Python derives from the table (checker and "
                        "certificate out of step); not generating") % (_v["level"], _pred)
            else:
                why = T("这个模型只能拿到 trusted-cost(B 级:Lean 没建模的代价项 —— MX 档 / 请求目标 —— 信任 Python),"
                        "--strict-assurance 缺省要 cost-checked;接受 B 级请用 --strict-assurance=trusted-cost",
                        "this model reaches only trusted-cost (Level B: the cost terms Lean does not model -- MX tiers / "
                        "request objective -- are taken from Python); --strict-assurance requires cost-checked by default; "
                        "to accept Level B use --strict-assurance=trusted-cost")
            sys.stderr.write("generate: " + why + "\n")
            sys.exit(1)
        _strict_res = (_t, _s, _v)
    try:
        cmd, cfg = generate_project(m, dest, _fixed)
    except FixedHwError as _e:
        sys.stderr.write("generate: " + ("--fixed-hw: " if _fixed else "") + str(_e) + "\n")
        sys.exit(1)
    for _ln in fixed_hw_notes(m, _fixed, cfg):
        sys.stderr.write(_ln + "\n")
    #   不能只印 {tout}x{tout}:Tin≠Tout 时(VGG 就是 base_Tin=64 / Tout=32)那样印会把
    #     实际选中的配置说成 32x32,掩盖掉 Tin 是否一路传到了宏。
    _arr = (f"{cfg['tout']}x{cfg['tout']}" if cfg['tin'] == cfg['tout']
            else T(f"{cfg['tin']}x{cfg['tout']}(base_Tin={cfg['tin']} / 阵列 Tout={cfg['tout']})",
                   f"{cfg['tin']}x{cfg['tout']} (base_Tin={cfg['tin']} / array Tout={cfg['tout']})"))
    #   scripts/quickstart.py 按「DSE 选:」(英文 "DSE picked:")取这一行
    if _fixed:
        print(T(f"硬件(--fixed-hw 钉的): {cfg['family']} {_arr} keys={cfg['keys']}",
                f"hardware (pinned by --fixed-hw): {cfg['family']} {_arr} keys={cfg['keys']}"))
    else:
        print(T(f"DSE 选: {cfg['family']} {_arr} keys={cfg['keys']}", f"DSE picked: {cfg['family']} {_arr} keys={cfg['keys']}"))
    print(T("导出命令:", "export command:"), " ".join(cmd))
    sys.stdout.flush()
    rc = subprocess.run(cmd).returncode          # 导出脚本自己会说哪里不对;这里只把退出码带出去,不叠一层 traceback
    if rc == 0:
        write_model_record(m, sys.argv[1], dest, _fixed, strict=_strict_res)
    sys.exit(rc)
elif __name__ == "__main__":
    if len(sys.argv) < 2:
        sys.stderr.write("usage: python models/dse_to_build.py <net.json> [--generate <dest_dir>]\n")
        sys.exit(2)
    m = _load_spec(sys.argv[1])
    print(json.dumps(build_config(m), ensure_ascii=False, indent=1))
