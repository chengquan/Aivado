#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""dse_loto.py —— DSE 延迟 / 成本模型的留一硬件档交叉验证(leave-one-hardware-tier-out,LOTO;改进清单第 66 条,外部审稿 v1217 第 7 条)。

    python models/dse_loto.py                 # 全部:卷积常数的分档网格拟合(约 1 分钟)+ 延迟 LOTO 表 + 资源 LOTO 表
    python models/dse_loto.py --quick         # 卷积常数用登记的分档拟合(dse_loto_fits.json),不重跑网格
    python models/dse_loto.py --write-prereg  # 把重建要上板的新档的 LOTO 预测加进 dse_validation_prereg.json 的 loto_tier 段(只加一次)

为什么(外部审稿 v1217 第 7 条):留一工作负载(LOWO,dse_validation.py 第 5 节)拿掉的是工作负载,训练集和测试集仍共享同一个硬件档
(同一个阵列形状、同一档缓存、同一个读口),审稿人要「没见过的硬件配置」上的证据。

做法(和 LOWO 同一套拟合方法,只把「拿掉哪些测量」换成按硬件档):
  每个标定测量登记它在哪个硬件档上量的(TAGS:阵列、片上缓存、读通路宽、MX 行数、平台);一折 = 一个维度上的一个值,
  拿掉这个值上量的全部测量,按 dse_validation.py 第 2 节同一种方法重拟合每个常数,再预测这一档上量过的每个数。
  某个常数**只在这一档上有数**时,两种口径(定义同 LOWO):
    strict    —— 常数退回结构 / 理想值(dse_validation.FALLBACK;带宽 32 B/拍 = 256 位口峰值、固定开销 0),即 DSE 没见过这一档时会用的数;
    augmented —— 用别的档上量的同类测量补:64×32 拿掉时复用阵列的读带宽 CAL_CONV_BW_REUSE_T64 取 32×32 那一档拟合出的 CAL_CONV_BW_REUSE
                 (反之亦然);MX 8 行拿掉时 CAL_MX_CALL 用混合平台 1 行那颗 bit(zcu102_llm_mx.bit)的三段、Qwen MX 的 CPU 残差用
                 同一个工作负载 FP16 固件的残差。别的折没有可补的数,augmented = strict。
  做不了的折(诚实列出):FP16 阵列 16×16(全部 transformer 常数都只在这一档上标,拿掉后只剩 GPT-2 Tout 8 的三段投影,
  定不了注意力 / softmax / LN / MX 的任何一个)、读通路 256 位(全部标定都在 256 位上)。
  阵列 16×8 / 16×16 / 32×16 的 INT8 档只在已退役的 PL-DDR4 平台上量过(dse_validation.OLD_PLATFORM),绝对值不可比,这里按 LOTO 常数只看次序。

资源(verify_hwcost.py 那一套):基座常数(SoC 基座 = 整片 post-route − 加速器 OOC)按精度各用一颗整片 bit 反解;一折拿掉这一档的全部整片 bit,
  用剩下的整片 bit 反解基座,再预测这一档的整片 bit。每档自己的 OOC 综合保留(那是生成时就能跑的综合,不是实现 / 上板的测量);
  strict 另报「这一档连 OOC 都没有」时 DSE 的行为(LUT 退回粗模型,FF / BRAM 不出数)。

