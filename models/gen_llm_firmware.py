#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""gen_llm_firmware.py —— 交付的 transformer 固件(acc_qwen / acc_gpt2 / acc_gemma / acc_deit)由
「模型描述 + DSE 映射」生成:.c 源文件和每份部署清单的编译宏都从这里出。

输入(一份固件规格 models/fw_specs/llm/<源文件名>.json):
  · 模型描述:层表 models/nets/<模型>.json(结构 → 选哪个家族模板、维度)+ 规格里的提示词、golden、
    生成 token 数、串口起止行、版图头文件名(权重打包器写的 *_layout*.h)。
  · DSE 映射:每个变体(= 一份部署清单)把层表交给 models/dse_to_build.py 的 build_config(和 `aivado generate`、
    scripts/check_recipe_vs_deploy.py 同一个函数),从它选的硬件里取固件要知道的东西:
      阵列 Tout、逐元素算子查哪张表(SiLU / gelu_new / GELU 多项式)、MX 权重格式集合与 MX 读口位宽、
      权重缓存深度(一次归约的上限)、SoC 时钟和串口分频。
  · 家族模板:models/templates/llm/<家族>.c.tmpl —— 驱动、算子调用顺序、KV 缓存这些固件逻辑都在模板里;
    生成器只填模型相关的几处(见 TEMPLATES 各家族的 fill)。哪些归模板、哪些归描述、哪些归映射:docs/自动生成边界.md。
输出:
  · sdk/baremetal/examples/<源文件名>.c(入库,文件头写着 GENERATED;改模板或规格,别改它)。
  · 每个变体的编译宏(--defs <清单名>)和完整构建命令(--build-cmd <清单名>,部署清单的 firmware_build 就是它)。

拒绝而不是猜:层表结构对不上任何模板、版图头文件的维度和层表不一致、DSE 选的 MX 格式没有对应的打包版图、
  模板不支持 DSE 选的阵列档位 —— 都直接报错退出(rc=1),不出一份"能编过但跑错"的固件。

用法:
  python models/gen_llm_firmware.py models/fw_specs/llm/acc_qwen.json              # 生成 .c(原地写 examples/)
  python models/gen_llm_firmware.py models/fw_specs/llm/acc_qwen.json -o out.c     # 写到别处(守卫用)
  python models/gen_llm_firmware.py models/fw_specs/llm/acc_qwen.json --check      # 只比对,不写:入库的 .c 和生成器输出逐字节相同吗
  python models/gen_llm_firmware.py models/fw_specs/llm/acc_qwen.json --defs qwen05b_mx
  python models/gen_llm_firmware.py models/fw_specs/llm/acc_qwen.json --build-cmd qwen05b_mx
  python models/gen_llm_firmware.py --all [--check]                                 # models/fw_specs/llm/ 下全部规格