只读 dse.py(patched() 临时改模块常数);卷积网格的结果登记在 dse_loto_fits.json(--quick / --check 用)。
记录:docs/rtl-cleanup/2026-12-10-loto-extract.md。"""
import argparse
import contextlib
import io
import itertools
import json
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
sys.dont_write_bytecode = True
try:
    sys.stdout.reconfigure(encoding="utf-8", errors="replace")
except (AttributeError, ValueError):
    pass

import numpy as np  # noqa: E402

import dse_validation as V  # noqa: E402
from dse_validation import dse, vc, patched, pct  # noqa: E402

LOTO_FITS = os.path.join(HERE, "dse_loto_fits.json")
K1M, K512, K256, K128, K64 = 1 << 20, 1 << 19, 1 << 18, 1 << 17, 1 << 16
BUFN = {K1M: "1M", K512: "512K", K256: "256K", K128: "128K", K64: "64K"}

# ============================================================================================================
# 1. 每个标定测量在哪个硬件档上量的
# ============================================================================================================
#   arr:INT8 卷积阵列按 Tin×Tout 记(Tout 都是 32:"Tin64" = 64×32、"Tin32" = 32×32);FP16 阵列记 "Tout16" / "Tout8"。
#   buf:卷积权重缓存的有效档(= 固件切批的容量,DSE 的缓存档就是按它算的)。MobileNetV2 的交付固件按 128 KB 切批(verify_calib.CFG,
#        bit 本身是默认的 256 KB);ResNet-20 每层权重都装得下,64 KB / 128 KB / 256 KB 的 DSE 预测逐拍相同,按 bit 的缓存记。
#   rd:平台读通路宽;rows:MX 阵列行数(None = 不是 MX 测量);plat:ps = 纯 PS 平台,mixed = 已删的混合平台。
def _t(arr, buf=None, rd=256, rows=None, plat="ps"):
    return {"arr": arr, "buf": buf, "rd": rd, "rows": rows, "plat": plat}


CONV_SET_TAGS = {
    "R50 64x32 1MB": _t("Tin64", "1M"), "R50 32x32 256KB": _t("Tin32", "256K"), "VGG 32x32 256KB": _t("Tin32", "256K"),
    "VGG 64x32 1MB": _t("Tin64", "1M"), "VGG 64x32 512KB": _t("Tin64", "512K"),
    "MBv2 conv": _t("Tin32", "128K"), "R20 total": _t("Tin32", "256K"),
}
POOL_TAGS = {"vgg16": _t("Tin32", "256K"), "mobilenetv2": _t("Tin32", "128K"), "resnet50": _t("Tin64", "1M"),
             "resnet50_t32": _t("Tin32", "256K")}
DW_TAG = _t("Tin32", "128K")                                  # MobileNetV2 dw,唯一来源
LLM_TAG = _t("Tout16")                                        # 投影 / 注意力 / softmax / LN / 解码注意力(FP16 固件)
MX_TAG = _t("Tout16", rows=8)                                 # CAL_MX_CALL(Qwen MXINT8 三段,llm_mx_pso 8 行 256 位);
                                                              # 解码注意力的 MX 固件轮询、Qwen MX 的 CPU 残差同一颗 bit
UPSIZE_TAG = _t("Tout8")                                      # CAL_UPSIZE_L(GPT-2 Tout 8 解码)
GAIN_TAG = _t("Tout16", rd=512)                               # platform_only_gain(Qwen FP16 HP3 研究 bit:平台 512,GEMM 仍收 256)
#   MX 8 行拿掉时的 augmented 数据:混合平台 1 行的 zcu102_llm_mx.bit,全 MXINT8 的三段(docs/MX算子-设计与验证.md 表「板上结果」,万位取整);
#   注意力窗口里有 72 次偏置加,按纯 PS 拆分版量的窗口内额外拍数(verify_calib.MX_WIN_X)扣掉(近似,同 dse_validation 的 MX 512 点)
MX_1ROW_MIXED = {"attn": 1640000 - vc.MX_WIN_X["ma"], "ffn": 10200000 - vc.MX_WIN_X["mf"], "head": 4410000 - vc.MX_WIN_X["mh"]}

#   一折 = (维度, 值)。顺序就是报告的顺序。
FOLDS = [("arr", "Tin64"), ("arr", "Tin32"), ("arr", "Tout8"),
         ("buf", "1M"), ("buf", "512K"), ("buf", "256K"), ("buf", "128K"), ("buf", "64K"),
         ("rd", 512), ("rows", 8), ("rows", 1)]
FOLD_NAME = {("arr", "Tin64"): "INT8 阵列 64×32", ("arr", "Tin32"): "INT8 阵列 32×32", ("arr", "Tout8"): "FP16 阵列 8×8",
             ("buf", "1M"): "缓存 1 MB", ("buf", "512K"): "缓存 512 KB", ("buf", "256K"): "缓存 256 KB",
             ("buf", "128K"): "缓存 128 KB", ("buf", "64K"): "缓存 64 KB", ("rd", 512): "读通路 512 位",
             ("rows", 8): "MX 8 行", ("rows", 1): "MX 1 行"}
FOLD_EN = {("arr", "Tin64"): "INT8 array 64x32", ("arr", "Tin32"): "INT8 array 32x32", ("arr", "Tout8"): "FP16 array 8x8",
           ("buf", "1M"): "buffer 1 MB", ("buf", "512K"): "buffer 512 KB", ("buf", "256K"): "buffer 256 KB",
           ("buf", "128K"): "buffer 128 KB", ("buf", "64K"): "buffer 64 KB", ("rd", 512): "read path 512 b",
           ("rows", 8): "MX 8 rows", ("rows", 1): "MX 1 row"}
NOT_HELD = [("FP16 阵列 16×16(Tout16)", "全部 transformer 常数(投影 BW / EFF、注意力、softmax、LN 四个、MX、解码注意力)都只在这一档上标;"
             "拿掉后只剩 GPT-2 Tout 8 解码的三段投影,一个式子里 CAL_MTX_BW 和 CAL_UPSIZE_L 两个未知数,别的常数一个数都没有"),
            ("读通路 256 位", "全部标定测量都在 256 位读口上;拿掉后没有数据"),
            ("INT8 阵列 16×8 / 16×16 / 32×16", "只在已退役的 PL-DDR4 平台上量过(ResNet-20 卷积五档),绝对值不可比;下面只按各折常数看次序")]


def _hit(tag, fold):
    d, v = fold
    return tag.get(d) == v


# ============================================================================================================
# 2. 卷积常数:按折的网格拟合(目标和 dse_validation.ConvFitData.evaluate 相同,只是按测量名拿掉)
# ============================================================================================================
def conv_eval_ex(data, P, excl):
    whole, perl = [], []
    for nm, wl, bank, walls in data.sets:
        if nm in excl:
            continue
        p = bank.cycles(P)
        e = (p - walls) / walls
        whole.append(np.abs((p.sum(1) - walls.sum()) / walls.sum()))
        perl.append(np.abs(e).mean(1))
    for nm, wl, bank, meas, k in data.totals:
        if nm in excl:
            continue
        whole.append(np.abs((bank.cycles(P).sum(1) * k - meas) / meas))
    return 100 * (np.max(np.vstack(whole), 0) + 0.3 * np.mean(np.vstack(perl), 0))


def _conv_used(excl):
    """这一折剩下的数据里还用得到的复用带宽常数:五组逐层都复用激活(第 2 批起),Tin 64 的层只用 _T64、Tin 32 的只用 CAL_CONV_BW_REUSE;
    两个整网点(MobileNetV2、ResNet-20)不复用,哪个都不用。"""
    left = [nm for nm, *_ in V.CONV_SETS if nm not in excl]
    return {"CAL_CONV_BW_REUSE_T64": any(CONV_SET_TAGS[n]["arr"] == "Tin64" for n in left),
            "CAL_CONV_BW_REUSE": any(CONV_SET_TAGS[n]["arr"] == "Tin32" for n in left)}


def conv_grid_fit_ex(data, excl, chunk=6000):
    """→ (目标值, 常数 dict, 没约束的常数列表)。没约束的那一维不进网格(它不影响剩下的数据),先填现行值,由调用方按口径换。"""
    used = _conv_used(excl)
    free = [k for k, u in used.items() if not u]
    keys = [k for k in V.CONV_GRID if k not in free]
    axes = [V.CONV_GRID[k] for k in keys]
    best = (float("inf"), None)
    combos = itertools.product(*axes)
    while True:
        blk = list(itertools.islice(combos, chunk))
        if not blk:
            break
        arr = np.array(blk, float)
        P = {k: arr[:, i] for i, k in enumerate(keys)}
        for k in free:
            P[k] = np.full(len(blk), float(getattr(dse, k)))
        s = conv_eval_ex(data, P, excl)
        i = int(np.argmin(s))
        if s[i] < best[0]:
            best = (float(s[i]), {k: (float(arr[i, j]) if k not in ("CAL_CONV_SEG", "CAL_CONV_CALL") else int(arr[i, j]))
                                  for j, k in enumerate(keys)})
    p = dict(best[1])
    for k in free:
        p[k] = float(getattr(dse, k))
    return best[0], p, free


def conv_excl(fold):
    return frozenset(nm for nm, tg in CONV_SET_TAGS.items() if _hit(tg, fold))


def conv_fold_fits(data, quick=False):
    """{折: {"score", "params", "free"}};没拿掉任何卷积测量的折不拟合(用全数据那一折 dse_validation_fits.json 的 _all)。"""
    folds = [f for f in FOLDS if conv_excl(f)]
    if quick:
        reg = json.load(io.open(LOTO_FITS, encoding="utf-8"))["conv"]
        out = {}
        for f in folds:
            r = reg["%s=%s" % f]
            P = {k: np.array([v], float) for k, v in r["params"].items()}
            s = float(conv_eval_ex(data, P, conv_excl(f))[0])
            assert abs(s - r["score"]) < 1e-6, ("登记的分档卷积拟合和数据对不上,重跑 python models/dse_loto.py", f, s, r["score"])
            out[f] = r
        return out
    out = {}
    for f in folds:
        s, p, free = conv_grid_fit_ex(data, conv_excl(f))
        out[f] = {"score": s, "params": p, "free": free}
    json.dump({"_doc": "dse_loto.py 的分档卷积网格拟合(CONV_GRID,目标同 dse_validation.py 第 1 节);改了数据 / 网格 / 式子要重跑 python models/dse_loto.py",
               "conv": {"%s=%s" % f: v for f, v in out.items()}},
              io.open(LOTO_FITS, "w", encoding="utf-8", newline="\n"), ensure_ascii=False, indent=1)
    return out


# ============================================================================================================
# 3. 一折的全部常数
# ============================================================================================================
def _fit_pool(names):
    if not names:
        return V.FALLBACK["CAL_POOL_K"]
    need = []
    with patched(CAL_POOL_K=1.0):
        for n in names:
            need.append(vc.MEAS[n]["pool"] / V._vc_op(n, "pool"))
    return round(2.0 / (1.0 / min(need) + 1.0 / max(need)), 3)


def _fit_mx(meas):
    def errs(x):
        with patched(CAL_MX_CALL=int(round(x))):
            return [(V._mx_est(k) - meas[k]) / meas[k] for k in ("attn", "ffn", "head")]
    return min(range(0, 4001, 10), key=lambda c: max(abs(e) for e in errs(c)))


_CPU_ORIG = dse.cpu_per_token


def _cpu_rows8(mode):
    """MX 8 行拿掉时:层表里在 8 行 llm_mx_pso 上量的 MX 固件 CPU 残差 → strict 0 / augmented 同一模型 FP16 固件的残差。"""
    def f(model, assign=None):
        v, e = _CPU_ORIG(model, assign)
        if e is not None and dse._assign_uses_mx(assign) and "llm_mx_pso" in str(e.get("source", "")):
            if mode == "strict":
                return 0, None
            fp = (model.get("cpu_per_token") or {}).get("fp16") or {}
            return (int(fp["cycles"]), fp) if fp.get("cycles") is not None else (0, None)
        return v, e
    return f


@contextlib.contextmanager
def gain_patched(v):
    """platform_only_gain(平台 512、算子仍收 256 位时的 GEMM 权重流加成)临时改;None = 不动。"""
    g = dse.platform_registry()["platform"]["platform_only_gain"]
    old = dict(g)
    if v is not None:
        g["gemm_wt"] = v
    try:
        yield
    finally:
        g.clear()
        g.update(old)


_REFIT = {}


def _refit_all_cached(conv_all):
    k = json.dumps(conv_all, sort_keys=True)
    if k not in _REFIT:
        _REFIT[k] = V.refit_all(None, conv=conv_all)[0]
    return _REFIT[k]


def fold_constants(fold, mode, conv_fits, conv_all):
    """→ (dse 常数 dict(可带 cpu_per_token 函数), platform_only_gain 或 None, 说明 dict)。fold = None:全数据同法重拟合(refit)。"""
    c = dict(_refit_all_cached(conv_all))
    gain, note = None, {}
    if fold is None:
        return c, gain, note
    #   卷积
    if fold in conv_fits:
        r = conv_fits[fold]
        p = dict(r["params"])
        for k in r["free"]:
            if mode == "strict":
                p[k] = V.FALLBACK.get(k, 32.0)
                note[k] = "无数据 → 32(256 位口峰值)"
            else:
                twin = "CAL_CONV_BW_REUSE" if k == "CAL_CONV_BW_REUSE_T64" else "CAL_CONV_BW_REUSE_T64"
                p[k] = p[twin]
                note[k] = "无数据 → 取另一档的 %s = %g" % (twin, p[twin])
        c.update(p)
        note["conv"] = "网格重拟合,拿掉 %s(目标 %.2f)" % (", ".join(sorted(conv_excl(fold))), r["score"])
    #   池化 / depthwise
    pn = [n for n, tg in POOL_TAGS.items() if not _hit(tg, fold)]
    if len(pn) != len(POOL_TAGS):
        c["CAL_POOL_K"] = _fit_pool(pn)
        note["CAL_POOL_K"] = "%d 点 minimax" % len(pn) if pn else "无数据 → 1"
    if _hit(DW_TAG, fold):
        c["DW_BYTES_PER_CYC"] = V.FALLBACK["DW_BYTES_PER_CYC"]
        note["DW_BYTES_PER_CYC"] = "唯一来源 MobileNetV2 → 32(两种口径都没有别的 dw 数)"
    #   Tout 8:CAL_UPSIZE_L 唯一来源
    if _hit(UPSIZE_TAG, fold):
        c["CAL_UPSIZE_L"] = V.FALLBACK["CAL_UPSIZE_L"]
        note["CAL_UPSIZE_L"] = "唯一来源 GPT-2 Tout 8 → 0(别的档没有升宽转换器)"
    #   MX 8 行
    if _hit(MX_TAG, fold):
        if mode == "strict":
            c["CAL_MX_CALL"] = V.FALLBACK["CAL_MX_CALL"]
            note["CAL_MX_CALL"] = "无数据 → 0"
        else:
            c["CAL_MX_CALL"] = _fit_mx(MX_1ROW_MIXED)
            note["CAL_MX_CALL"] = "混合平台 1 行三段 minimax → %d" % c["CAL_MX_CALL"]
        c["CAL_DEC_MVM_CALL"] = int(round((V.QKAV_POLL["fp16"] - V.QKAV_BASE) / V.QKAV_CALLS))
        note["CAL_DEC_MVM_CALL"] = "只用 FP16 固件那次轮询 → %d" % c["CAL_DEC_MVM_CALL"]
        c["cpu_per_token"] = _cpu_rows8(mode)
        note["cpu_per_token"] = "Qwen MX 固件的 CPU 残差(8 行 bit 上量的)→ %s" % ("0" if mode == "strict" else "FP16 固件的残差")
    #   读通路 512
    if _hit(GAIN_TAG, fold):
        gain = 0.0
        note["platform_only_gain"] = "唯一来源 Qwen FP16 HP3(平台 512)→ 0"
    return c, gain, note


# ============================================================================================================
# 4. 评估点:每个点带硬件档
# ============================================================================================================
VC_TAGS = {
    "vgg16": _t("Tin32", "256K"), "mobilenetv2": _t("Tin32", "128K"), "resnet20": _t("Tin32", "256K"),
    "resnet50": _t("Tin64", "1M"), "resnet50_t32": _t("Tin32", "256K"),
    "deit_small": LLM_TAG, "qwen_decode": LLM_TAG, "gpt2_decode": LLM_TAG, "gemma_decode": LLM_TAG,
    "gpt2_prefill": LLM_TAG, "gemma_prefill": LLM_TAG, "gpt2_decode_t8": _t("Tout8"), "gpt2_prefill5_t8": _t("Tout8"),
}
EXTRA_TAGS = {("vgg16", 64, K1M): _t("Tin64", "1M"), ("vgg16", 64, K512): _t("Tin64", "512K"),
              ("vgg16", 32, K256): _t("Tin32", "256K"), ("vgg16", 32, K512): _t("Tin32", "512K"),
              ("resnet50", 64, K1M): _t("Tin64", "1M"), ("resnet50", 32, K256): _t("Tin32", "256K"),
              ("resnet50", 32, K512): _t("Tin32", "512K"), ("resnet20", 32, K64): _t("Tin32", "64K"),
              ("resnet20", 32, K256): _t("Tin32", "256K")}
#   LLM 整 token / 首 token 的点(dse_validation.RANK_CASES 的 Qwen / GPT-2 组,主机墙钟或片上 TTFT_RAW):(标签, 模型, HW 键, 测量量, 来源, 档)
RANK_HW_TAGS = {"q_fp16_256": LLM_TAG, "q_mx8_256": _t("Tout16", rows=8), "q_mx1_256": _t("Tout16", rows=1),
                "q_mx8_512": _t("Tout16", rd=512, rows=8), "t8_fp16_256": _t("Tout8"), "t16_fp16_256": LLM_TAG}


def eval_points():
    """[(工作负载, 标签, 种类, 板上, 预测函数, 档, 进过哪个拟合)];种类 op / whole / modeled / ttft(片上 / 主机首 token,DSE 不建模 CPU 那段)/ delta。"""
    out = []
    for wl, lab, kind, m, f, role in V.points():
        nm = lab.split("/")[0].split(" ")[0]
        if lab.startswith("qwen_mx256"):
            tg = _t("Tout16", rows=8)
        elif lab.startswith("qwen_mx512"):
            tg = _t("Tout16", rd=512, rows=8)
        elif lab.startswith("qwen_mxfp4"):
            tg = _t("Tout16", rows=1, plat="mixed")
        elif "(12-08)" in lab:
            ex = [e for e in V.EXTRA_CNN if e[2] == nm and lab.endswith(e[1])][0]
            tg = EXTRA_TAGS[(nm, ex[4], ex[5])]
        else:
            tg = VC_TAGS[nm]
        out.append((wl, lab, kind, m, f, tg, role))
    ttft = {}
    for name, wl, model, kind, cands in V.RANK_CASES:
        if wl not in ("Qwen", "GPT-2"):
            continue
        for lab, hk, src in cands:
            m, _ = V._meas_of(src, kind)
            k2 = "whole" if kind == "decode" else "ttft"
            fn = (lambda mo=model, h=hk, kd=kind: V.pred_for(mo, V.HW[h], kd))
            out.append((wl, "%s %s [%s]" % (model, lab, kind), k2, m, fn, RANK_HW_TAGS[hk], "rank"))
            if kind == "ttft_host":
                ttft[hk] = (m, fn)
    #   MX 1 行 − 8 行的首 token 差值(同一份固件、同一颗 bit 的两个行数;CPU 那段两边一样,差值里只剩 DSE 建模的部分)
    (m1, f1), (m8, f8) = ttft["q_mx1_256"], ttft["q_mx8_256"]
    for rows in (1, 8):
        out.append(("Qwen", "qwen05b TTFT 1 行 − 8 行(差值)", "delta", m1 - m8, (lambda a=f1, b=f8: a() - b()),
                    _t("Tout16", rows=rows), "rank"))
    return out


def predict(pts, consts, gain):
    V._UB_CACHE.clear()
    with patched(**consts), gain_patched(gain):
        r = [f() for _, _, _, _, f, _, _ in pts]
    V._UB_CACHE.clear()
    return r


def run_latency(conv_fits, conv_all):
    """→ (基准 {current, refit: [预测]}, 全部点, {折: (点下标, {strict, augmented: 预测}, {口径: 说明})})。"""
    P = eval_points()
    cur = V.current_constants()
    allc, g0, _ = fold_constants(None, "strict", conv_fits, conv_all)
    out = {}
    for fold in FOLDS:
        idx = [i for i, p in enumerate(P) if _hit(p[5], fold)]
        res, notes = {}, {}
        for mode in ("strict", "augmented"):
            c, g, n = fold_constants(fold, mode, conv_fits, conv_all)
            res[mode] = predict([P[i] for i in idx], c, g)
            notes[mode] = n
        res["current"] = predict([P[i] for i in idx], cur, None)
        res["refit"] = predict([P[i] for i in idx], allc, g0)
        out[fold] = (idx, res, notes)
    return P, out


def summarize(P, res):
    """→ {折: {种类: {口径: (n, 平均, 最大)}}},另给 overall(按 点 × 折 计)。ttft 绝对值单列,不进 whole / op 的统计。"""
    S, allr = {}, {}
    for fold, (idx, r, _) in res.items():
        S[fold] = {}
        for kind in ("op", "whole", "modeled", "ttft", "delta"):
            ii = [j for j, i in enumerate(idx) if P[i][2] == kind]
            if not ii:
                continue
            S[fold][kind] = {}
            for mode in ("current", "refit", "strict", "augmented"):
                e = [abs(pct(r[mode][j], P[idx[j]][3])) for j in ii]
                S[fold][kind][mode] = (len(e), sum(e) / len(e), max(e))
                allr.setdefault((kind, mode), []).extend(e)
    S["overall"] = {k: (len(v), sum(v) / len(v), max(v)) for k, v in allr.items()}
    return S


def print_latency(P, res, S, conv_fits):
    print("=" * 118)
    print("一、留一硬件档(LOTO):拿掉一个硬件档上量的全部测量,按 LOWO 同一方法重拟合,预测这一档上量过的每个数")
    print("   列:current = dse.py 现行常数;refit = 同法全数据重拟合(样本内);strict / augmented = 这一折(定义见文件头)")
    for fold in FOLDS:
        idx, r, notes = res[fold]
        print("-" * 118)
        print("【%s】 拿掉的标定测量:%s" % (FOLD_NAME[fold], _excl_desc(fold)))
        for mode in ("strict", "augmented"):
            n = notes[mode]
            if n:
                print("   %-9s %s" % (mode, ";".join("%s %s" % (k.replace("CAL_", ""), v) for k, v in n.items() if k != "conv")))
        if fold in conv_fits:
            print("   卷积常数:%s" % _fmt_conv(conv_fits[fold]["params"]))
        print("   %-50s %-7s %13s | %8s %8s %8s %8s | %s" % ("点", "种类", "板上", "current", "refit", "strict", "augment", "进过哪个拟合"))
        for j, i in enumerate(idx):
            wl, lab, kind, m, _, tg, role = P[i]
            e = [pct(r[k][j], m) for k in ("current", "refit", "strict", "augmented")]
            print("   %-50s %-7s %13s | %+7.1f%% %+7.1f%% %+7.1f%% %+7.1f%% | %s" % (
                lab[:50], kind, f"{int(m):,}", *e, role or "留出"))
        for kind, d in S[fold].items():
            print("   %-8s %2d 点  |误差| 平均 / 最大:%s" % (kind, d["strict"][0], "   ".join(
                "%s %.1f / %.1f%%" % (k, d[k][1], d[k][2]) for k in ("current", "refit", "strict", "augmented"))))
    print("-" * 118)
    print("汇总(点 × 折;一个点在它所在的每个维度的折里各算一次):")
    for kind in ("whole", "modeled", "op", "delta", "ttft"):
        if ("%s" % kind, "strict") not in S["overall"]:
            continue
        print("   %-8s %s" % (kind, "   ".join("%s %d 点 %.1f / %.1f%%" % (
            m, S["overall"][(kind, m)][0], S["overall"][(kind, m)][1], S["overall"][(kind, m)][2])
            for m in ("current", "refit", "strict", "augmented"))))
    print("   ttft = 首 token 的绝对值:DSE 的预填充只算层表里的算子(RoPE、KV 写回等 CPU 活不在里面),不进上面几行,只看 delta(1 行 − 8 行)")
    print("做不了的折:")
    for a, b in NOT_HELD:
        print("   - %s:%s" % (a, b))


def _excl_desc(fold):
    items = sorted(conv_excl(fold))
    items += ["pool:" + n for n, tg in POOL_TAGS.items() if _hit(tg, fold)]
    if _hit(DW_TAG, fold):
        items.append("dw:mobilenetv2")
    if _hit(UPSIZE_TAG, fold):
        items.append("GPT-2 Tout 8 解码三段(CAL_UPSIZE_L)")
    if _hit(MX_TAG, fold):
        items.append("Qwen MXINT8 三段(CAL_MX_CALL)、MX 固件的注意力轮询、Qwen MX 的 CPU 残差")
    if _hit(GAIN_TAG, fold):
        items.append("Qwen FP16 HP3(platform_only_gain)")
    return ", ".join(items) if items else "无(这一档上没有任何标定测量,LOTO = 全数据重拟合)"


def _fmt_conv(p):
    return ", ".join("%s %g" % (k.replace("CAL_CONV_", ""), p[k]) for k in V.CONV_KEYS)


# ---- 旧平台的 16×8 … 64×32(只看次序):各折常数下 ResNet-20 卷积五档、VGG-16 三档的 τ ----
def run_old_platform(conv_fits, conv_all):
    out = {}
    for fold in (("arr", "Tin64"), ("arr", "Tin32")):
        for mode in ("strict", "augmented"):
            c, g, _ = fold_constants(fold, mode, conv_fits, conv_all)
            V._UB_CACHE.clear()
            with patched(**c), gain_patched(g):
                rs = V.run_old_platform()[:2]
            out[(fold, mode)] = [(n, s["tau"], s["D"], rows[s["h_pred"]][0], rows[s["h_meas"]][0]) for n, rows, s in rs]
    V._UB_CACHE.clear()
    return out


# ============================================================================================================
# 5. 资源(verify_hwcost.py 的整片 bit):按档拿掉整片 bit 反解基座,再预测这一档
# ============================================================================================================
def _hw():
    import verify_hwcost as H
    return H


RES_K = ("lut", "ff", "dsp", "bram36")


def _base_from(bits):
    """用这几颗整片 bit 反解 int8 基座(整片 − 同宏集的加速器 OOC;几颗时取平均)。"""
    H = _hw()
    rows = [r for r in H.PS_FULL if r[0] in bits]
    vs = []
    for b, _m, prec, tout, tin, extra, role, full in rows:
        acc = H.PS_OOC[(prec, tout, tin, extra)][1]
        vs.append([f - a for f, a in zip(full, acc)])
    return [sum(x) / len(x) for x in zip(*vs)]


def _int8_bits():
    """(bit, 批, Tin, 额外算子, 缓存 / None, 实测) —— 12-06 那批 + 现行交付那批的 INT8 整片。"""
    H = _hw()
    out = [(b, "12-06", tin, extra, None, meas) for b, _m, prec, tout, tin, extra, role, meas in H.PS_FULL if prec == "int8"]
    out += [(b, "现行", tin, extra, buf, meas) for b, _m, prec, tout, tin, extra, buf, meas in H.CUR_FULL if prec == "int8"]
    return out


def _est_int8(tin, extra, buf, base):
    """dse 的估算,基座换成 base(LUT / FF / DSP / BRAM)。"""
    lut0, res0 = dse.CAL_SOC_BASE_LUT["int8"], dict(dse.CAL_SOC_BASE_RES["int8"])
    dse.CAL_SOC_BASE_LUT["int8"] = base[0]
    dse.CAL_SOC_BASE_RES["int8"] = {"ff": base[1], "dsp": base[2], "bram36": base[3]}
    try:
        est = dict(dse.soc_resources_calibrated("int8", 32, tin, extra_ops=extra))
        if buf is not None:
            net = json.load(io.open(os.path.join(HERE, "nets", "resnet20.json"), encoding="utf-8"))
            est["bram36"] = dse.soc_bram_cost(net, 32, tin, buf)
    finally:
        dse.CAL_SOC_BASE_LUT["int8"] = lut0
        dse.CAL_SOC_BASE_RES["int8"] = res0
    return est


def _coarse_lut(tin):
    """这一档没有 OOC 时 DSE 的 LUT:标定区间插值要两档,拿掉一档就只剩粗模型(dse.soc_lut_cost 的旧式;它按方阵 Tout² 算,不看 Tin)。"""
    return dse.SOC_BASE_LUT + dse.OP_BASE_LUT["int8"] + 32 * 32 * dse.PE_LUT["int8"]


def run_resources():
    """→ [(折, bit, 批, {口径: 估算 dict 或 None}, 实测)]。"""
    H = _hw()
    out = []
    cal = {"Tin32": ["cnn_pso_p64"], "Tin64": ["cnn_pso_p32"]}       # 拿掉这一档后剩下的、有同宏集 OOC 的整片 bit
    for arr, tin in (("Tin32", 32), ("Tin64", 64)):
        base = _base_from(cal[arr])
        for b, batch, t, extra, buf, meas in _int8_bits():
            if t != tin:
                continue
            e = _est_int8(t, extra, buf, base)
            strict = {"lut": _coarse_lut(t), "ff": None, "dsp": float(dse.soc_dsp_cost_prec("int8", 32, t)), "bram36": None}
            out.append((("arr", arr), b, batch, {"strict": e, "augmented": e, "no_ooc": strict}, meas))
    #   MX 8 行:每行面积是 8 行和 1 行两颗整片之差 / 7 → 拿掉 8 行时 strict 没有每行面积(DSE 不给 8 行出数),
    #   augmented 用单独综合 1 / 8 行的 OOC 差(LUT / DSP / BRAM;OOC 那次没记 FF,FF 按 0 行增量)
    reg = dse.precision_registry()["engines"]["mx"]
    t1 = [t for t in reg["tiers"] if t.get("rows") == 1 and t.get("mask") is None][0]
    pr_ooc = {"lut": (28400 - 7677) / 7.0, "ff": 0.0, "dsp": (513 - 65) / 7.0, "bram36": (64 - 8) / 7.0}
    fp = dse.soc_resources_calibrated("fp16", 16, 16)
    meas8 = [r for r in H.CUR_FULL if r[0] == "llm_mx_pso"][0][-1]
    e8 = {k: fp[k] + t1["area"][k] + 7 * pr_ooc[k] for k in RES_K}
    out.append((("rows", 8), "llm_mx_pso(8 行)", "现行", {"strict": None, "augmented": e8}, meas8))
    #   MX 1 行:1 行的面积来自 OOC 扫描 mx_t16i16_b0,不用 1 行那颗整片 → 拿掉 1 行整片不改它的预测(= verify_hwcost 的留出数)
    meas1 = [r for r in H.PS_FULL if r[0] == "llm_mx_pso"][0][-1]
    e1 = {k: fp[k] + t1["area"][k] for k in RES_K}
    out.append((("rows", 1), "llm_mx_pso(1 行)", "12-06", {"strict": e1, "augmented": e1}, meas1))
    #   读通路 512(MX 8 行):extra_area 是 512 / 256 两颗整片之差 → 拿掉 512 整片后 DSE 不给 MX 512 出面积(strict 无数);
    #   augmented = 平台 512 的估计 area_512(一条 256 位链实测 × 2 + FIFO 估计,不含第二份乘加)
    a512 = dse.platform_registry()["platform"]["area_512"]
    m512 = (216170, 119593, 1569, 362.0)       # zcu102_llm_mx512_pso post-route(precision_formats.json engines.mx.rd_dw.src)
    e512 = {k: meas8[i] + (a512[k] or 0) for i, k in enumerate(RES_K)}
    out.append((("rd", 512), "llm_mx512_pso(8 行 512)", "12-09", {"strict": None, "augmented": e512}, m512))
    return out


def print_resources(rows):
    print("=" * 118)
    print("二、资源的留一硬件档(整片 post-route;误差 = 估 − 实)")
    print("   阵列折:strict = augmented = 拿掉这一档的全部整片 bit 后反解基座(这一档自己的 OOC 综合保留);no_ooc = 这一档连 OOC 都没有时 DSE 的行为")
    print("   MX 8 行:strict 不出数(每行面积只来自 8 行整片),augmented = 单独综合 1 / 8 行的 OOC 差(FF 没记,按 0);"
          "读通路 512:strict 不出数,augmented = 8 行 256 位整片 + 平台 512 的估计 area_512")
    S = {}
    for fold, b, batch, est, meas in rows:
        for mode in ("strict", "augmented", "no_ooc"):
            if mode not in est:
                continue
            e = est[mode]
            if e is None:
                print("   %-14s %-24s %-5s %-6s  不出数(DSE 不外推)" % (FOLD_NAME[fold], b, batch, mode))
                continue
            errs = [None if e[k] is None else pct(e[k], m) for k, m in zip(RES_K, meas)]
            ce = None if None in errs else pct(dse.luteq(**e), dse.luteq(*meas))
            print("   %-14s %-24s %-5s %-6s  LUT %s  FF %s  DSP %s  BRAM %s  C_LUTeq %s" % (
                FOLD_NAME[fold], b, batch, mode, *[("%+7.2f%%" % x) if x is not None else "   不出数" for x in errs],
                ("%+6.2f%%" % ce) if ce is not None else "不出数"))
            for k, x in zip(RES_K + ("luteq",), errs + [ce]):
                if x is not None:
                    S.setdefault((fold, mode, k), []).append(abs(x))
    return S


# ============================================================================================================
# 6. 事先登记:统一重建 / 排序实验里第一次上板的配置,按它所在每个**量过的**硬件档的折给 LOTO 预测
# ============================================================================================================
LOTO_TAG = "loto_tier"


def _entry_tags(hw):
    if "Tin" in hw and hw.get("fmt") in ("int8", "int4w"):
        return _t("Tin64" if hw["Tin"] == 64 else "Tin32", BUFN.get(hw.get("buf")), hw.get("rd", 256))
    return _t("Tout%d" % hw["Tout"], None, hw.get("rd", 256), hw.get("rows"))


def _new_dims(hw):
    """这一条配置里,在任何标定 / 留出测量里都没出现过的硬件档(新档)。"""
    out = []
    if hw.get("fmt") == "int4w":
        out.append("INT4 卷积权重")
    if hw.get("conv_wt", 256) == 512 and hw.get("fmt") in ("int8", "int4w"):
        out.append("卷积权重装载 512")
    if hw.get("gemm_rows", 1) == 2:
        out.append("GEMM 一拍两行(512)")
    if hw.get("rows") in (2, 4):
        out.append("MX %d 行(MX_CHUNK 模拟)" % hw["rows"])
    return out


def loto_prereg_rows():
    """(组, 步骤, 模型, 硬件, 测量量);重建清单(RUN_PLAN + 首 token)里新建的 bit,和排序实验里不在 RUN_PLAN 的、新 bit 或固件模拟的候选。"""
    rows, seen = [], set()
    for g, step, man, bit, st, model, hw, kind, role in V.plan_rows():
        if st.startswith("有"):
            continue
        rows.append((g, step, model, hw, kind))
        seen.add((step, kind))
    for g, step, man, fw, bit, st, model, hw, kind, role, chunk in V.RANK_PLAN:
        if st == V._EX or role != "cand" or (step, kind) in seen:
            continue
        rows.append(("rank " + g, step, model, hw, kind))
        seen.add((step, kind))
    return rows


def _pred_entry(model, hw, kind):
    return V.rank_pred(model, hw, kind)


def compute_loto_prereg(conv_fits, conv_all):
    rows = loto_prereg_rows()
    consts = {"refit": fold_constants(None, "strict", conv_fits, conv_all)}
    for fold in FOLDS:
        for mode in ("strict", "augmented"):
            consts[(fold, mode)] = fold_constants(fold, mode, conv_fits, conv_all)
    ent = []
    for g, step, model, hw, kind in rows:
        tg = _entry_tags(hw)
        ent.append({"group": g, "step": step, "model": model, "hw": hw, "kind": kind, "new_tiers": _new_dims(hw),
                    "refit": None, "folds": {"%s=%s" % f: {} for f in FOLDS if _hit(tg, f)}})
    #   外层按常数套(同一套常数下 unified_best 的缓存可以共用),内层按条
    for key, (c, gn, _) in consts.items():
        need = [(e, r) for e, r in zip(ent, rows) if key == "refit" or "%s=%s" % key[0] in e["folds"]]
        if not need:
            continue
        V._UB_CACHE.clear()
        with patched(**c), gain_patched(gn):
            for e, (g, step, model, hw, kind) in need:
                v = round(_pred_entry(model, hw, kind), 1)
                if key == "refit":
                    e["refit"] = v
                else:
                    e["folds"]["%s=%s" % key[0]][key[1]] = v
        V._UB_CACHE.clear()
    cj = {}
    for k, (c, gn, note) in consts.items():
        key = "refit" if k == "refit" else "%s=%s/%s" % (k[0][0], k[0][1], k[1])
        cj[key] = {kk: (("fn:" + note.get("cpu_per_token", "")) if kk == "cpu_per_token" else float(v)) for kk, v in sorted(c.items())}
        cj[key]["platform_only_gain.gemm_wt"] = (float(dse.platform_registry()["platform"]["platform_only_gain"]["gemm_wt"])
                                                 if gn is None else gn)
    return ent, cj


def load_loto_prereg():
    if not os.path.isfile(V.PREREG_JSON):
        return None
    return json.load(io.open(V.PREREG_JSON, encoding="utf-8")).get(LOTO_TAG)


def write_loto_prereg(conv_fits, conv_all):
    d = json.load(io.open(V.PREREG_JSON, encoding="utf-8"))
    if d.get(LOTO_TAG):
        print("   %s 里已经有 %s 段,不重写(事先登记)" % (os.path.basename(V.PREREG_JSON), LOTO_TAG))
        return
    ent, cj = compute_loto_prereg(conv_fits, conv_all)
    d[LOTO_TAG] = {
        "_doc": "留一硬件档(LOTO)的事先登记(改进清单第 66 条,外部审稿 v1217 第 7 条):统一重建 / 排序实验里第一次上板的每个配置,"
                "refit = 同法全数据重拟合的常数(新档上没有任何测量,所以这就是它的 LOTO 预测);folds = 它所在的每个**量过的**硬件档"
                "(维度=值)拿掉之后重拟合的常数,strict / augmented 两种口径(定义见 models/dse_loto.py 文件头);new_tiers = 这一条用到的、"
                "从没量过的硬件档。models/dse_loto.py --write-prereg 在新 bit 建出来之前写的,之后不要重写。"
                "记录:docs/rtl-cleanup/2026-12-10-loto-extract.md。",
        "folds": ["%s=%s" % f for f in FOLDS], "constants": cj, "entries": ent}
    json.dump(d, io.open(V.PREREG_JSON, "w", encoding="utf-8", newline="\n"), ensure_ascii=False, indent=1)
    print("   写了 %s 的 %s 段(%d 条)" % (os.path.basename(V.PREREG_JSON), LOTO_TAG, len(ent)))


def loto_prereg_diff(reg, now):
    d = []
    for a, b in zip(reg, now):
        if a["step"] != b["step"] or a["kind"] != b["kind"]:
            d.append((a["step"], b["step"]))
            continue
        if abs(a["refit"] - b["refit"]) > 0.5:
            d.append((a["step"], "refit", a["refit"], b["refit"]))
        for f, v in a["folds"].items():
            for mode in ("strict", "augmented"):
                if abs(v[mode] - b["folds"].get(f, {}).get(mode, -1)) > 0.5:
                    d.append((a["step"], f, mode, v[mode], b["folds"].get(f, {}).get(mode)))
    if len(reg) != len(now):
        d.append(("(条数)", len(reg), len(now)))
    return d


def check_loto(data):
    """dse_validation.py --check 调:① 登记的分档卷积拟合和数据对得上;② prereg 的 loto_tier 段在、条数 / 步骤和 loto_prereg_rows 一致、
    每条的折 = 它所在的量过的档;③ 整段重算,不同只警告(常数改过时登记的数不跟着改)。→ (条数, 折数, 差异列表)"""
    conv_fits = conv_fold_fits(data, quick=True)
    conv_all = V.conv_fits(data, quick=True)[0][None]
    sec = load_loto_prereg()
    assert sec and sec.get("entries"), "dse_validation_prereg.json 缺 loto_tier 段(python models/dse_loto.py --write-prereg)"
    reg = sec["entries"]
    rows = loto_prereg_rows()
    assert [(e["step"], e["kind"]) for e in reg] == [(r[1], r[4]) for r in rows], "loto_tier 段的步骤和 loto_prereg_rows() 对不上"
    bad = [e["step"] for e, r in zip(reg, rows)
           if sorted(e["folds"]) != sorted("%s=%s" % f for f in FOLDS if _hit(_entry_tags(r[3]), f))
           or any(set(v) != {"strict", "augmented"} for v in e["folds"].values())]
    assert not bad, ("这些条的折 / 口径不全", bad)
    now, _ = compute_loto_prereg(conv_fits, conv_all)
    return len(reg), sum(len(e["folds"]) for e in reg), loto_prereg_diff(reg, now)


# ============================================================================================================
# 7. 入口
# ============================================================================================================
def main():
    ap = argparse.ArgumentParser(description="DSE 模型的留一硬件档交叉验证(LOTO)")
    ap.add_argument("--quick", action="store_true", help="卷积常数用登记的分档拟合(dse_loto_fits.json)")
    ap.add_argument("--write-prereg", action="store_true", help="把新档的 LOTO 预测加进 dse_validation_prereg.json 的 loto_tier 段(只加一次)")
    ap.add_argument("--json", default=None, help="把延迟 / 资源的汇总写成 JSON(记录文档用)")
    a = ap.parse_args()
    data = V.ConvFitData()
    conv_all = V.conv_fits(data, quick=True)[0][None]
    conv_fits = conv_fold_fits(data, quick=a.quick)
    if a.write_prereg:
        write_loto_prereg(conv_fits, conv_all)
        return 0
    P, res = run_latency(conv_fits, conv_all)
    S = summarize(P, res)
    print_latency(P, res, S, conv_fits)
    old = run_old_platform(conv_fits, conv_all)
    print("-" * 118)
    print("旧平台(PL-DDR4)的阵列档,只看次序(τ / 逆序 / 预测最优 vs 实测最优):")
    for (fold, mode), rs in old.items():
        print("   %s %-9s %s" % (FOLD_NAME[fold], mode, ";".join("%s τ %+.2f 逆序 %d 预测最优 %s / 实测最优 %s" % r for r in rs)))
    rr = run_resources()
    RS = print_resources(rr)
    sec = load_loto_prereg()
    if sec:
        d = loto_prereg_diff(sec["entries"], compute_loto_prereg(conv_fits, conv_all)[0])
        print("登记的 loto_tier 段 %d 条和现算的%s" % (len(sec["entries"]), "一致" if not d else "有 %d 处不同:%s" % (len(d), d[:4])))
    if a.json:
        js = {"latency": {("%s=%s" % k if isinstance(k, tuple) else k): {
            (kk if isinstance(kk, str) else "%s/%s" % kk): v for kk, v in d.items()} for k, d in S.items()},
              "resources": {"%s=%s|%s|%s" % (k[0][0], k[0][1], k[1], k[2]): (len(v), max(v)) for k, v in RS.items()},
              "points": [{"fold": "%s=%s" % f, "label": P[i][1], "kind": P[i][2], "meas": P[i][3],
                          **{m: res[f][1][m][j] for m in ("current", "refit", "strict", "augmented")}}
                         for f in FOLDS for j, i in enumerate(res[f][0])]}
        json.dump(js, io.open(a.json, "w", encoding="utf-8"), ensure_ascii=False, indent=1, default=str)
    return 0


if __name__ == "__main__":
    sys.exit(main())