"""
import glob
import io
import json
import os
import re
import sys

for _s in (sys.stdout, sys.stderr):
    try:
        _s.reconfigure(encoding="utf-8", errors="replace")
    except (AttributeError, ValueError):
        pass

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
EX = os.path.join(ROOT, "sdk", "baremetal", "examples")
TMPL_DIR = os.path.join(HERE, "templates", "llm")
SPEC_DIR = os.path.join(HERE, "fw_specs", "llm")
GEN_REL = "models/gen_llm_firmware.py"
sys.path.insert(0, HERE)


class GenError(Exception):
    pass


def _rel(p):
    return os.path.relpath(p, ROOT).replace(os.sep, "/")


def _read(p):
    return io.open(p, encoding="utf-8-sig", newline="").read()


# =====================================================================================================
# 模型描述:层表 → 家族、维度
# =====================================================================================================
def load_net(rel):
    p = os.path.join(ROOT, rel)
    if not os.path.exists(p):
        raise GenError("层表不在:%s" % rel)
    return json.loads(_read(p))


def classify(net):
    """层表结构 → 家族模板名。按 hf2net / 手写层表的层名约定判(b<i>_<名>),认不出就返回 None。
    判据都是结构上的区别,不是模型名:
      没有 lm_head                         → 编码器(ViT / DeiT:整段前向 + 分类头)
      有 lm_head + 每层 q/k 归一(qnorm)   → Gemma-3(4 个 RMSNorm、QK-norm、双 RoPE、GeGLU)
      有 lm_head + gate 和分开的 k 投影    → Qwen2(RMSNorm、RoPE、SwiGLU、GQA、qkv 带偏置)
      有 lm_head + 合并 qkv + gelu         → GPT-2(LayerNorm、学到的位置嵌入、GELU-new)"""
    names = {L.get("name", "") for L in net.get("layers", [])}
    if "lm_head" not in names:
        return "vit_encoder" if {"b0_qkv", "b0_gelu"} <= names else None
    if "b0_qnorm" in names:
        return "gemma3_decoder"
    if {"b0_gate", "b0_k"} <= names:
        return "qwen2_decoder"
    if {"b0_qkv", "b0_gelu"} <= names:
        return "gpt2_decoder"
    return None


def net_dims(net, family):
    L = {x["name"]: x for x in net["layers"]}
    blocks = {int(m.group(1)) for m in (re.match(r"b(\d+)_", n) for n in L) if m}
    d = {"D": L["b0_ln1"]["chin"], "NBLK": len(blocks),
         "NH": L["b0_qk"]["heads"], "HD": L["b0_qk"]["head_dim"],
         "FFN": L["b0_up"]["cout"]}
    if family == "qwen2_decoder":
        d["NKV"] = L["b0_k"]["cout"] // d["HD"]
    elif family == "gemma3_decoder":
        d["NKV"] = (L["b0_qkv"]["cout"] // d["HD"] - d["NH"]) // 2
    return d


def layout_dims(header):
    p = os.path.join(EX, header)
    if not os.path.exists(p):
        raise GenError("版图头文件不在:sdk/baremetal/examples/%s(它由权重打包器生成,先跑打包器)" % header)
    out = {}
    for m in re.finditer(r"^#define\s+([A-Z_][A-Z0-9_]*)\s+(\d+)\b", _read(p), re.M):
        out.setdefault(m.group(1), int(m.group(2)))
    return out


def check_dims(net_rel, family, header):
    nd = net_dims(load_net(net_rel), family)
    ld = layout_dims(header)
    bad = ["%s 层表 %d / 版图 %s" % (k, v, ld.get(k)) for k, v in nd.items() if ld.get(k) != v]
    if bad:
        raise GenError("%s 和版图头文件 %s 的维度对不上:%s —— 版图不是这个模型打包的"
                       % (net_rel, header, ";".join(bad)))
    return nd


# =====================================================================================================
# DSE 映射:层表(+ 变体的精度选择)→ build_config → 固件要知道的硬件事实
# =====================================================================================================
_MAP_CACHE = {}


def dse_mapping(net_rel, weight_format=None, fixed_hw=None):
    """同一张层表 + 同一个精度选择 + 同一组钉住的硬件只问一次 DSE(Qwen 的 MX 档位搜索一次要几秒)。"""
    key = (net_rel, json.dumps(weight_format), json.dumps(fixed_hw, sort_keys=True))
    if key not in _MAP_CACHE:
        _MAP_CACHE[key] = _dse_mapping(net_rel, weight_format, fixed_hw)
    return dict(_MAP_CACHE[key])


def _dse_mapping(net_rel, weight_format=None, fixed_hw=None):
    """fixed_hw:变体钉住的硬件({"Tout": 8} 这种,同 `aivado generate --fixed-hw`、dse_to_build.build_config 的 fixed)。
    研究用的变体(例:DeiT 在 Tout 8 的 bit 上跑,论文的 Tout 8 实验)靠它拿到那颗 bit 的映射;不钉就是 DSE 在预算内选的。"""
    import dse_to_build
    net = load_net(net_rel)
    if weight_format is not None:
        net["weight_format"] = weight_format
    cfg = dse_to_build.build_config(net, fixed_hw)
    defs = cfg["defines"]

    def val(prefix):
        for x in defs:
            if x.startswith(prefix + "="):
                return x.split("=", 1)[1]
        return None

    tout = int(cfg["tout"])
    wt_log2 = int(val("s_WT_BUF_LOG2BITS") or 17)
    #   weight_format = "dse":每类 proj 层的格式由 DSE 的精度搜索选({类别: 格式},版图头的 WF_* 要和它一致)
    wf = net.get("weight_format")
    assign = dse_to_build.dse_precision_assign(net) if isinstance(wf, str) and wf.lower() == "dse" else None
    return {
        "recipe": cfg["recipe"],
        "tout": tout,
        "precision": cfg["precision"],
        #   逐元素算子烤进 bit 的那张表(一颗 bit 只有一张):决定 SiLU / GELU 能不能走硬件
        "elem_lut": ("gelu_new" if "ELEM_GELU_NEW" in defs else "gelu" if "ELEM_GELU" in defs else "silu"),
        "mx_fmts": list(dse_to_build.mx_weight_formats(net)),
        "assign": assign,
        "mx_rd_dw": int(val("MX_RD_DW") or 256),
        #   GEMM 权重缓存一条 = Tout 个 FP16;深度 = 一次归约最多能装的输入通道数
        "wt_depth": (1 << wt_log2) // (16 * tout),
        "soc_mhz": 100 if "SOC_100MHZ" in defs else None,
        "uart_div": int(val("UART_BIT_DIV")) if val("UART_BIT_DIV") else None,
    }


# =====================================================================================================
# 家族:模板 + 编译宏规则
#   宏分三类(docs/自动生成边界.md §2):
#     [映射] 从 dse_mapping 推出来的 —— 换一颗 bit / 换精度,这些跟着变;
#     [描述] 从模型描述推出来的 —— 换一份版图、换生成长度;
#     [模板] 家族模板在交付配置下固定打开的固件开关(KV 缓存、多 tile 发射、RoPE 表……),
#            与模型和 bit 都无关;每个的含义写在模板文件头「主要的宏」。
#   顺序就是交付清单里的顺序(宏顺序不影响二进制,但清单字符串要和生成器逐字相同,守卫才比得了)。
# =====================================================================================================
def _need_tout(fam, mp, allowed):
    if mp["tout"] not in allowed:
        raise GenError("%s 模板只有 Tout %s 的路径(权重按这个宽度打包),DSE 选的是 Tout %d"
                       % (fam, "/".join(map(str, allowed)), mp["tout"]))


#   GPT-2 / Gemma / ViT·DeiT 的混合精度版图(2026-12-09 改进清单第 28 条):一个打包器按 DSE 的精度方案打一份包,
#   版图头里每类投影写一个 WF_<类>(-1 = FP16 GEMM,0 = MXFP4,1 = MXINT8)。模板的 -DMXW 路径按 WF_* 逐类分派,
#   所以格式组合不用像 Qwen 那样一种一份版图、一个宏;换组合 = 重打包。-DMXW 时模板缺省 include 下表的头,
#   变体写了 layout_header(同结构另一份权重,如 ViT 和 DeiT)就加 -DMX_LAYOUT=<头>。
MX_LAYOUT_DEFAULT = {
    "gpt2_decoder":   ("gpt2_layout_mx.h", "models/pack_gpt2_mx.py"),
    "gemma3_decoder": ("gemma_layout_mx.h", "models/pack_gemma_mx.py"),
    "vit_encoder":    ("deit_layout_mx.h", "models/pack_vit_mx.py"),
}


def mx_layout(fam, var, mp):
    """MX 变体 → (版图头, 要加的宏);不是 MX 变体 → (None, [])。"""
    if not mp["mx_fmts"]:
        return None, []
    hdr0, packer = MX_LAYOUT_DEFAULT[fam]
    hdr = var.get("layout_header", hdr0)
    p = os.path.join(EX, hdr)
    if not os.path.exists(p):
        raise GenError("MX 版图头 sdk/baremetal/examples/%s 不在:先跑 %s 打包(它按 DSE 的精度方案写 WF_*)" % (hdr, packer))
    txt = _read(p)
    got = {c: f for c, f in re.findall(r"^#define\s+WF_\w+\s+-?\d+\s+//\s*(\w+):\s*(\w+)", txt, re.M)}
    if mp["assign"]:
        want = mp["assign"]
    elif len(mp["mx_fmts"]) == 1:                      # weight_format 写死一种 MX 格式:每一类都是它
        want = {c: mp["mx_fmts"][0].lower() for c in got}
    else:
        raise GenError("weight_format 列了几种 MX 格式但没说哪类用哪种:写 dse 让 DSE 的精度搜索逐类选")
    if not got or got != want:
        raise GenError("MX 版图头 %s 的逐类格式 %s 和 DSE 的精度方案 %s 不一致 —— 用 %s 按现在的层表重打包"
                       % (hdr, got, want, packer))
    m = re.search(r"^#define\s+MX_DW\s+(\d+)", txt, re.M)
    if not m or int(m.group(1)) != mp["mx_rd_dw"]:
        raise GenError("MX 版图头 %s 的权重流按 %s 位排,DSE 选的 bit 的 MX 读口是 %d 位 —— 用 MX_DW=%d 重打包"
                       % (hdr, m.group(1) if m else "?", mp["mx_rd_dw"], mp["mx_rd_dw"]))
    return hdr, ["-DMXW"] + (["-DMX_LAYOUT=%s" % hdr] if hdr != hdr0 else [])


def _red_max(spec, var, mp):
    """一次归约的输入通道上限。层表的 proj 层写了 red_max 就用它(DSE 也按它把部分和加算进投影层,
    docs/DSE-逐算子标定.md);没写就取映射里的权重缓存深度(一次装满)。"""
    rs = {L.get("red_max") for L in load_net(variant_net(spec, var))["layers"] if L.get("type") == "proj"}
    rs.discard(None)
    if len(rs) > 1:
        raise GenError("层表各 proj 层的 red_max 不一致(%s),固件只有一个 RED_MAX" % sorted(rs))
    r = rs.pop() if rs else mp["wt_depth"]
    if r > mp["wt_depth"] or r % mp["tout"]:
        raise GenError("red_max=%d 不合法:要 ≤ 权重缓存深度 %d、且是 Tout %d 的整数倍" % (r, mp["wt_depth"], mp["tout"]))
    return r


#   Qwen 的 MX 版图:DSE 选的格式集合 + MX 读口位宽 → 打包器写好的哪份版图(编译宏选它)
QWEN_MX_LAYOUTS = [
    # (格式集合, MX 读口位宽, 宏, 版图头, 打包命令)
    (("MXINT8",), 512, ["-DMXW", "-DMX512"], "qwen_layout_mx512.h", "pack_qwen_mx.py(MX_DW=512)"),
    (("MXINT8", "NVFP4"), 512, ["-DMXW", "-DMXNV4"], "qwen_layout_mx_nv4.h", "pack_qwen_mx.py(gate/up NVFP4)"),
    (("MXFP4", "MXINT8"), 256, ["-DMXW", "-DMX4W"], "qwen_layout_mx4.h", "pack_qwen_mx.py(gate/up MXFP4)"),
    (("MXINT8",), 256, ["-DMXW"], "qwen_layout_mx.h", "pack_qwen_mx.py"),
]


def qwen_mx(mp):
    if not mp["mx_fmts"]:
        return [], None
    key = tuple(sorted(mp["mx_fmts"]))
    for fm, rd, flags, hdr, _ in QWEN_MX_LAYOUTS:
        if tuple(sorted(fm)) == key and rd == mp["mx_rd_dw"]:
            return flags, hdr
    raise GenError("DSE 选了 MX 权重 %s(MX 读口 %d 位),qwen2 模板没有这种打包版图。已有:%s。"
                   "新格式要 pack_qwen_mx.py 打出版图头(MX_FMT_* 按矩阵类别写进去),再在 QWEN_MX_LAYOUTS 登记一行"
                   % ("+".join(key), mp["mx_rd_dw"],
                      ";".join("%s@%d" % ("+".join(f), r) for f, r, _, _, _ in QWEN_MX_LAYOUTS)))


def defs_qwen(spec, var, mp, ngen_flag):
    _need_tout("qwen2_decoder", mp, (16,))
    mx, mx_hdr = qwen_mx(mp)
    d = ["-DINVAL_FENCE", "-DBOARD", "-DMULTITILE", "-DHW_RMS", "-DKV_CACHE", "-DKT_CACHE",
         "-DNO_SETTLE", "-DHW_ARGMAX"]
    if mp["elem_lut"] == "silu":                       # [映射] SwiGLU 的 silu·mul 走 ELEM 的 SiLU 表
        d.append("-DHW_SILU")
    d.append("-DROPE_TAB")
    d += mx                                            # [映射] MX 权重格式 → 版图
    lay = var.get("layout_header", spec["layout_header"])
    if lay != spec["layout_header"]:                   # [描述] 同结构的另一份权重(aivado new 出的版图)
        if mx:
            _same_mx_format(lay, mx_hdr)
        d.append("-DQWEN_LAYOUT=%s" % lay)
    return d + ngen_flag


def _same_mx_format(lay, mx_hdr):
    """MX 变体另给版图(同结构的另一份权重,如 Qwen base):格式宏(MX_FMT_* / S2_*)和权重流位宽要和按格式选的那份一样,
    只许权重相关的值不同(EOS 之类)。"""
    def fmt_lines(h):
        txt = _read(os.path.join(EX, h)) if os.path.exists(os.path.join(EX, h)) else None
        if txt is None:
            raise GenError("版图头 sdk/baremetal/examples/%s 不在(先用打包器写出它)" % h)
        return sorted(re.findall(r"^#define\s+(?:MX_FMT_\w+|MX_NV_GU|MX_DW)\b.*$", txt, re.M))
    a, b = fmt_lines(lay), fmt_lines(mx_hdr)
    if a != b:
        raise GenError("MX 变体的版图 %s 和按格式选的 %s 格式宏不同(%s vs %s)—— 换格式要换打包,不能只换版图"
                       % (lay, mx_hdr, a, b))


def defs_gpt2(spec, var, mp, ngen_flag):
    _need_tout("gpt2_decoder", mp, (8, 16))
    d = ["-DBOARD", "-DNO_SETTLE", "-DMULTITILE", "-DKV_CACHE"]
    if mp["tout"] == 16:                               # [映射] 阵列 Tout16 → gpt2_layout16.h 那份打包
        d.append("-DTOUT16")
    d += mx_layout("gpt2_decoder", var, mp)[1]         # [映射] 精度方案里有 MX → 混合精度版图
    if mp["uart_div"]:                                 # [映射] SoC 时钟下的串口分频
        d.append("-DUART_BIT_DIV=%d" % mp["uart_div"])
    d += ["-DHW_RESID", "-DRED_MAX=%d" % _red_max(spec, var, mp), "-DKV_KT", "-DHW_ARGMAX"]
    if mp["elem_lut"] == "gelu_new":                   # [映射] GELU 走 ELEM 的 gelu_new 表
        d.append("-DHW_ELEM_GELU_NEW")
    return d + ngen_flag


def defs_gemma(spec, var, mp, ngen_flag):
    _need_tout("gemma3_decoder", mp, (16,))
    d = ["-DINVAL_FENCE", "-DBOARD", "-DMULTITILE", "-DKV_CACHE"] + ngen_flag + ["-DHW_ARGMAX"]
    if mp["elem_lut"] == "gelu_new":                   # [映射] GeGLU 的 tanh-GELU 走 ELEM 的 gelu_new 表
        d.append("-DHW_ELEM_GELU_NEW")
    return d + mx_layout("gemma3_decoder", var, mp)[1]  # [映射] 精度方案里有 MX → 混合精度版图


def defs_vit(spec, var, mp, ngen_flag):
    _need_tout("vit_encoder", mp, (8, 16))
    d = ["-DBOARD", "-DINVAL_FENCE", "-DTRP_QKT", "-DTRP_BARRIER"]
    if mp["tout"] == 16:
        d.append("-DTOUT16")
    lay = var.get("layout_header", spec["layout_header"])
    if lay != spec["layout_header"] and not mp["mx_fmts"]:   # [描述] 另一份版图(Tout 8 的权重包按 8 路打,deit_layout_t8.h);
        d.append("-DVIT_LAYOUT=%s" % lay)              #   MX 变体的版图由 mx_layout() 的 -DMX_LAYOUT 给
    if mp["elem_lut"] == "gelu":                       # [映射] FC1 的 GELU 走 ELEM 的 GELU 表
        d += ["-DGELU_LUT", "-DHW_ELEM_GELU"]
    d += ["-DMULTITILE", "-DRED_MAX=%d" % _red_max(spec, var, mp),
          "-DOFFLOAD_QCOPY", "-DOFFLOAD_RESID", "-DBIAS_HOIST", "-DPROF"]
    if mp["soc_mhz"]:                                  # [映射] 计时换算用的时钟
        d.append("-DCYC_PER_MS=%d" % (mp["soc_mhz"] * 1000))
    if mp["uart_div"]:
        d.append("-DUART_BIT_DIV=%d" % mp["uart_div"])
    return d + mx_layout("vit_encoder", var, mp)[1] + ngen_flag   # [映射] 精度方案里有 MX → 混合精度版图


# ---- 源文件里模型相关的几处 ----
def _ids(xs, sep=","):
    return sep.join(str(int(x)) for x in xs)


def fill_qwen(spec):
    p = spec["prompt_ids"]
    n = spec.get("prompt_fill", len(p))                # 数组按提示词循环铺到 n 个(-DPROMPT_LEN=n 的计时构建用)
    seq = (p * (n // len(p) + 1))[:n]
    groups = [seq[i:i + len(p)] for i in range(0, n, len(p))]
    decl = "static int ids[TMAX] = { /*PROMPT_IDS*/ %s };" % ", ".join(_ids(g) for g in groups)
    if n != len(p):
        decl += "  // %d ids (timing value-independent)" % n
    g = spec["golden"]
    return {
        "PROMPT_IDS_DECL": decl,
        "PROMPT_LEN": str(len(p)),
        "GOLDEN_COMMENT": "// 判据:     提示 '%s' 的 %d 个 token = %s(\"%s\")。"
                          % (spec["prompt_text"], len(g["ids"]), _ids(g["ids"]), g["text"]),
    }


def fill_gpt2(spec):
    g = spec["golden"]
    return {
        "PROMPT_IDS": _ids(spec["prompt_ids"]),
        "PROMPT64_IDS": _ids(spec["prompt64_ids"]),
        "PROMPT_TEXT": spec["prompt_text"],
        "PROMPT_LEN": str(len(spec["prompt_ids"])),
        "GOLDEN_COMMENT": "// 判据:     提示 '%s' 的 %d 个 token 逐个和参考相同(清单的 golden 一项);%s"
                          % (spec["prompt_text"], len(g["ids"]), spec.get("perf_note", "")),
    }


def fill_gemma(spec):
    ps = spec["prompts"]
    decls = ["static const int %s= { %s };" % (("%s[]" % q["sym"]).ljust(9), _ids(q["ids"], ", ")) for q in ps]
    runs = ["    run_prompt(%s%s%sNGEN);" % (('"%s",' % q["tag"]).ljust(10), (q["sym"] + ",").ljust(8),
                                            ("sizeof(%s)/sizeof(int)," % q["sym"]).ljust(28)) for q in ps]
    gq = [q for q in ps if q.get("golden")]
    if len(gq) != 1:
        raise GenError("gemma 规格要恰好一个提示带 golden(判据那一个),现在 %d 个" % len(gq))
    gq = gq[0]
    return {
        "PROMPT_DECLS": "\n".join(decls),
        "PROMPT_RUNS": "\n".join(runs),
        "PROMPT64_IDS": _ids(spec["prompt64_ids"]),
        "GOLDEN_COMMENT": "// 判据:     「%s」那个提示的 %d 个 token 和 FP32 的 HuggingFace 参考逐个相同:\n//           %s"
                          % (gq["tag"], len(gq["golden"]), _ids(gq["golden"], " ")),
    }


def fill_vit(spec):
    parts = ["%s %s = %s%s" % (v["label"], "top-1 cls" if len(v["golden_top"]) == 1 else "top-%d" % len(v["golden_top"]),
                               _ids(v["golden_top"]), "(logit %s)" % v["golden_logit"] if v.get("golden_logit") else "")
             for v in spec["variants"].values() if v.get("label")]
    return {"GOLDEN_COMMENT": "// 判据:     %s。%s" % (";".join(parts), spec.get("perf_note", ""))}


TEMPLATES = {
    "qwen2_decoder":  {"fill": fill_qwen,  "defs": defs_qwen},
    "gpt2_decoder":   {"fill": fill_gpt2,  "defs": defs_gpt2},
    "gemma3_decoder": {"fill": fill_gemma, "defs": defs_gemma},
    "vit_encoder":    {"fill": fill_vit,   "defs": defs_vit},
}


# =====================================================================================================
# 规格 → 源文件 / 宏
# =====================================================================================================
def load_spec(path):
    spec = json.loads(_read(path))
    spec["_path"] = _rel(os.path.abspath(path))
    fam = spec.get("template")
    if fam not in TEMPLATES:
        raise GenError("%s:template=%r 不是已有的家族(%s)" % (spec["_path"], fam, ", ".join(TEMPLATES)))
    return spec


def template_text(fam):
    return _read(os.path.join(TMPL_DIR, fam + ".c.tmpl"))


def template_ngen_default(fam):
    m = re.search(r"#ifndef NGEN\n#define NGEN (\d+)", template_text(fam))
    return int(m.group(1)) if m else None


def extra_defs(fam, name, var):
    """[描述] 研究变体自己的固件开关(变体字段 `extra_defs`,例 DSE 排序实验的 -DPROMPT64:63 个 token 的提示,
    量 T = 63 的预填充)。只许模板里真有的宏(按名字在模板正文里找),拼错的宏不会悄悄变成一个没用的 -D;
    放在映射和描述推出的宏之后,交付变体不写这个字段,宏串不变。"""
    out = []
    for x in var.get("extra_defs", []):
        m = re.match(r"-D([A-Za-z_]\w*)(=\S+)?$", x)
        if not m or not re.search(r"\b%s\b" % m.group(1), template_text(fam)):
            raise GenError("变体 %s 的 extra_defs %r 不是模板 %s 里有的宏" % (name, x, fam))
        out.append(x)
    return out


def variant_net(spec, var):
    return var.get("net", spec["net"])


def resolve(spec):
    """全部检查 + 每个变体的映射和宏。返回 [(清单名, 变体, 映射, 宏表)]。"""
    fam = spec["template"]
    out = []
    ngen_def = template_ngen_default(fam)
    ngen_flag = []
    if spec.get("ngen") is not None and ngen_def is not None and spec["ngen"] != ngen_def:
        ngen_flag = ["-DNGEN=%d" % spec["ngen"]]        # [描述] 生成长度和模板缺省不同时才写
    for name, var in spec["variants"].items():
        net_rel = variant_net(spec, var)
        got = classify(load_net(net_rel))
        if got != fam:
            raise GenError("%s 的结构对应的模板是 %s,规格写的是 %s" % (net_rel, got, fam))
        mp = dse_mapping(net_rel, var.get("weight_format"), var.get("fixed_hw"))
        defs = TEMPLATES[fam]["defs"](spec, var, mp, ngen_flag) + extra_defs(fam, name, var)
        hdr = var.get("layout_header", spec["layout_header"])
        if fam == "qwen2_decoder":
            hdr = var.get("layout_header") or qwen_mx(mp)[1] or hdr
        else:
            hdr = mx_layout(fam, var, mp)[0] or hdr
        check_dims(net_rel, fam, hdr)
        out.append((name, var, mp, defs))
    return out


def build_cmd(spec, name, var, defs):
    src = spec["source"]
    b = var.get("bin", src)
    cmd = "python3 %s %s && bash sdk/baremetal/build_qwen.sh %s '%s'" % (GEN_REL, spec["_path"], src, " ".join(defs))
    return cmd + (" %s" % b if b != src else "")


def render(spec, resolved=None):
    fam = spec["template"]
    resolved = resolved if resolved is not None else resolve(spec)
    t = template_text(fam)
    w = max(len(n) for n, _, _, _ in resolved)
    hdr = [
        "// GENERATED by %s from %s + %s -- DO NOT hand-edit." % (GEN_REL, spec["_path"], _rel(os.path.join(TMPL_DIR, fam + ".c.tmpl"))),
        "//   改固件逻辑改模板,改模型相关的值改规格,然后重新生成:python3 %s %s" % (GEN_REL, spec["_path"]),
        "//   模板由层表结构选出(%s);维度已和各变体的版图头文件核对;哪些来自描述 / 映射 / 模板见 docs/自动生成边界.md。"
        % ", ".join(sorted({variant_net(spec, v) for _, v, _, _ in resolved})),
        "//   各部署清单的编译宏(由 DSE 映射 models/dse_to_build.py build_config 推出,= 清单 firmware_build):",
    ]
    for n, var, mp, defs in resolved:
        hdr.append("//     %s -> build/%s.bin: %s" % (n.ljust(w), var.get("bin", spec["source"]), " ".join(defs)))
    fill = {
        "GENERATED_HEADER": "\n".join(hdr),
        "HOWTO": "// 怎么编:   先 python3 %s %s 生成本文件,再按部署清单的 firmware_build 编(WSL;各清单的宏见文件头)"
                 % (GEN_REL, spec["_path"]),
        "LAYOUT_HEADER": spec["layout_header"],
        "BANNER": spec["banner"],
        "DONE_TAG": spec["done_tag"],
    }
    fill.update(TEMPLATES[fam]["fill"](spec))
    for k, v in fill.items():
        t = t.replace("@@%s@@" % k, v)
    left = sorted(set(re.findall(r"@@([A-Z0-9_]+)@@", t)))
    if left:
        raise GenError("模板 %s 里还有没填的占位:%s" % (fam, ", ".join(left)))
    return t


def out_path(spec):
    return os.path.join(EX, spec["source"] + ".c")


def all_specs():
    return sorted(glob.glob(os.path.join(SPEC_DIR, "*.json")))


def main(argv):
    import argparse
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("spec", nargs="?")
    ap.add_argument("--all", action="store_true")
    ap.add_argument("-o", dest="out")
    ap.add_argument("--check", action="store_true")
    ap.add_argument("--defs")
    ap.add_argument("--build-cmd")
    ap.add_argument("--list", action="store_true", help="列出各变体的映射与宏")
    a = ap.parse_args(argv)
    specs = all_specs() if a.all else ([a.spec] if a.spec else [])
    if not specs:
        ap.error("给一份规格,或 --all")
    if a.out and len(specs) != 1:
        ap.error("-o 只能配一份规格")
    rc = 0
    for sp in specs:
        try:
            spec = load_spec(sp)
            res = resolve(spec)
            if a.defs or a.build_cmd:
                key = a.defs or a.build_cmd
                hit = [r for r in res if r[0] == key]
                if not hit:
                    raise GenError("%s 里没有变体 %s(有:%s)" % (spec["_path"], key, ", ".join(r[0] for r in res)))
                n, var, mp, defs = hit[0]
                print(" ".join(defs) if a.defs else build_cmd(spec, n, var, defs))
                continue
            if a.list:
                for n, var, mp, defs in res:
                    print("%s  %s -> %s\n    映射 %s\n    宏   %s" % (spec["_path"], n, var.get("bin", spec["source"]),
                                                              json.dumps(mp, ensure_ascii=False), " ".join(defs)))
                continue
            text = render(spec, res)
            dst = a.out or out_path(spec)
            if a.check:
                cur = _read(dst) if os.path.exists(dst) else None
                if cur == text:
                    print("OK    %s == %s 的输出" % (_rel(dst), spec["_path"]))
                else:
                    rc = 1
                    print("★FAIL %s 和 %s 的输出不同(%s)—— 改了模板 / 规格 / DSE 映射就重新生成;手改了 .c 就把改动挪进模板"
                          % (_rel(dst), spec["_path"], "文件不在" if cur is None else "内容不同"))
                continue
            io.open(dst, "w", encoding="utf-8", newline="\n").write(text)
            print("wrote %s  (%s, %d 个变体)" % (_rel(dst) if not a.out else dst, spec["template"], len(res)))
        except GenError as e:
            print("★%s: %s" % (sp, e), file=sys.stderr)
            rc = 1
    return rc


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
