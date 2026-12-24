#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""dse_validation.py —— DSE 延迟模型的标定 / 留出划分、留一工作负载交叉验证、候选排序与选择遗憾(selection regret)。

    python models/dse_validation.py                  # 全部四节(卷积常数的网格拟合要 1 ~ 3 分钟)
    python models/dse_validation.py --section prov   # 只出:每个常数由哪些测量定 / 论文里每个误差点是不是标定点
    python models/dse_validation.py --section cv     # 只出:留一工作负载交叉验证(LOWO)
    python models/dse_validation.py --section rank   # 只出:同一工作负载、同一平台上量过 ≥ 2 套硬件的排序和遗憾
    python models/dse_validation.py --section plan   # 只出:统一重建之后要跑的板上清单和 DSE 事先登记的预测
    python models/dse_validation.py --board-logs DIR # 重建之后:读 DIR 里的 board_<步骤>.txt,把新点并进排序 / 留出表
    python models/dse_validation.py --quick          # 不跑网格(卷积常数用登记的拟合结果 dse_validation_fits.json)
    python models/dse_validation.py --check          # check_all 的 dse-valid:只核数,不印大表
    python models/dse_validation.py --section plan --write-prereg   # 把事先登记的预测写进 dse_validation_prereg.json(bit 建出来之前才该做)
    python models/dse_validation.py --write-rank-prereg             # 排序实验(第 9 节 RANK_PLAN)的预测加进同一个文件的 ranking 段(只加一次)
    python models/dse_loto.py [--quick]                              # 留一硬件档(LOTO,改进清单第 66 条);--write-prereg 加 loto_tier 段(只加一次)

为什么要有它(TCAD 审稿意见,2026-12-10):论文 FPGA 的延迟误差 0.6 ~ 5.8%、成本误差 0.03 ~ 0.9% 都是在标定用过的配置上量的;
  非选中的 CNN 候选一部分是旧的 PL-DDR4 平台上量的;要求给出留出验证和
      regret = T_meas(h_DSE) / min_{h ∈ 量过的集合} T_meas(h) − 1,
  以及「预测的最优是不是实测的最优」「非选中的候选是怎么挑的」。

做法(细节和结果:docs/rtl-cleanup/2026-12-10-dse-validation.md):
  1. 每个标定常数登记它的数据(哪个工作负载、哪颗 bit、哪个日志)和拟合方法(PROVENANCE);
  2. 留一工作负载(LOWO):把一个工作负载的全部测量拿掉,按文档里同一种方法重拟合每个常数,再预测被拿掉的那个工作负载。
     某个常数只有被拿掉的那个工作负载这一个来源时,两种口径都给:
       strict    —— 常数退回结构 / 理想值(效率 1、带宽 32 B/拍 = 256 位口峰值、固定开销 0、比例系数 1),即「没有板上数时 DSE 会用的数」;
       augmented —— 用同一平台上同类算子、原来没进拟合的测量(GPT-2 / Gemma 的投影、GPT-2 预填充的注意力)按同一目标重拟合。
     逐元素引擎的四个常数来自单次调用的微基准(ELEMBENCH,84 个合成形状),不属于任何工作负载,各折都不动;
     CAL_GLUE_FRAC(0.08)、CAL_CONV_SEG_HIDE(1.3)是手定的,各折都不动(PROVENANCE 里写明)。
  3. 排序与遗憾:同一工作负载、同一平台(纯 PS)上量过的每一组硬件配置,DSE 预测 vs 实测的两两次序、Kendall τ、遗憾;
     PL-DDR4 / 混合平台上的旧候选单列,不并进纯 PS 的统计。
  4. 重建之后:RUN_PLAN 列出统一重建产生的 bit / 清单各量什么、和谁配对;PREREG 是这些配置的 DSE 预测,在 bit 建出来之前算好、入库。
  5. 硬件排序实验(第 9 节,改进清单第 53 条):VGG-16 / DeiT-S / GPT-2 各约 10 个候选(含 DSE 预测最前的几档)的预测和名次,
     上板后算 Spearman ρ、两两逆序率、top-k 命中、实测遗憾;上板步骤是 run_all_manifests.ps1 -Ranking。

只读 dse.py(用 patched() 临时改模块常数,退出时还原);板上数从仓库里的日志读,读不到就停。"""
import argparse
import contextlib
import io
import itertools
import json
import math
import os
import re
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
sys.path.insert(0, HERE)
sys.dont_write_bytecode = True
try:
    sys.stdout.reconfigure(encoding="utf-8", errors="replace")
except (AttributeError, ValueError):
    pass

import numpy as np  # noqa: E402

os.environ["DSE_RAW"] = ""
import dse  # noqa: E402
import verify_calib as vc  # noqa: E402

assert dse.CALIB_ON
BOARD = os.path.join(ROOT, "formal", "board")


def _read(rel):
    p = os.path.join(BOARD, rel)
    if not os.path.exists(p):
        raise SystemExit("缺板上日志:%s" % p)
    return io.open(p, encoding="utf-8-sig", errors="replace").read()


def pct(e, m):
    return 100.0 * (e - m) / m


@contextlib.contextmanager
def patched(**kv):
    """临时改 dse 模块的常数(名字不带 dse. 前缀),退出时还原。"""
    old = {k: getattr(dse, k) for k in kv}
    for k, v in kv.items():
        setattr(dse, k, v)
    try:
        yield
    finally:
        for k, v in old.items():
            setattr(dse, k, v)


# ============================================================================================================
# 0. 板上日志的解析
# ============================================================================================================
def tclkraw(txt):
    m = re.search(r"TCLKRAW tot_cyc=(\d+) conv_cyc=(\d+) pool_cyc=(\d+) (?:dw_cyc=(\d+) )?NRUN=(\d+)", txt)
    if not m:
        return None
    n = int(m.group(5))
    return {"tot": int(m.group(1)) / n, "conv": int(m.group(2)) / n, "pool": int(m.group(3)) / n,
            "dw": (int(m.group(4)) / n) if m.group(4) else None, "nrun": n}


def twoimg(txt):
    m = re.search(r"tot_cyc=(\d+) N=(\d+)\]", txt)
    return None if not m else {"tot": int(m.group(1)) / int(m.group(2)), "n": int(m.group(2))}


def decode_wall(txt):
    """[DECODE] n tokens in X s:主机墙钟每 token 的秒数(n 个 token 的总时间 / n,不用印出来的取整值)。"""
    m = re.search(r"\[DECODE\] (\d+) tokens in ([\d.]+)s", txt)
    return None if not m else float(m.group(2)) / int(m.group(1))


def ttft_raw(txt):
    m = re.search(r"\[TTFT_RAW cycles=(\d+)\]", txt)
    return None if not m else int(m.group(1))


def prof_tot_ms(txt):
    m = re.search(r"\[PROF tot=(\d+)ms", txt)
    return None if not m else int(m.group(1))


# ============================================================================================================
# 1. 卷积常数(9 个,SEG_HIDE 手定)的拟合:按 docs/DSE-逐算子标定.md §5.4.11 / §5.4.12 ④ 复现
#    数据 = 五组逐层墙钟(按同一次运行的 conv_cyc 等比缩放)+ MobileNetV2 卷积整网 + ResNet-20 整模型(×1.08 胶水);
#    目标 = 「整网偏差 |误差| 的最大值 + 0.3 × 五组逐层平均 |误差| 的平均」,网格最小化。
#    逐层的条带数 / 批数 / 每次调用的字节由 dse.layer_cost 自己算(截获 _conv_calls 的参数),式子在这里向量化。
# ============================================================================================================
CONV_KEYS = ("CAL_CONV_BW", "CAL_CONV_BW_ACT", "CAL_CONV_BW_OUT", "CAL_CONV_OVL", "CAL_CONV_BW_REUSE",
             "CAL_CONV_BW_REUSE_T64", "CAL_CONV_SEG", "CAL_CONV_CALL")
#   网格:每维都含现行值,187 万个点(§5.4.12 ④ 那次是「约 6 万个点」,网格本身没入库;这里每一维都更宽,现行值是其中一点,
#     全数据的最优不落在任何一维的边上)
CONV_GRID = {
    "CAL_CONV_BW": (19.5, 20.5, 21.5, 22.5, 23.5, 24.5, 25.5, 26.5, 27.5, 28.5, 29.5, 31.5, 33.5),
    "CAL_CONV_BW_ACT": (14.0, 16.0, 18.0, 20.0, 22.0),
    "CAL_CONV_BW_OUT": (23.0, 25.0, 27.0, 29.0, 31.0, 33.0, 35.0, 37.0),
    "CAL_CONV_OVL": (0.05, 0.1, 0.15, 0.2, 0.25, 0.3, 0.35, 0.4),
    "CAL_CONV_BW_REUSE": (30.0, 32.0, 34.0, 36.0, 38.0, 40.0),
    "CAL_CONV_BW_REUSE_T64": (22.0, 24.0, 26.0, 28.0, 30.0),
    "CAL_CONV_SEG": (20, 30, 40),
    "CAL_CONV_CALL": (1000, 1250, 1500, 1750, 2000),
}
#   --quick 时用的登记值:全数据和四折各自在 CONV_GRID 上的最优(由完整运行算出,改了数据 / 网格 / 式子要重算,--quick 会核对全数据那一折)


def _net(name):
    return json.load(io.open(os.path.join(HERE, "nets", name + ".json"), encoding="utf-8"))


def _isconv(l):
    return dse._normalize_layer_type(l)[1] in ("conv", "fc", "convres")


def _rows_r50(rel):
    txt = _read(rel)
    pat = r"^L(\d+) (\d+)->(\d+) k(\d) s(\d) h(\d+)->(\d+)(.*?)ok cyc=(\d+) calls=(\d+)"
    rows = re.findall(pat, txt, re.M)[:53]
    assert len(rows) == 53, rel
    walls = np.array([float(r[8]) for r in rows])
    t = tclkraw(txt)
    return walls * (t["conv"] / walls.sum()), [(int(r[1]), int(r[2])) for r in rows], t


def _rows_vgg(rel):
    txt = _read(rel)
    t = tclkraw(txt)
    rows = re.findall(r"^HC L(\d+) (\d+)->(\d+) h(\d+) cyc=(\d+) calls=(\d+)", txt, re.M)
    assert len(rows) == 13, rel
    walls = np.array([int(r[4]) / t["nrun"] for r in rows], float)
    return walls * (t["conv"] / walls.sum()), [(int(r[1]), int(r[2])) for r in rows], t


#   五组逐层(§5.4.12 ④):(名字, 工作负载, 网络, 日志, 读法, Tout, Tin, 权重缓存)
CONV_SETS = [
    ("R50 64x32 1MB", "ResNet-50", "resnet50", "data-2026-12-06/calib/r50_p64_hwcnt_lastcall.txt", _rows_r50, 32, 64, 1 << 20),
    ("R50 32x32 256KB", "ResNet-50", "resnet50", "data-2026-12-06/calib/r50_p32_hwcnt.txt", _rows_r50, 32, 32, 1 << 18),
    ("VGG 32x32 256KB", "VGG-16", "vgg16", "data-2026-12-06/calib/vgg16_p32_hwcnt.txt", _rows_vgg, 32, 32, 1 << 18),
    ("VGG 64x32 1MB", "VGG-16", "vgg16", "data-2026-12-07/cachefix/board_vgg16_1mb_timed.txt", _rows_vgg, 32, 64, 1 << 20),
    ("VGG 64x32 512KB", "VGG-16", "vgg16", "data-2026-12-07/cachefix/board_vgg16_buf512.txt", _rows_vgg, 32, 64, 1 << 19),
]
#   两个整网点:MobileNetV2 卷积(交付固件 conv_cyc / 张)、ResNet-20 整模型(/ 张,含 8% 胶水)
CONV_TOTALS = [("MBv2 conv", "MobileNetV2", vc.MEAS["mobilenetv2"]["conv"]), ("R20 total", "ResNet-20", vc.MEAS["resnet20"]["_total"])]


def _capture_conv(layer, tout, tin, buf, reuse):
    """跑一次 dse.layer_cost,截下 _conv_calls 的参数(式子之外的结构量)。返回 (参数元组, mac_latency, pack)。"""
    got = []
    orig = dse._conv_calls

    def spy(num, const, *args):
        if num is dse._fdiv:
            got.append(args)
        return orig(num, const, *args)
    dse._conv_calls = spy
    try:
        dse.layer_cost(layer, tout, tin, buf, 256, reuse)
    finally:
        dse._conv_calls = orig
    assert len(got) == 1, (layer.get("name"), len(got))
    return got[0], dse.mac_latency(tout, tin), max(1, int(layer.get("pack", 1)))


class ConvBank:
    """一组卷积层的结构量(和常数无关),向量化地按常数网格求每层拍数。"""

    def __init__(self, layers, tout, tin, buf, reuse):
        cols = {k: [] for k in ("dat_reuse", "has_res", "floor", "n_strips", "n_wt_batch", "rows", "wt_bytes", "act_byte",
                                "cin_pad", "cout_pad", "hout", "wout", "w", "tin", "tout", "mac", "pack")}
        for l in layers:
            a, mac, pack = _capture_conv(l, tout, tin, buf, reuse)
            (to, ti, ddw, dat_reuse, has_res, floor, n_strips, n_wt_batch, rows, wt_bytes, act_byte,
             cin_pad, cout_pad, hout, wout, w, ws) = a
            assert ddw == 256 and ws == 1
            for k, v in (("dat_reuse", dat_reuse), ("has_res", has_res), ("floor", floor), ("n_strips", n_strips),
                         ("n_wt_batch", n_wt_batch), ("rows", rows), ("wt_bytes", float(wt_bytes)), ("act_byte", act_byte),
                         ("cin_pad", cin_pad), ("cout_pad", cout_pad), ("hout", hout), ("wout", wout), ("w", w),
                         ("tin", ti), ("tout", to), ("mac", mac), ("pack", pack)):
                cols[k].append(v)
        c = {k: np.array(v, float) for k, v in cols.items()}
        self.n = len(layers)
        calls = c["n_strips"] * c["n_wt_batch"]
        self.calls = calls
        self.nr = c["n_strips"] * np.where(c["dat_reuse"] > 0, 1.0, c["n_wt_batch"])
        self.fl_call = c["floor"] / calls
        self.wt_call = c["wt_bytes"] / c["n_wt_batch"]
        self.seg = c["rows"] * np.floor(c["cin_pad"] / np.maximum(1, c["tin"])) * np.where(c["dat_reuse"] > 0, 1.0, c["n_wt_batch"])
        self.g_call = np.maximum(1, np.ceil(np.ceil(c["cout_pad"] / c["tout"]) / c["n_wt_batch"]))
        self.out_call = c["cout_pad"] * c["hout"] * c["wout"] * c["act_byte"] / calls * np.where(c["has_res"] > 0, 2.0, 1.0)
        self.act_call = c["cin_pad"] * c["w"] * c["rows"] * c["act_byte"] / c["n_strips"]
        self.t64 = c["tin"] >= 64
        self.w = c["w"]
        self.mac = c["mac"]
        self.pack = c["pack"]

    def cycles(self, P):
        """P: {常数名: (g,) 数组} → (g, n) 每层拍数(和 dse 一样:int(式子) → 不低于 mac_latency → 除以 pack 取整)。"""
        g = lambda k: np.asarray(P[k], float)[:, None]
        bw, bwa, bwo, ovl = g("CAL_CONV_BW"), g("CAL_CONV_BW_ACT"), g("CAL_CONV_BW_OUT"), g("CAL_CONV_OVL")
        bwr = np.where(self.t64[None, :], g("CAL_CONV_BW_REUSE_T64"), g("CAL_CONV_BW_REUSE"))
        seg_wait = np.maximum(0.0, g("CAL_CONV_SEG") - dse.CAL_CONV_SEG_HIDE * self.w[None, :])
        wn = self.wt_call / bw
        fa = self.fl_call + np.maximum(0.0, self.act_call / bwa - self.fl_call / self.g_call)
        nr_call = wn + np.maximum(fa, (self.act_call + self.out_call) / bwo) - ovl * np.minimum(self.fl_call, wn)
        wr = self.wt_call / bwr
        r_call = np.maximum(np.maximum(self.fl_call, wr), self.out_call / bwo) + (1.0 - ovl) * np.minimum(self.fl_call, wr)
        tot = self.nr * nr_call + (self.calls - self.nr) * r_call + seg_wait * self.seg + g("CAL_CONV_CALL") * self.calls
        tot = np.maximum(np.floor(tot + 1e-9), self.mac)
        return np.floor(tot / self.pack)


class ConvFitData:
    """拟合要用的全部卷积数据,结构量只算一次。"""

    def __init__(self):
        self.sets = []
        for nm, wl, net, rel, reader, to, ti, buf in CONV_SETS:
            L = [l for l in _net(net)["layers"] if _isconv(l)][:53 if net == "resnet50" else 13]
            walls, shapes, _ = reader(rel)
            for l, (ci, co) in zip(L, shapes):
                cin = l["cin"] * (l.get("ky", 1) * l.get("kx", 1) if l.get("im2col") else 1)
                assert co == l["cout"] and ci in (cin, -(-cin // ti) * ti), (nm, l.get("name"), cin, l["cout"], ci, co)   # 第一层板上印补齐后的 cin
            self.sets.append((nm, wl, ConvBank(L, to, ti, buf, (False, True)), walls))
        mb = [l for l in _net("mobilenetv2")["layers"] if _isconv(l)]
        r20 = [l for l in _net("resnet20")["layers"]]
        assert all(_isconv(l) for l in r20)
        self.totals = [("MBv2 conv", "MobileNetV2", ConvBank(mb, 32, 32, 1 << 17, (False, False)), CONV_TOTALS[0][2], 1.0),
                       ("R20 total", "ResNet-20", ConvBank(r20, 32, 32, 1 << 17, (False, False)), CONV_TOTALS[1][2],
                        1.0 + dse.CAL_GLUE_FRAC)]

    def evaluate(self, P, exclude=None):
        """→ score (g,), 以及逐项 {名字: (整网误差 %, 逐层平均 |误差| %, 逐层最大 |误差| %)}(g 个点各一份)。"""
        whole, perl, rows = [], [], {}
        for nm, wl, bank, walls in self.sets:
            p = bank.cycles(P)
            e = (p - walls) / walls
            tot = (p.sum(1) - walls.sum()) / walls.sum()
            rows[nm] = (100 * tot, 100 * np.abs(e).mean(1), 100 * np.abs(e).max(1))
            if wl != exclude:
                whole.append(np.abs(tot))
                perl.append(np.abs(e).mean(1))
        for nm, wl, bank, meas, k in self.totals:
            p = bank.cycles(P).sum(1) * k
            tot = (p - meas) / meas
            rows[nm] = (100 * tot, None, None)
            if wl != exclude:
                whole.append(np.abs(tot))
        score = 100 * (np.max(np.vstack(whole), 0) + 0.3 * np.mean(np.vstack(perl), 0))
        return score, rows


def conv_current():
    return {k: getattr(dse, k) for k in CONV_KEYS}


def conv_grid_fit(data, exclude=None, chunk=6000):
    keys = list(CONV_GRID)
    axes = [CONV_GRID[k] for k in keys]
    best = (float("inf"), None)
    combos = itertools.product(*axes)
    while True:
        blk = list(itertools.islice(combos, chunk))
        if not blk:
            break
        arr = np.array(blk, float)
        P = {k: arr[:, i] for i, k in enumerate(keys)}
        s, _ = data.evaluate(P, exclude)
        i = int(np.argmin(s))
        if s[i] < best[0]:
            best = (float(s[i]), {k: (float(arr[i, j]) if keys[j] not in ("CAL_CONV_SEG", "CAL_CONV_CALL") else int(arr[i, j]))
                                  for j, k in enumerate(keys)})
    return best


def conv_score(data, P, exclude=None):
    s, rows = data.evaluate({k: np.array([v], float) for k, v in P.items()}, exclude)
    return float(s[0]), {k: tuple(None if x is None else float(x[0]) for x in v) for k, v in rows.items()}


# ============================================================================================================
# 2. 其余常数的拟合(各自照文档的方法;每个函数给 (常数 dict, 说明))
# ============================================================================================================
#   没有剩余数据时退回的结构 / 理想值(strict 口径):效率 1、带宽 = 256 位口的峰值 32 B/拍、固定开销 0、比例系数 1
FALLBACK = {"CAL_POOL_K": 1.0, "DW_BYTES_PER_CYC": 32.0, "CAL_MTX_EFF": 1.0, "CAL_MTX_BW": 32.0, "CAL_ATTN_EFF": 1.0,
            "CAL_SM_K": 1.0, "CAL_DEC_MVM_CALL": 0, "CAL_MX_CALL": 0, "CAL_UPSIZE_L": 0}


def _bisect(f, lo, hi, it=80):
    """f 单调,找 f(x) = 0。"""
    flo = f(lo)
    for _ in range(it):
        mid = 0.5 * (lo + hi)
        fm = f(mid)
        if (fm > 0) == (flo > 0):
            lo, flo = mid, fm
        else:
            hi = mid
    return 0.5 * (lo + hi)


def _minimax_1d(err_fn, lo, hi, n=321):
    """一维:max |相对误差| 最小(网格 + 局部细化)。err_fn(x) → 误差列表(相对)。"""
    xs = np.linspace(lo, hi, n)
    vals = [max(abs(e) for e in err_fn(x)) for x in xs]
    i = int(np.argmin(vals))
    a, b = xs[max(0, i - 1)], xs[min(n - 1, i + 1)]
    xs2 = np.linspace(a, b, 201)
    vals2 = [max(abs(e) for e in err_fn(x)) for x in xs2]
    return float(xs2[int(np.argmin(vals2))])


def _vc_op(name, op):
    agg, _ = vc.model_ops(name, dse)
    return agg[op]


#   ---- 池化:VGG-16 / MobileNetV2 / ResNet-50 两档的 pool_cyc;K = 最大相对误差最小(= 两头所需 K 的调和平均)----
POOL_PTS = [("vgg16", "VGG-16"), ("mobilenetv2", "MobileNetV2"), ("resnet50", "ResNet-50"), ("resnet50_t32", "ResNet-50")]


def fit_pool(exclude):
    pts = [(n, wl) for n, wl in POOL_PTS if wl != exclude]
    if not pts:
        return {"CAL_POOL_K": FALLBACK["CAL_POOL_K"]}, "no data"
    need = []
    with patched(CAL_POOL_K=1.0):
        for n, wl in pts:
            need.append(vc.MEAS[n]["pool"] / _vc_op(n, "pool"))
    k = 2.0 / (1.0 / min(need) + 1.0 / max(need))
    return {"CAL_POOL_K": round(k, 3)}, "minimax over %d pts" % len(pts)


#   ---- depthwise:MobileNetV2 dw_cyc 一点,精确对上。拟合用的是 2026-12-09 那次(board_exp/e1_mbv2_pdw.log,282,370 拍,dse.py 的注释),
#        verify_calib 的锚点是 12-06 那次(280,100);两次差 0.8%,常数照 dse.py 用前者 ----
DW_FIT_MEAS = 282370


def fit_dw(exclude):
    if exclude == "MobileNetV2":
        return {"DW_BYTES_PER_CYC": FALLBACK["DW_BYTES_PER_CYC"]}, "sole source MobileNetV2 -> fallback"
    m = DW_FIT_MEAS

    def f(x):
        with patched(DW_BYTES_PER_CYC=x):
            return _vc_op("mobilenetv2", "dw") - m
    return {"DW_BYTES_PER_CYC": round(_bisect(f, 10.0, 40.0), 2)}, "exact on MBv2 dw"


#   ---- 投影(FP16 GEMM):CAL_MTX_BW = Qwen 解码三段的 minimax(文档:minimax 是 26.0,手动留 25.5,见 PROVENANCE);
#        CAL_MTX_EFF = DeiT 的投影一点精确对上(算力受限那一侧)----
QWEN_PROJ = [("qwen_decode", "proj_attn"), ("qwen_decode", "proj_ffn"), ("qwen_decode", "proj_head")]
AUG_BW = [(n, o) for n in ("gpt2_decode", "gemma_decode") for o in ("proj_attn", "proj_ffn", "proj_head")]
AUG_EFF = [(n, o) for n in ("gpt2_prefill", "gemma_prefill") for o in ("proj_attn", "proj_ffn")]


def _rel_errs(pts, **kv):
    with patched(**kv):
        return [(_vc_op(n, o) - vc.MEAS[n][o]) / vc.MEAS[n][o] for n, o in pts]


def fit_proj(exclude, augmented=False):
    note = []
    if exclude != "Qwen":
        bw_pts = QWEN_PROJ
        note.append("BW minimax Qwen x3")
    elif augmented:
        bw_pts = AUG_BW
        note.append("BW minimax GPT-2/Gemma decode x6 (augmented)")
    else:
        bw_pts = None
        note.append("BW sole source Qwen -> fallback 32")
    bw = (round(_minimax_1d(lambda x: _rel_errs(bw_pts, CAL_MTX_BW=x), 18.0, 34.0), 2) if bw_pts else FALLBACK["CAL_MTX_BW"])
    if exclude != "DeiT":
        m = vc.MEAS["deit_small"]["proj"]

        def f(x):
            with patched(CAL_MTX_EFF=x, CAL_MTX_BW=bw):
                return _vc_op("deit_small", "proj") - m
        eff = round(_bisect(f, 0.3, 1.5), 3)
        note.append("EFF exact on DeiT proj")
    elif augmented:
        eff = round(_minimax_1d(lambda x: _rel_errs(AUG_EFF, CAL_MTX_EFF=x, CAL_MTX_BW=bw), 0.4, 1.2), 3)
        note.append("EFF minimax GPT-2/Gemma prefill T=63 x4 (augmented)")
    else:
        eff = FALLBACK["CAL_MTX_EFF"]
        note.append("EFF sole source DeiT -> fallback 1.0")
    return {"CAL_MTX_BW": bw, "CAL_MTX_EFF": eff}, "; ".join(note)


#   ---- DeiT 的 QKᵀ / AV(CAL_ATTN_EFF)和 softmax(CAL_SM_K):各 DeiT 一点,精确对上;
#        augmented:GPT-2 预填充 attn_hw(QKᵀ + softmax + AV 合在一个计数里)定一个公共比例 m:ATTN_EFF = 1/m、SM_K = m ----
def fit_attn_sm(exclude, augmented=False):
    if exclude != "DeiT":
        ma, ms = vc.MEAS["deit_small"]["attn"], vc.MEAS["deit_small"]["softmax"]

        def fa(x):
            with patched(CAL_ATTN_EFF=x):
                return ma - _vc_op("deit_small", "attn")
        with patched(CAL_SM_K=1.0):
            sk = ms / _vc_op("deit_small", "softmax")
        return {"CAL_ATTN_EFF": round(_bisect(fa, 0.1, 1.5), 3), "CAL_SM_K": round(sk, 3)}, "exact on DeiT attn / softmax"
    if not augmented:
        return {"CAL_ATTN_EFF": 1.0, "CAL_SM_K": 1.0}, "sole source DeiT -> fallback 1.0 / 1.0"
    with patched(CAL_ATTN_EFF=1.0, CAL_SM_K=1.0):
        base = _vc_op("gpt2_prefill", "attn_hw")
    m = vc.MEAS["gpt2_prefill"]["attn_hw"] / base
    return {"CAL_ATTN_EFF": round(1.0 / m, 3), "CAL_SM_K": round(m, 3)}, "common scale on GPT-2 prefill attn_hw (augmented)"


#   ---- LayerNorm / RMSNorm 四参数式:七个 Tout 16 纯 PS 锚点上相对最小二乘(formal/board/data-2026-12-09/board_inv/ln_fit.py)----
#   (名字, 工作负载, [(C, T, 调用次数)], 板上拍数);和 ln_fit.py 的 ANCH 逐字相同(那里的出处列见原文件)
LN_ANCH = [
    ("GPT-2 decode", "GPT-2", [(768, 1, 25)], 37498),
    ("Qwen decode", "Qwen", [(896, 1, 49)], 85349),
    ("Gemma decode", "Gemma", [(640, 1, 73), (256, 1, 90)], 145306),
    ("DeiT T=197", "DeiT", [(384, 197, 24)], 301916),
    ("GPT-2 prefill T=5", "GPT-2", [(768, 5, 25)], 61768),
    ("Gemma prefill T=6", "Gemma", [(640, 6, 73), (256, 6, 90)], 239026),
    ("Gemma prefill T=10", "Gemma", [(640, 10, 73), (256, 10, 90)], 273774),
]


def _ln_form(p, tout, C, T, seg=128):
    a4, c, e, d = p
    chg = -(-C // tout)
    tot, left = 0.0, T
    while left > 0:
        ts = min(left, seg)
        tot += d + chg * (c + (e if ts >= 2 else 0.0)) + a4 * chg * ts
        left -= ts
    return tot


def fit_ln(exclude):
    from scipy.optimize import least_squares
    pts = [a for a in LN_ANCH if a[1] != exclude]

    def res(p):
        return [(sum(n * _ln_form(p, 16, C, T) for C, T, n in sh) - y) / y for _, _, sh, y in pts]
    a4, c, e, d = least_squares(res, [2.5, 26.0, 12.0, 110.0]).x
    return ({"CAL_LN_A": round(a4 / 4, 5), "CAL_LN_C": round(c, 2), "CAL_LN_E": round(e, 2), "CAL_LN_D": round(d, 1)},
            "rel. least squares over %d anchors" % len(pts))


#   ---- MX 算子每次调用的固定拍数:Qwen MXINT8 解码三段(MX 算子本身,256 位读口)的 minimax ----
def _mx_est(seg, fmt_of=lambda l: "mxint8", tier=None):
    tier = tier or dse.mx_tiers(16)[0]
    g = vc.qwen_mx_layers()
    return sum(dse.mx_proj_cycles(l["cin"], l["cout"], 1, fmt_of(l), tier) for l in g[seg])


def fit_mx(exclude):
    if exclude == "Qwen":
        return {"CAL_MX_CALL": FALLBACK["CAL_MX_CALL"]}, "sole source Qwen -> fallback 0"

    def errs(x):
        with patched(CAL_MX_CALL=int(round(x))):
            return [(_mx_est(k) - vc.MEAS_MX[k]) / vc.MEAS_MX[k] for k in ("attn", "ffn", "head")]
    #   qkav_split.py 的做法:0 ~ 4000 每 10 拍一档,取最大误差最小的那档
    best = min(range(0, 4001, 10), key=lambda c: max(abs(e) for e in errs(c)))
    return {"CAL_MX_CALL": best}, "minimax Qwen MX x3 (step 10, as qkav_split.py)"


#   ---- 升宽转换器每笔突发的固定拍数(只在 Tout 8 + 256 位 DRAM 出现):GPT-2 Tout 8 解码三段的 minimax ----
def fit_upsize(exclude):
    if exclude == "GPT-2":
        return {"CAL_UPSIZE_L": FALLBACK["CAL_UPSIZE_L"]}, "sole source GPT-2 -> fallback 0"
    pts = [("gpt2_decode_t8", o) for o in ("proj_attn", "proj_ffn", "proj_head")]
    return ({"CAL_UPSIZE_L": int(round(_minimax_1d(lambda x: _rel_errs(pts, CAL_UPSIZE_L=int(round(x))), 0, 80, 81)))},
            "minimax GPT-2 Tout 8 decode x3 (pure PS)")


#   ---- 解码注意力每次 QKᵀ / AV 调用的固定拍数:Qwen 两种固件的注意力轮询(qkav_split.py)----
QKAV_POLL = {"mx": 381660, "fp16": 383013}
QKAV_BASE, QKAV_CALLS = 52488, 672           # 上下文 8 时不带调用开销的式子,672 次调用(qkav_split.py)


def fit_dec(exclude):
    if exclude == "Qwen":
        return {"CAL_DEC_MVM_CALL": FALLBACK["CAL_DEC_MVM_CALL"]}, "sole source Qwen -> fallback 0"
    v = np.mean([(m - QKAV_BASE) / QKAV_CALLS for m in QKAV_POLL.values()])
    return {"CAL_DEC_MVM_CALL": int(round(v))}, "exact on Qwen attention polls (mean of MX / FP16 firmware)"


WORKLOADS = ["ResNet-50", "VGG-16", "MobileNetV2", "ResNet-20", "DeiT", "Qwen", "GPT-2", "Gemma"]


def refit_all(exclude=None, augmented=False, conv=None):
    """一折的全部常数。conv = 预先算好的卷积常数(网格最慢,单独算);None 时用现行值。"""
    out, notes = {}, {}
    for nm, fn in (("pool", fit_pool), ("dw", fit_dw), ("ln", fit_ln), ("mx", fit_mx), ("upsize", fit_upsize), ("dec", fit_dec)):
        v, n = fn(exclude)
        out.update(v)
        notes[nm] = n
    v, n = fit_proj(exclude, augmented)
    out.update(v)
    notes["proj"] = n
    v, n = fit_attn_sm(exclude, augmented)
    out.update(v)
    notes["attn/sm"] = n
    out.update(conv if conv is not None else conv_current())
    notes["conv"] = "grid (refit)" if conv is not None else "current"
    return out, notes


def current_constants():
    keys = list(FALLBACK) + ["CAL_LN_A", "CAL_LN_C", "CAL_LN_E", "CAL_LN_D"] + list(CONV_KEYS)
    return {k: getattr(dse, k) for k in keys}


# ============================================================================================================
# 3. 评估点:每个工作负载在板上量过的每个数(逐算子 / 整模型 / 别的配置),以及它进没进过拟合
# ============================================================================================================
VC_WL = {"vgg16": "VGG-16", "mobilenetv2": "MobileNetV2", "deit_small": "DeiT", "qwen_decode": "Qwen", "resnet20": "ResNet-20",
         "resnet50": "ResNet-50", "resnet50_t32": "ResNet-50", "gpt2_decode": "GPT-2", "gemma_decode": "Gemma",
         "gpt2_prefill": "GPT-2", "gemma_prefill": "Gemma", "gpt2_decode_t8": "GPT-2", "gpt2_prefill5_t8": "GPT-2"}
#   verify_calib 的 44 个逐算子点里,哪些进过哪个常数的拟合(None = 留出:没有任何常数用它定)。
#   gelu / elemadd 用的逐元素常数来自微基准(ELEMBENCH),形状里有 DeiT 的 197 × 384 / 1,536,记 "elembench" —— 不是这个工作负载的计数器,但形状对过。
CALIB_ROLE = {
    ("vgg16", "conv"): "conv", ("vgg16", "pool"): "pool",
    ("mobilenetv2", "conv"): "conv", ("mobilenetv2", "dw"): "dw", ("mobilenetv2", "pool"): "pool",
    ("resnet50", "conv"): "conv", ("resnet50", "pool"): "pool", ("resnet50_t32", "conv"): "conv", ("resnet50_t32", "pool"): "pool",
    ("deit_small", "proj"): "proj(EFF)", ("deit_small", "attn"): "attn", ("deit_small", "softmax"): "softmax",
    ("deit_small", "ln"): "ln", ("deit_small", "gelu"): "elembench", ("deit_small", "elemadd"): "elembench",
    ("qwen_decode", "proj_attn"): "proj(BW)", ("qwen_decode", "proj_ffn"): "proj(BW)", ("qwen_decode", "proj_head"): "proj(BW)",
    ("qwen_decode", "ln"): "ln", ("gpt2_decode", "ln"): "ln", ("gemma_decode", "ln"): "ln",
    #   Tout 8 的三段投影:CAL_UPSIZE_L = 36 是在混合平台同一配置上定的(纯 PS 这三段没进拟合,但同一个工作负载、同一配置)
    ("gpt2_decode_t8", "proj_attn"): "upsize(mixed)", ("gpt2_decode_t8", "proj_ffn"): "upsize(mixed)",
    ("gpt2_decode_t8", "proj_head"): "upsize(mixed)",
}
GLUE_MIN_COV = vc.COV_MIN
#   各网络在 verify_calib 里用的复用方式(交付 / 测时固件):VGG / ResNet-50 第 2 批起复用激活
CNN_REUSE = {"vgg16": (False, True), "resnet50": (False, True), "resnet20": (False, False), "mobilenetv2": (False, False)}


def cnn_modeled(net, tout, tin, buf):
    return sum(dse.layer_cost(l, tout, tin, buf, 256, CNN_REUSE[net])["latency"] for l in _net(net)["layers"])


#   同一个工作负载的别的配置(纯 PS,2026-12-08 一次上电跑完 23 份清单,formal/board/data-2026-12-08/all/;ResNet-20 两档也在里面)
EXTRA_CNN = [
    # (工作负载, 标签, 网络, Tout, Tin, 缓存, 日志, 读法, 进没进卷积拟合)
    ("VGG-16", "64x32 1MB (12-08)", "vgg16", 32, 64, 1 << 20, "data-2026-12-08/all/board_vgg16_1mb_timed.txt", tclkraw, "conv"),
    ("VGG-16", "64x32 512KB (12-08)", "vgg16", 32, 64, 1 << 19, "data-2026-12-08/all/board_vgg16_buf512.txt", tclkraw, "conv"),
    ("VGG-16", "32x32 256KB (12-08)", "vgg16", 32, 32, 1 << 18, "data-2026-12-08/all/board_vgg16_t32_timed.txt", tclkraw, "conv"),
    ("VGG-16", "32x32 512KB (12-08)", "vgg16", 32, 32, 1 << 19, "data-2026-12-08/all/board_vgg16_t32_buf512.txt", tclkraw, None),
    ("ResNet-50", "64x32 1MB (12-08)", "resnet50", 32, 64, 1 << 20, "data-2026-12-08/all/board_resnet50.txt", tclkraw, "conv"),
    ("ResNet-50", "32x32 256KB (12-08)", "resnet50", 32, 32, 1 << 18, "data-2026-12-08/all/board_resnet50_t32_256k.txt", tclkraw, "conv"),
    ("ResNet-50", "32x32 512KB (12-08)", "resnet50", 32, 32, 1 << 19, "data-2026-12-08/all/board_resnet50_t32_buf512.txt", tclkraw, None),
    #   ResNet-20:12-06 的 107,828(p32f = 256 KB)进过卷积拟合;它每层权重都装得下,64 KB 和 256 KB 的 DSE 预测完全相同,所以这两个也记「同一预测」
    ("ResNet-20", "32x32 64KB (12-08)", "resnet20", 32, 32, 1 << 16, "data-2026-12-08/all/board_resnet20_buf64.txt", twoimg, "conv(same pred)"),
    ("ResNet-20", "32x32 256KB (12-08)", "resnet20", 32, 32, 1 << 18, "data-2026-12-08/all/board_resnet20_256k.txt", twoimg, "conv(same pred)"),
]
#   Qwen MX 512 位读口三段(研究 bit llm_mx512_pso,hp2 cf95284c;docs/rtl-cleanup/2026-12-09-board-experiments.md §2,日志 e3_qwen_mx512_prof.log 没入库)。
#   那组是投影「窗口」的数,注意力窗口里还有 72 次偏置加:按 256 位同一位置拆分版量的窗口内额外拍数(verify_calib.MX_WIN_X)扣掉,标「近似」
MX512_WIN = {"attn": 879377, "ffn": 5295513, "head": 2279692}


def points():
    """[(工作负载, 标签, 种类, 板上, 预测函数, 角色)];种类 op / whole / modeled;角色 = 进过哪个常数的拟合(None = 留出)。"""
    P = []
    for name in vc.CFG:
        wl = VC_WL[name]
        meas = vc.MEAS[name]
        if name not in vc.TOTAL_ONLY:
            for op in sorted(k for k in meas if not k.startswith("_")):
                P.append((wl, "%s/%s" % (name, op), "op", meas[op], (lambda n=name, o=op: _vc_op(n, o)), CALIB_ROLE.get((name, op))))
        agg_keys = None if name in vc.TOTAL_ONLY else [k for k in meas if not k.startswith("_")]

        def modeled(n=name, ks=agg_keys):
            agg, _ = vc.model_ops(n, dse)
            return sum(agg.values()) if ks is None else sum(agg[k] for k in ks)
        if name in vc.TOTAL_ONLY:
            cov = 1.0
        else:
            cov = sum(meas[k] for k in agg_keys) / meas["_total"]
        role = "conv" if wl in ("VGG-16", "ResNet-50", "MobileNetV2", "ResNet-20") else (
            "proj/attn/sm/ln" if wl in ("DeiT", "Qwen") else None)
        if cov >= GLUE_MIN_COV:
            P.append((wl, "%s/whole" % name, "whole", meas["_total"], (lambda f=modeled: f() * (1 + dse.CAL_GLUE_FRAC)), role))
        else:
            mcov = sum(meas[k] for k in agg_keys)
            P.append((wl, "%s/modeled" % name, "modeled", mcov, modeled,
                      "ln" if name in ("gpt2_decode", "gemma_decode") else ("upsize(mixed)" if name == "gpt2_decode_t8" else None)))
    for wl, lab, net, to, ti, buf, rel, rd, role in EXTRA_CNN:
        m = rd(_read(rel))["tot"]
        P.append((wl, "%s/whole %s" % (net, lab), "whole", m,
                  (lambda n=net, a=to, b=ti, c=buf: cnn_modeled(n, a, b, c) * (1 + dse.CAL_GLUE_FRAC)), role))
    for k in ("attn", "ffn", "head"):
        P.append(("Qwen", "qwen_mx256/%s" % k, "op", vc.MEAS_MX[k], (lambda kk=k: _mx_est(kk)), "mx"))
    t512 = [t for t in dse.mx_tiers(16) if t.get("rows") == 8 and int(t.get("rd_dw") or 256) == 512][0]
    for k in ("attn", "ffn", "head"):
        P.append(("Qwen", "qwen_mx512/%s%s" % (k, " (approx.)" if k == "attn" else ""), "op", MX512_WIN[k] - vc.MX_WIN_X["m" + k[0]],
                  (lambda kk=k: _mx_est(kk, tier=t512)), None))
    P.append(("Qwen", "qwen_mxfp4_ffn (mixed platform)", "op", vc.MEAS_MX_HOLDOUT["ffn"],
              (lambda: _mx_est("ffn", fmt_of=lambda l: "mxfp4" if l["cls"] == "gu" else "mxint8")), None))
    return P


def predict_all(consts):
    with patched(**consts):
        return [(wl, lab, kind, m, f(), role) for wl, lab, kind, m, f, role in points()]


# ============================================================================================================
# 4. 论文的 FPGA 延迟点(表 V 的 5 个工作负载,图 dseacc;估计 = 部署配置上的层表 ×(1 + 胶水),Qwen = verify_calib 的一步解码)
# ============================================================================================================
PAPER_PTS = [
    # (名字, 工作负载, 预测函数, 板上拍数, 板上来源)
    ("ResNet-20 32x32 64KB", "ResNet-20", lambda: cnn_modeled("resnet20", 32, 32, 1 << 16) * (1 + dse.CAL_GLUE_FRAC),
     2153157 / 20, "data-2026-12-07 csrfix (fig_tcad_acc.py)"),
    ("VGG-16 64x32 1MB INT8", "VGG-16", lambda: cnn_modeled("vgg16", 32, 64, 1 << 20) * (1 + dse.CAL_GLUE_FRAC),
     108923063 / 130, "data-2026-12-07 csrfix_p64 vgg16_1mb_timed (fig_tcad_acc.py)"),
    ("ViT-Small 16x16", "DeiT", lambda: sum(vc.model_ops("deit_small", dse)[0].values()) * (1 + dse.CAL_GLUE_FRAC),
     281.0e5, "281 ms (same bit / firmware as DeiT, same architecture)"),
    ("DeiT-Small 16x16", "DeiT", lambda: sum(vc.model_ops("deit_small", dse)[0].values()) * (1 + dse.CAL_GLUE_FRAC),
     281.0e5, "281 ms"),
    ("Qwen2.5-0.5B FP16 decode", "Qwen", lambda: sum(vc.model_ops("qwen_decode", dse)[0].values()) * (1 + dse.CAL_GLUE_FRAC),
     398.0e5, "0.398 s/token host wall"),
]


# ============================================================================================================
# 5. 留一工作负载交叉验证
# ============================================================================================================
CNN_WL = ("ResNet-50", "VGG-16", "MobileNetV2", "ResNet-20")
FITS_JSON = os.path.join(HERE, "dse_validation_fits.json")


def conv_fits(data, quick=False):
    """全数据和四个 CNN 工作负载各拿掉一个时,卷积常数在 CONV_GRID 上的最优。quick:读登记的结果,只核全数据那一折的目标值。"""
    if quick:
        reg = json.load(io.open(FITS_JSON, encoding="utf-8"))
        out = {(None if k == "_all" else k): v["params"] for k, v in reg["conv"].items()}
        s, _ = conv_score(data, out[None])
        assert abs(s - reg["conv"]["_all"]["score"]) < 1e-6, ("登记的卷积拟合和数据对不上,重跑完整的 dse_validation.py", s)
        return out, {(None if k == "_all" else k): v["score"] for k, v in reg["conv"].items()}
    out, sc = {}, {}
    for ex in (None,) + CNN_WL:
        sc[ex], out[ex] = conv_grid_fit(data, ex)
    return out, sc


def run_lowo(conv_p):
    """→ {口径: {工作负载: (常数, 说明, 该工作负载的预测行)}},口径 = current / refit_all / strict / augmented。"""
    res = {}
    cur = current_constants()
    allc, alln = refit_all(None, conv=conv_p[None])
    pc, pa = predict_all(cur), predict_all(allc)
    res["current"] = {wl: (cur, {}, [r for r in pc if r[0] == wl]) for wl in WORKLOADS}
    res["refit_all"] = {wl: (allc, alln, [r for r in pa if r[0] == wl]) for wl in WORKLOADS}
    for mode in ("strict", "augmented"):
        res[mode] = {}
        for wl in WORKLOADS:
            c, n = refit_all(wl, augmented=(mode == "augmented"), conv=conv_p[wl] if wl in CNN_WL else conv_p[None])
            res[mode][wl] = (c, n, [r for r in predict_all(c) if r[0] == wl])
    return res


def _fmt_c(c, keys):
    return ", ".join("%s %s" % (k.replace("CAL_", "").replace("_PER_CYC", ""), ("%g" % float(c[k]))) for k in keys)


#   每个工作负载拿掉时,哪些常数跟着变(报告里只印这些)
WL_KEYS = {
    "ResNet-50": list(CONV_KEYS) + ["CAL_POOL_K"], "VGG-16": list(CONV_KEYS) + ["CAL_POOL_K"],
    "MobileNetV2": list(CONV_KEYS) + ["CAL_POOL_K", "DW_BYTES_PER_CYC"], "ResNet-20": list(CONV_KEYS),
    "DeiT": ["CAL_MTX_EFF", "CAL_ATTN_EFF", "CAL_SM_K", "CAL_LN_A", "CAL_LN_C", "CAL_LN_E", "CAL_LN_D"],
    "Qwen": ["CAL_MTX_BW", "CAL_MX_CALL", "CAL_DEC_MVM_CALL", "CAL_LN_A", "CAL_LN_C", "CAL_LN_E", "CAL_LN_D"],
    "GPT-2": ["CAL_UPSIZE_L", "CAL_LN_A", "CAL_LN_C", "CAL_LN_E", "CAL_LN_D"],
    "Gemma": ["CAL_LN_A", "CAL_LN_C", "CAL_LN_E", "CAL_LN_D"],
}


def print_lowo(res, conv_sc):
    print("=" * 118)
    print("二、留一工作负载交叉验证(LOWO):拿掉一个工作负载的全部测量,按同一方法重拟合,再预测它")
    print("   列:current = dse.py 现行常数(论文的数);refit = 同一方法在全部数据上重拟合(样本内);")
    print("       strict = 拿掉之后重拟合,只剩它一个来源的常数退回结构 / 理想值;augmented = 那些常数改用同平台同类算子原来没进拟合的测量")
    print("   卷积常数网格(CONV_GRID,%d 个点)的目标值:全数据 %.2f(现行常数 %.2f);拿掉 %s"
          % (int(np.prod([len(v) for v in CONV_GRID.values()])), conv_sc[None], conv_score(ConvFitData(), conv_current())[0],
             ",".join("%s %.2f" % (k, conv_sc[k]) for k in CNN_WL)))
    summ = []
    for wl in WORKLOADS:
        print("-" * 118)
        print("【%s】" % wl)
        for mode in ("strict", "augmented"):
            c, n, _ = res[mode][wl]
            if mode == "augmented" and all(res["strict"][wl][0][k] == c[k] for k in c):
                continue
            print("   %-9s %s" % (mode, _fmt_c(c, WL_KEYS[wl])))
        print("   %-9s %s" % ("current", _fmt_c(res["current"][wl][0], WL_KEYS[wl])))
        print("   %-44s %-7s %13s | %8s %8s %8s %8s | %s" % ("点", "种类", "板上", "current", "refit", "strict", "augment", "进过哪个拟合"))
        rows = list(zip(*(res[m][wl][2] for m in ("current", "refit_all", "strict", "augmented"))))
        for rc, rr, rs, ra in rows:
            _, lab, kind, m, _, role = rc
            e = [pct(r[4], m) for r in (rc, rr, rs, ra)]
            print("   %-44s %-7s %13s | %+7.1f%% %+7.1f%% %+7.1f%% %+7.1f%% | %s" % (lab[:44], kind, f"{int(m):,}", *e, role or "留出"))
            summ.append((wl, lab, kind, role, *e))
    print("-" * 118)
    print("汇总(|误差|,最大 / 平均):")
    for title, sel in (("整模型(覆盖率 ≥ 85%,含 8% 胶水)", lambda r: r[2] == "whole"),
                       ("已建模算子之和(GPT-2 / Gemma)", lambda r: r[2] == "modeled"),
                       ("逐算子", lambda r: r[2] == "op")):
        rr = [r for r in summ if sel(r)]
        if not rr:
            continue
        cols = []
        for i, nm in ((4, "current"), (5, "refit"), (6, "strict"), (7, "augmented")):
            v = [abs(r[i]) for r in rr]
            cols.append("%s %.1f / %.1f" % (nm, max(v), sum(v) / len(v)))
        print("   %-34s %3d 点  %s" % (title, len(rr), "   ".join(cols)))
    ho = [r for r in summ if r[3] is None]
    for kind, title in (("op", "逐算子"), ("modeled", "已建模算子之和"), ("whole", "整模型")):
        v = [abs(r[4]) for r in ho if r[2] == kind]
        if v:
            print("   从没进过任何拟合的点(现行常数,%s)%2d 个:|误差| 最大 %.1f%%,平均 %.1f%%" % (title, len(v), max(v), sum(v) / len(v)))
    v = [abs(r[4]) for r in ho if r[2] == "op" and "attn_hw" not in r[1]]
    print("   同上逐算子、去掉 GPT-2 预填充 attn_hw(−19.8%%,DeiT 的注意力常数搬到 T=63):%d 个,最大 %.1f%%,平均 %.1f%%"
          % (len(v), max(v), sum(v) / len(v)))
    return summ


def print_paper_points(res):
    print("=" * 118)
    print("三、论文图 dseacc / 摘要的 5 个 FPGA 点(0.6 ~ 5.8%):样本内 vs 留出(该工作负载拿掉后重拟合)")
    print("   %-26s %12s | %9s %9s %9s %9s | %s" % ("点", "板上(拍)", "current", "refit", "strict", "augment", "板上来源"))
    out = []
    for nm, wl, f, m, src in PAPER_PTS:
        e = []
        for mode in ("current", "refit_all", "strict", "augmented"):
            with patched(**res[mode][wl][0]):
                e.append(pct(f(), m))
        out.append((nm, *e))
        print("   %-26s %12s | %+8.1f%% %+8.1f%% %+8.1f%% %+8.1f%% | %s" % (nm, f"{int(m):,}", *e, src))
    for i, nm in ((1, "current"), (2, "refit"), (3, "strict"), (4, "augmented")):
        v = [abs(r[i]) for r in out]
        print("   %-10s |误差| %.1f ~ %.1f%%,平均 %.1f%%" % (nm, min(v), max(v), sum(v) / len(v)))
    return out


# ============================================================================================================
# 6. DSE 在一套指定硬件上的预测(排序、事先登记都用它):unified_best 钉住 --fixed-hw,再按格式 / MX 档挑那一条记录
# ============================================================================================================
_UB_CACHE = {}


def _ckey():
    return (tuple(sorted((k, float(v)) for k, v in current_constants().items())) + (id(dse.cpu_per_token), id(dse.cpu_prefill))
            + tuple(sorted(dse.CAL_CPU_UNIT.items())) + (dse.CPU_PREFILL_IN_OBJECTIVE,))


def _ub(model, fx, prompt_len=None):
    key = (model, tuple(sorted(fx.items())), prompt_len, _ckey())
    if key not in _UB_CACHE:
        m = _net(model)
        with contextlib.redirect_stdout(io.StringIO()):
            _UB_CACHE[key] = dse.unified_best(m, [{"layer": l} for l in m["layers"]], dict(fx), prompt_len=prompt_len)
    return _UB_CACHE[key]


#   fmt = "dse" 的那几行登记的是「登记时 DSE 选的、板上固件照着打包的」那套格式。2026-12-17 预填充加了 CPU 段(dse.cpu_prefill),
#     dse.CPU_PREFILL_IN_OBJECTIVE 打开时 DSE 对 GPT-2 的格式选择可能变(老 MX 固件下会改选 FP16);这里把板上那套钉住
#     (固件版图头 gpt2_layout_mx.h / gpt2_layout_mx256.h 的 WF_*),预测的总是板上跑的那份固件(开关关着时和 DSE 的选择相同)。
FW_FMT = {"gpt2_small": {"qkv": "mxint8", "o": "mxint8", "ffn_up": "mxint8", "ffn_down": "mxint8", "head": "fp16"}}


def dse_choice(model):
    """fmt = "dse" 用的权重格式(每类一种):板上固件那套(FW_FMT 里有的),否则 DSE 不钉硬件时选的。"""
    if model in FW_FMT:
        return dict(FW_FMT[model])
    return dict(_ub(model, {})["cand"]["assign"])


def dse_pred(model, hw, view, prompt_len=None):
    """hw:Tout / Tin / buf(字节)/ rd(平台位宽)/ conv_wt / gemm_rows 钉进 fixed_hw;
    fmt = int8 / int4w / fp16 / dse(DSE 不钉时选的那套);rows / mx_rd = MX 档的行数和读口位宽。返回 obj[view](拍)。"""
    fx = {k: hw[k] for k in ("Tout", "Tin", "buf", "rd", "conv_wt", "gemm_rows") if k in hw}
    ub = _ub(model, fx, prompt_len)
    fmt = hw.get("fmt", "dse")
    want = dse_choice(model) if fmt == "dse" else None
    base = dse.model_precision(_net(model))
    vals = set()
    for r in ub["recs"]:
        if r["tout"] != hw["Tout"] or ("Tin" in hw and r["tin"] != hw["Tin"]):
            continue
        a = (r.get("cand") or {}).get("assign") or {}
        if want is not None:
            if a != want:
                continue
        elif (set(a.values()) or {base}) != {fmt}:      # 没有精度表的模型(ResNet-20)只有基础精度一种
            continue
        tr = r.get("tier")
        if "rows" in hw:
            if not tr or tr.get("rows") != hw["rows"] or int(tr.get("rd_dw") or 256) != hw.get("mx_rd", 256):
                continue
        elif tr:
            continue
        vals.add(r["obj"][view])
    if len(vals) != 1:
        raise RuntimeError("dse_pred:%s %s %s 匹配到 %d 个不同的值 %s" % (model, hw, view, len(vals), sorted(vals)[:4]))
    return vals.pop()


def _glue(x):
    return x * (1 + dse.CAL_GLUE_FRAC)


#   测量量 → 用 DSE 的哪一种看法预测(拍;墙钟按 100 MHz 换成拍):
#     tclkraw / twoimg(每张图的片上拍数)= 层表 ×(1 + 胶水);prof_ms(DeiT / ViT 一张图)同上;
#     decode(主机墙钟每 token)= 解码一步(含 CPU 那段);ttft_raw(片上预填充拍数)/ ttft_host(主机 prefill+tok0)= 预填充
LLM_PROMPT = 5      # GPT-2 / Qwen 的交付提示词都是 5 个 token(fw_specs/llm/acc_gpt2.json、acc_qwen.json 的 prompt_ids);Gemma 按 5 算


def pred_for(model, hw, kind):
    if kind in ("tclkraw", "twoimg", "prof_ms"):
        return _glue(dse_pred(model, hw, "table"))
    if kind == "decode":
        return dse_pred(model, hw, "decode", LLM_PROMPT)
    if kind in ("ttft_raw", "ttft_host"):
        return dse_pred(model, hw, "prefill", LLM_PROMPT)
    raise KeyError(kind)


def ttft_host(txt):
    m = re.search(r"prefill\+tok0=([\d.]+)s", txt)
    return None if not m else float(m.group(1))


MEAS_READ = {
    "tclkraw": lambda t: (tclkraw(t) or {}).get("tot"),
    "twoimg": lambda t: (twoimg(t) or {}).get("tot"),
    "decode": lambda t: (lambda v: None if v is None else v * 1e8)(decode_wall(t)),
    "ttft_raw": ttft_raw,
    "ttft_host": lambda t: (lambda v: None if v is None else v * 1e8)(ttft_host(t)),
    "prof_ms": lambda t: (lambda v: None if v is None else v * 1e5)(prof_tot_ms(t)),
}


# ============================================================================================================
# 7. 排序与选择遗憾:同一工作负载、同一平台上量过 ≥ 2 套硬件的每一组
# ============================================================================================================
#   硬件配置(和清单那颗 bit 一致):
HW = {
    "c64_1m": dict(Tout=32, Tin=64, buf=1 << 20, rd=256, conv_wt=256, fmt="int8"),
    "c64_512k": dict(Tout=32, Tin=64, buf=1 << 19, rd=256, conv_wt=256, fmt="int8"),
    "c32_256k": dict(Tout=32, Tin=32, buf=1 << 18, rd=256, conv_wt=256, fmt="int8"),
    "c32_512k": dict(Tout=32, Tin=32, buf=1 << 19, rd=256, conv_wt=256, fmt="int8"),
    "c32_64k": dict(Tout=32, Tin=32, buf=1 << 16, rd=256, conv_wt=256, fmt="int8"),
    "q_fp16_256": dict(Tout=16, Tin=16, rd=256, gemm_rows=1, fmt="fp16"),
    "q_mx8_256": dict(Tout=16, Tin=16, rd=256, gemm_rows=1, fmt="dse", rows=8, mx_rd=256),
    "q_mx1_256": dict(Tout=16, Tin=16, rd=256, gemm_rows=1, fmt="dse", rows=1, mx_rd=256),
    "q_mx8_512": dict(Tout=16, Tin=16, rd=512, gemm_rows=1, fmt="dse", rows=8, mx_rd=512),
    "t8_fp16_256": dict(Tout=8, Tin=8, rd=256, gemm_rows=1, fmt="fp16"),
    "t16_fp16_256": dict(Tout=16, Tin=16, rd=256, gemm_rows=1, fmt="fp16"),
}
DOC_BOARD_EXP = "docs/rtl-cleanup/2026-12-09-board-experiments.md §4(日志 e1_gpt2_t8_golden_llm_t8_pso.log 没入库)"
#   (组名, 工作负载(LOWO 的折), 模型, 测量量, [(标签, HW 键, 日志 或 (数, 出处))]);候选按成本从小到大排,DSE 一样快时取前面的
RANK_CASES = [
    ("VGG-16 INT8 阵列 × 缓存", "VGG-16", "vgg16", "tclkraw", [
        ("32x32 256KB", "c32_256k", "data-2026-12-08/all/board_vgg16_t32_timed.txt"),
        ("32x32 512KB", "c32_512k", "data-2026-12-08/all/board_vgg16_t32_buf512.txt"),
        ("64x32 512KB", "c64_512k", "data-2026-12-08/all/board_vgg16_buf512.txt"),
        ("64x32 1MB", "c64_1m", "data-2026-12-08/all/board_vgg16_1mb_timed.txt")]),
    ("ResNet-50 INT8 阵列 × 缓存", "ResNet-50", "resnet50", "tclkraw", [
        ("32x32 256KB", "c32_256k", "data-2026-12-08/all/board_resnet50_t32_256k.txt"),
        ("32x32 512KB", "c32_512k", "data-2026-12-08/all/board_resnet50_t32_buf512.txt"),
        ("64x32 1MB", "c64_1m", "data-2026-12-08/all/board_resnet50.txt")]),
    ("ResNet-20 INT8 缓存", "ResNet-20", "resnet20", "twoimg", [
        ("32x32 64KB", "c32_64k", "data-2026-12-08/all/board_resnet20_buf64.txt"),
        ("32x32 256KB", "c32_256k", "data-2026-12-08/all/board_resnet20_256k.txt")]),
    ("Qwen 解码:FP16 / MX 256 / MX 512", "Qwen", "qwen05b", "decode", [
        ("FP16 256", "q_fp16_256", "data-2026-12-08/all/board_qwen05b.txt"),
        ("MXINT8 8 行 256", "q_mx8_256", "data-2026-12-08/all/board_qwen05b_mx.txt"),
        ("MXINT8 8 行 512", "q_mx8_512", "data-2026-12-09/sd_mx512/qwen05b_mx.txt")]),
    ("Qwen 首 token:MX 1 行 / 8 行(同一份固件)", "Qwen", "qwen05b", "ttft_host", [
        ("MXINT8 1 行", "q_mx1_256", "data-2026-12-08/mxrows/board_qwen05b_mx_hwbias_r1.txt"),
        ("MXINT8 8 行", "q_mx8_256", "data-2026-12-08/mxrows/board_qwen05b_mx_hwbias_r8.txt")]),
    ("GPT-2 解码:Tout 8 / 16", "GPT-2", "gpt2_small", "decode", [
        ("Tout 8", "t8_fp16_256", (0.283e8, DOC_BOARD_EXP)),
        ("Tout 16", "t16_fp16_256", "data-2026-12-08/all/board_gpt2_small.txt")]),
    ("GPT-2 预填充:Tout 8 / 16", "GPT-2", "gpt2_small", "ttft_raw", [
        ("Tout 8", "t8_fp16_256", (56636480, DOC_BOARD_EXP)),
        ("Tout 16", "t16_fp16_256", "data-2026-12-08/all/board_gpt2_small.txt")]),
]
#   同一工作负载量过、但不是 DSE 的设计维度(不进排序统计):
RANK_EXCLUDED = [
    ("MobileNetV2 pdw / fuse", "1,195,808 / 1,086,208 拍", "融合顶层是建 bit 的配方(depthwise 走哪个顶层),DSE 不搜"),
    ("Qwen FP16 base / HP3 / 4 个未完成事务", "2.784 / 2.750 / 2.778 s(7 token)",
     "多 HP 口研究 bit;HP3 那一点(−1.2%)正是 platform_only_gain 0.013 的标定点,4 个未完成事务不是 DSE 的维度"),
    ("Qwen MX 512 的首 token", "主机 0.467 s / 片上 32,715,662 拍", "固件和 8 行 256 那两份不同(多打 TTFT_RAW、CYC_PER_MS),不和它们并排"),
]


def _meas_of(src, kind):
    if isinstance(src, tuple):
        return src[0], src[1]
    v = MEAS_READ[kind](_read(src))
    if v is None:
        raise RuntimeError("%s 里读不到 %s" % (src, kind))
    return v, src


MEAS_TIE = 0.001    # 实测差 < 0.1% 记平(同一配置重复跑:ResNet-20 两次 0.03%,TCLKRAW 0.01% 以内)
PRED_TIE = 1e-9


def rank_stats(pred, meas):
    """pred / meas 同序的两列;候选按成本从小到大排(DSE 一样快时取前面的)。
    → dict:Kendall τ-b、两两一致 / 相反 / 平、预测最优、实测最优、遗憾 = T(预测最优)/ min T − 1。"""
    n = len(pred)
    C = D = tp = tm = 0
    for i, j in itertools.combinations(range(n), 2):
        dp = pred[i] - pred[j]
        dm = meas[i] - meas[j]
        sp = 0 if abs(dp) <= PRED_TIE * max(pred[i], pred[j]) else (1 if dp > 0 else -1)
        sm = 0 if abs(dm) <= MEAS_TIE * max(meas[i], meas[j]) else (1 if dm > 0 else -1)
        if sp == 0:
            tp += 1
        if sm == 0:
            tm += 1
        if sp and sm:
            C += sp == sm
            D += sp != sm
    n0 = n * (n - 1) // 2
    den = math.sqrt((n0 - tp) * (n0 - tm))
    hp = min(range(n), key=lambda i: (pred[i], i))
    hm = min(range(n), key=lambda i: (meas[i], i))
    return {"tau": (C - D) / den if den else float("nan"), "C": C, "D": D, "tie_pred": tp, "tie_meas": tm, "pairs": n0,
            "h_pred": hp, "h_meas": hm, "regret": meas[hp] / min(meas) - 1,
            "same_opt": abs(meas[hp] - meas[hm]) <= MEAS_TIE * meas[hm]}


def _cpu_zero(model, assign=None):
    return 0, None


def _cpu_pf_zero(model, assign=None, T=None, tout=16):
    return 0, None


def fold_constants(wl, mode, conv_p):
    """这一折的常数。Qwen 的解码看法里还有层表 qwen05b.json 的 cpu_per_token(Qwen 自己的板上残差):留出 Qwen 时一起拿掉。
    预填充的 CPU 段(dse.cpu_prefill)的单价全部出自 GPT-2 的计数器和 GPT-2 MX 的首 token:留出 GPT-2 时整段拿掉
    (Qwen 那段的计数是读 Qwen 固件源码数的、单价是 GPT-2 的,留出 Qwen 时照留)。"""
    c, _ = refit_all(wl, augmented=(mode == "augmented"), conv=conv_p[wl] if wl in CNN_WL else conv_p[None])
    if wl == "Qwen":
        c = dict(c, cpu_per_token=_cpu_zero)
    if wl == "GPT-2":
        c = dict(c, cpu_prefill=_cpu_pf_zero)
    return c


def run_rank(conv_p):
    """→ [(组, 测量量, 行 [(标签, 实测, {口径: 预测}, 出处)], {口径: rank_stats})]"""
    out = []
    for name, wl, model, kind, cands in RANK_CASES:
        rows = []
        consts = {"current": current_constants(), "strict": fold_constants(wl, "strict", conv_p),
                  "augmented": fold_constants(wl, "augmented", conv_p)}
        for lab, hk, src in cands:
            m, s = _meas_of(src, kind)
            pr = {}
            for mode, c in consts.items():
                with patched(**c):
                    pr[mode] = pred_for(model, HW[hk], kind)
            rows.append((lab, m, pr, s))
        st = {mode: rank_stats([r[2][mode] for r in rows], [r[1] for r in rows]) for mode in consts}
        out.append((name, kind, rows, st))
    return out


#   旧平台(PL-DDR4)/ 混合平台的候选(论文图 12 的 FPGA 面板,数据 = aivado_build/lean_tools/exp_rank_data.json,仓库外):
#   只看次序(绝对值的平台不一样:现行常数是纯 PS 平台标的)。ResNet-20 那组是只算卷积的拍数。
OLD_PLATFORM = [
    ("ResNet-20 卷积(PL-DDR4)", "resnet20", "conv_only", [
        ("16x8", dict(Tout=8, Tin=16, buf=1 << 18, rd=256, conv_wt=256, fmt="int8"), 419585),
        ("16x16", dict(Tout=16, Tin=16, buf=1 << 18, rd=256, conv_wt=256, fmt="int8"), 223286),
        ("32x16", dict(Tout=16, Tin=32, buf=1 << 18, rd=256, conv_wt=256, fmt="int8"), 184403),
        ("32x32(当时选的)", dict(Tout=32, Tin=32, buf=1 << 18, rd=256, conv_wt=256, fmt="int8"), 134482),
        ("64x32", dict(Tout=32, Tin=64, buf=1 << 18, rd=256, conv_wt=256, fmt="int8"), 140633)]),
    ("VGG-16 整网(PL-DDR4)", "vgg16", "tclkraw", [
        ("32x32 256KB", HW["c32_256k"], 899224),
        ("64x32 256KB", dict(HW["c64_1m"], buf=1 << 18), 869611),
        ("64x32 1MB(当时选的)", HW["c64_1m"], 795492)]),
    ("ViT-Small(混合平台)", "vit_small", "prof_ms", [
        ("8x8", dict(Tout=8, Tin=8, rd=256, gemm_rows=1, fmt="fp16"), 91.5e6),
        ("16x16(当时选的)", dict(Tout=16, Tin=16, rd=256, gemm_rows=1, fmt="fp16"), 30.526e6)]),
    ("DeiT-Small(混合平台)", "deit_small", "prof_ms", [
        ("8x8", dict(Tout=8, Tin=8, rd=256, gemm_rows=1, fmt="fp16"), 91.5e6),
        ("16x16(当时选的)", dict(Tout=16, Tin=16, rd=256, gemm_rows=1, fmt="fp16"), 30.584e6)]),
    ("GPT-2 解码已建模算子(混合平台)", "gpt2_small", "decode", [
        ("8x8", dict(Tout=8, Tin=8, rd=256, gemm_rows=1, fmt="fp16"), 20143801),
        ("16x16(当时选的)", dict(Tout=16, Tin=16, rd=256, gemm_rows=1, fmt="fp16"), 10248022)]),
]


def _conv_only(model, hw):
    return sum(dse.layer_cost(l, hw["Tout"], hw["Tin"], hw["buf"], 256, CNN_REUSE[model])["latency"]
               for l in _net(model)["layers"] if _isconv(l))


def run_old_platform():
    out = []
    for name, model, kind, cands in OLD_PLATFORM:
        rows = [(lab, m, _conv_only(model, hw) if kind == "conv_only" else pred_for(model, hw, kind)) for lab, hw, m in cands]
        out.append((name, rows, rank_stats([r[2] for r in rows], [r[1] for r in rows])))
    return out


def print_rank(res, old):
    print("=" * 118)
    print("四、排序与选择遗憾(纯 PS 平台;同一工作负载、同一平台上量过 ≥ 2 套硬件的每一组)")
    print("   遗憾 = T_meas(预测最优)/ min T_meas − 1,只在量过的集合里;实测差 < %.1f%% 记平;候选按成本从小到大排,预测一样快取便宜的" % (MEAS_TIE * 100))
    print("   这些配置都是以前为别的目的建过、量过的 bit(阵列档、缓存档、MX 读口 / 行数研究),不是 DSE 挑出来去量的;DSE 现在的全局最优多半不在里面(见第五节)")
    allst = {m: [] for m in ("current", "strict", "augmented")}
    for name, kind, rows, st in res:
        print("-" * 118)
        print("【%s】 测量量 %s" % (name, kind))
        print("   %-22s %14s | %14s %8s | %14s %8s | %14s %8s" % ("配置", "实测(拍)", "current", "误差", "strict", "误差", "augmented", "误差"))
        for lab, m, pr, s in rows:
            print("   %-22s %14s | %14s %+7.1f%% | %14s %+7.1f%% | %14s %+7.1f%%" % (
                lab, f"{int(m):,}", f"{int(pr['current']):,}", pct(pr["current"], m), f"{int(pr['strict']):,}", pct(pr["strict"], m),
                f"{int(pr['augmented']):,}", pct(pr["augmented"], m)))
        if len(rows) == 2:
            (l0, m0, p0, _), (l1, m1, p1, _) = rows
            print("   差值(%s − %s):实测 %s,预测 current %s / strict %s(首 token 的绝对值只含层表里的算子,按差值比,见 DSE-逐算子标定 §5.4.13)" % (
                l0, l1, f"{int(m0 - m1):,}", f"{int(p0['current'] - p1['current']):,}", f"{int(p0['strict'] - p1['strict']):,}")
                  if kind.startswith("ttft") else "   差值(%s − %s):实测 %s,预测 current %s / strict %s" % (
                l0, l1, f"{int(m0 - m1):,}", f"{int(p0['current'] - p1['current']):,}", f"{int(p0['strict'] - p1['strict']):,}"))
        for mode in ("current", "strict", "augmented"):
            s = st[mode]
            allst[mode].append(s)
            print("   %-9s τ = %s,两两一致 %d / 相反 %d(预测平 %d、实测平 %d,共 %d 对);预测最优 %s,实测最优 %s,遗憾 %.2f%%%s" % (
                mode, "—" if s["tau"] != s["tau"] else "%+.2f" % s["tau"], s["C"], s["D"], s["tie_pred"], s["tie_meas"], s["pairs"], rows[s["h_pred"]][0], rows[s["h_meas"]][0],
                s["regret"] * 100, "" if s["same_opt"] else "  ← 不是实测最优"))
    print("-" * 118)
    for mode, ss in allst.items():
        C = sum(s["C"] for s in ss)
        D = sum(s["D"] for s in ss)
        print("   汇总 %-9s %d 组:两两一致 %d / 相反 %d;预测最优 = 实测最优 %d / %d;遗憾最大 %.2f%%" % (
            mode, len(ss), C, D, sum(s["same_opt"] for s in ss), len(ss), max(s["regret"] for s in ss) * 100))
    print("   不进统计(量过,但不是 DSE 的设计维度):")
    for a, b, c in RANK_EXCLUDED:
        print("     - %s:%s —— %s" % (a, b, c))
    print("-" * 118)
    print("   旧平台 / 混合平台(论文图 12 的 FPGA 面板;只看次序,现行常数是纯 PS 平台标的):")
    for name, rows, s in old:
        print("   【%s】 " % name + ";".join("%s 实测 %s / 预测 %s" % (lab, f"{int(m):,}", f"{int(p):,}") for lab, m, p in rows))
        print("      τ = %+.2f,一致 %d / 相反 %d;预测最优 %s,实测最优 %s,遗憾 %.2f%%%s" % (
            s["tau"], s["C"], s["D"], rows[s["h_pred"]][0], rows[s["h_meas"]][0], s["regret"] * 100,
            "" if s["same_opt"] else "  ← 不是实测最优"))


# ============================================================================================================
# 8. 出处表:每个标定常数由哪些测量定、怎么定、手定还是拟合;论文里每个误差数是不是标定点
# ============================================================================================================
#   (常数, 数据(工作负载 / 配置 / 日志), 方法, 状态);状态:fit = 本脚本按同一方法重拟合得到同值(或文档里的舍入),
#   hand = 手定(不由任何拟合产生),kept = 有拟合但现行值是手留的,struct = 结构量 / 微基准(不属于任何工作负载)
PROVENANCE = [
    ("CAL_CONV_BW / _ACT / _OUT / _OVL / _REUSE / _REUSE_T64 / _SEG / _CALL",
     "ResNet-50 64×32 1 MB 与 32×32 256 KB、VGG-16 32×32 256 KB / 64×32 1 MB / 64×32 512 KB 的逐层墙钟(按同次 conv_cyc 缩放)"
     "+ MobileNetV2 卷积合计 + ResNet-20 整模型", "网格最小化「整网 |误差| 最大值 + 0.3 × 五组逐层平均 |误差| 的平均」(§5.4.11 / §5.4.12 ④)",
     "kept:原网格(约 6 万点)不在仓库;本脚本 1,872,000 点的网格在同一目标下最优 3.12,现行常数 3.55"),
    ("CAL_CONV_SEG_HIDE = 1.3", "—", "手定", "hand"),
    ("CAL_POOL_K = 1.98", "VGG-16 / MobileNetV2 / ResNet-50(64×32、32×32)四个 pool 计数器", "四点 minimax(= 两端所需 K 的调和平均)", "fit(1.981)"),
    ("DW_BYTES_PER_CYC = 22.33", "MobileNetV2 dw 282,370 拍(2026-12-09 e1_mbv2_pdw.log)", "一点精确拟合;verify_calib 的锚点 280,100 是更早的一次", "fit"),
    ("CAL_MTX_EFF = 0.87", "DeiT-Small 投影 18,795,391 拍", "一点精确拟合", "fit(0.869)"),
    ("CAL_MTX_BW = 25.5", "Qwen FP16 解码三段投影(注意力 / FFN / lm_head)", "三点 minimax 给 26.02", "kept:现行 25.5 是手留的"),
    ("CAL_ATTN_EFF = 0.44、CAL_SM_K = 0.583", "DeiT-Small 注意力 / softmax", "各一点精确拟合", "fit(0.439 / 0.583)"),
    ("CAL_LN_A / C / E / D", "LayerNorm 七个锚点(GPT-2 / Qwen / Gemma 解码,DeiT T=197,GPT-2 / Gemma 预填充)",
     "四参数式相对最小二乘(board_inv/ln_fit.py)", "fit"),
    ("CAL_MX_CALL = 310", "Qwen MXINT8 解码三段(注意力 / FFN / lm_head,256 位 8 行)", "步长 10 的 minimax(board_inv/qkav_split.py)", "fit"),
    ("CAL_DEC_MVM_CALL = 491", "Qwen 解码注意力轮询 381,660 / 383,013 拍(672 次调用,基数 52,488)", "两点平均", "fit"),
    ("CAL_UPSIZE_L = 36", "GPT-2 Tout 8 三段投影(混合平台)", "当时的拟合", "kept:纯 PS 平台的同一组数给 33"),
    ("CAL_ELEM_CALL / LINE / BEAT / LUT", "ELEMBENCH 微基准 84 个合成形状", "最小二乘", "struct"),
    ("CAL_GLUE_FRAC = 0.08", "2026-09 PL 平台上主机胶水的占比", "手定", "hand(数据过期,平台已换)"),
    ("platform_only_gain = 0.013", "Qwen FP16 HP3 研究 bit −1.2%", "一点", "fit(单点)"),
    ("层表 cpu_per_token(Qwen fp16 / mx)", "Qwen -DPROF 对照测时版的残差(i1_qwen_*_prof_ctrl)", "总数减去已建模的段", "fit(只有 Qwen 有;GPT-2 / Gemma 为 0)"),
    ("成本:CAL_SOC_BASE_LUT int8 / fp16", "cnn_pso_p32 / llm_pso 两颗 post-route", "一颗一个", "fit(每种精度一颗)"),
]
#   论文里的误差数 → 是不是标定点(bare_jrnl_new_sample4_v1210.tex;只读)
PAPER_NUMBERS = [
    ("摘要 / 结论 / §VII-D:FPGA 延迟 0.6–5.8%(图 dseacc 的 5 点)", "全是标定点",
     "ResNet-20 整模型、VGG-16 64×32 1 MB 逐层进卷积拟合;DeiT(= ViT 的同一次运行)定 MTX_EFF / ATTN / SM / LN;Qwen 解码定 MTX_BW / LN"),
    ("§VII-D:7 个模型整模型 3.1% 平均 / 5.3% 最大", "全是标定点", "verify_calib 的整模型点,每个模型都有常数用它定"),
    ("§VII-D:GPT-2 解码已建模算子 1.5% 以内", "半留出", "投影留出;LN 锚点里有 GPT-2 解码"),
    ("§VII-D 留出:GPT-2 预填充投影 −5.7%", "留出(但符号要核)", "现行常数给注意力 / FFN 投影 +5.6% / +5.4%(三段合计 +5.2%)"),
    ("§VII-D 留出:MXFP4 Qwen 解码 −0.3%", "留出(混合平台)", "CAL_MX_CALL 只用 MXINT8 三段"),
    ("表 VI 成本 0.03–0.9%", "基座按每精度一颗标;Qwen 那行 † 是基座本身", "其余各行基座留出,但加速器部分是同一配置的 OOC 数(不是没建过的配置)"),
    ("图 12 FPGA 面板(排序)", "旧平台", "ResNet-20 / VGG-16 候选是 PL-DDR4 的数,ViT / DeiT / GPT-2 是混合平台的数;ASIC 面板是虚拟占位"),
]


def print_prov(refit):
    print("=" * 118)
    print("一、标定常数的出处(状态 fit = 本脚本按同一方法在全部数据上重拟合得到同值)")
    for name, data, how, st in PROVENANCE:
        print("   - %s\n       数据:%s\n       方法:%s\n       状态:%s" % (name, data, how, st))
    keys = [k for k in FALLBACK] + ["CAL_LN_A", "CAL_LN_C", "CAL_LN_E", "CAL_LN_D"] + list(CONV_KEYS)
    cur = current_constants()
    print("   现行 vs 同法重拟合(全部数据):" + ";".join("%s %g→%g" % (k.replace("CAL_", ""), float(cur[k]), float(refit[k]))
                                              for k in keys if abs(float(cur[k]) - float(refit[k])) > 1e-3 * max(1.0, abs(float(cur[k])))))
    print("   论文里的误差数:")
    for a, b, c in PAPER_NUMBERS:
        print("     - %s → %s(%s)" % (a, b, c))


# ============================================================================================================
# 9. 统一重建之后的板上清单(RUN_PLAN)和 DSE 事先登记的预测(PREREG,dse_validation_prereg.json)
# ============================================================================================================
def _c(tout, tin, buf, rd, fmt):
    return dict(Tout=tout, Tin=tin, buf=buf, rd=rd, conv_wt=rd, fmt=fmt)


def _l(tout, rd, rows=1, fmt="fp16", mx=None):
    d = dict(Tout=tout, Tin=tout, rd=rd, gemm_rows=rows, fmt=fmt)
    if mx:
        d.update(rows=mx[0], mx_rd=mx[1])
    return d


K1M, K512, K256, K64 = 1 << 20, 1 << 19, 1 << 18, 1 << 16
#   (组, 步骤名 = 板上日志 board_<步骤>.txt, 清单 / 固件, bit, bit 的状态, 模型, 硬件, 测量量, 角色)
#   角色:h_DSE = 交付的 DSE 选择;opt = DSE 的全局 / 严格最优(交付没取);ctl = 对照(历史 bit 或研究 bit);emu = 固件模拟的对照
#   新 = 统一重建里第一次建;有 = 已验、沿用。CNN 要测时版固件(TCLKRAW;run_all_manifests 的 *_timed 步骤那种宏:-DPROF -DHW_CNT -DCYC_PER_MS=100000)
RUN_PLAN = [
    ("ResNet-20", "resnet20", "resnet20", "p32fb64rd512", "新", "resnet20", _c(32, 32, K64, 512, "int8"), "twoimg", "h_DSE"),
    ("ResNet-20", "resnet20_rd256", "resnet20_rd256", "p32fb64", "有", "resnet20", _c(32, 32, K64, 256, "int8"), "twoimg", "ctl"),
    ("ResNet-20", "resnet20_buf256", "resnet20_buf256", "p32f", "有", "resnet20", _c(32, 32, K256, 256, "int8"), "twoimg", "ctl"),
    ("ResNet-20", "E1_resnet20_t64rd512", "新清单:resnet20 的固件 / 权重包按 Tin 64 重新生成", "p64rd512", "新(研究 bit,本来就建)",
     "resnet20", _c(32, 64, K1M, 512, "int8"), "twoimg", "opt"),
    ("VGG-16", "vgg16_w4_timed", "vgg16 + 测时版 INT4 固件(-DWT_CACHE_BYTES=1048576 -DC8_WTDW=4)", "p64w4rd512", "新",
     "vgg16", _c(32, 64, K1M, 512, "int4w"), "tclkraw", "h_DSE"),
    ("VGG-16", "E2_vgg16_w4_b512emu", "vgg16 + 测时版 INT4 固件 -DWT_CACHE_BYTES=524288", "p64w4rd512", "新",
     "vgg16", _c(32, 64, K512, 512, "int4w"), "tclkraw", "opt"),
    ("VGG-16", "vgg16_rd512_timed", "vgg16_rd512 + 测时版 INT8 固件", "p64rd512", "新", "vgg16", _c(32, 64, K1M, 512, "int8"), "tclkraw", "ctl"),
    ("VGG-16", "vgg16_1mb_timed", "vgg16_int8 + 测时版", "p64", "有", "vgg16", _c(32, 64, K1M, 256, "int8"), "tclkraw", "ctl"),
    ("VGG-16", "vgg16_buf512", "vgg16_buf512", "p64b512", "有", "vgg16", _c(32, 64, K512, 256, "int8"), "tclkraw", "ctl"),
    ("VGG-16", "E2c_vgg16_int8_b512emu", "vgg16_int8 + 测时版 INT8 固件 -DWT_CACHE_BYTES=524288", "p64", "有",
     "vgg16", _c(32, 64, K512, 256, "int8"), "tclkraw", "emu"),
    ("VGG-16", "vgg16_t32_w4_timed", "vgg16_t32 + 测时版", "p32w4", "新", "vgg16", _c(32, 32, K256, 256, "int4w"), "tclkraw", "ctl"),
    ("VGG-16", "vgg16_t32_timed", "vgg16_t32_int8 + 测时版", "p32", "有", "vgg16", _c(32, 32, K256, 256, "int8"), "tclkraw", "ctl"),
    ("VGG-16", "vgg16_t32_buf512", "vgg16_t32_buf512", "p32b512", "有", "vgg16", _c(32, 32, K512, 256, "int8"), "tclkraw", "ctl"),
    ("ResNet-50", "resnet50", "resnet50", "p64w4rd512", "新", "resnet50", _c(32, 64, K1M, 512, "int4w"), "tclkraw", "h_DSE"),
    ("ResNet-50", "resnet50_rd512", "resnet50_rd512", "p64rd512", "新", "resnet50", _c(32, 64, K1M, 512, "int8"), "tclkraw", "ctl"),
    ("ResNet-50", "resnet50_int8", "resnet50_int8", "p64", "有", "resnet50", _c(32, 64, K1M, 256, "int8"), "tclkraw", "ctl"),
    ("ResNet-50", "resnet50_t32", "resnet50_t32", "p32w4", "新", "resnet50", _c(32, 32, K256, 256, "int4w"), "tclkraw", "ctl"),
    ("ResNet-50", "resnet50_t32_256k", "resnet50_t32_int8", "p32", "有", "resnet50", _c(32, 32, K256, 256, "int8"), "tclkraw", "ctl"),
    ("ResNet-50", "resnet50_t32_buf512", "resnet50_t32_buf512", "p32b512", "有", "resnet50", _c(32, 32, K512, 256, "int8"), "tclkraw", "ctl"),
    ("Qwen", "qwen05b_mx", "qwen05b_mx", "llm_mx_pso(8 行 512)", "新", "qwen05b", _l(16, 512, mx=(8, 512), fmt="dse"), "decode", "h_DSE"),
    ("Qwen", "qwen05b_rd512", "qwen05b_rd512", "llm_rd512_pso", "新", "qwen05b", _l(16, 512, rows=2), "decode", "ctl"),
    ("Qwen", "qwen05b", "qwen05b", "llm_pso", "有", "qwen05b", _l(16, 256), "decode", "ctl"),
    ("Qwen base", "qwen05b_base_mx", "qwen05b_base_mx", "llm_mx_pso", "新", "qwen05b_base", _l(16, 512, mx=(8, 512), fmt="dse"), "decode", "h_DSE"),
    ("Qwen base", "qwen05b_base", "qwen05b_base", "llm_pso", "有", "qwen05b_base", _l(16, 256), "decode", "ctl"),
    ("GPT-2", "gpt2_small_mx", "gpt2_small_mx", "gpt2_mx_pso", "新", "gpt2_small", _l(16, 512, mx=(8, 512), fmt="dse"), "decode", "h_DSE"),
    ("GPT-2", "gpt2_small_rd512", "gpt2_small_rd512", "gpt2_rd512_pso", "新", "gpt2_small", _l(16, 512, rows=2), "decode", "ctl"),
    ("GPT-2", "gpt2_small", "gpt2_small", "gpt2_pso", "有", "gpt2_small", _l(16, 256), "decode", "ctl"),
    ("Gemma", "gemma3_270m_mx", "gemma3_270m_mx", "gpt2_mx_pso", "新", "gemma3_270m", _l(16, 512, mx=(8, 512), fmt="dse"), "decode", "h_DSE"),
    ("Gemma", "gemma3_270m_rd512", "gemma3_270m_rd512", "gpt2_rd512_pso", "新", "gemma3_270m", _l(16, 512, rows=2), "decode", "ctl"),
    ("Gemma", "gemma3_270m", "gemma3_270m", "gpt2_pso", "有", "gemma3_270m", _l(16, 256), "decode", "ctl"),
    ("DeiT-Small", "deit_small_mx", "deit_small_mx", "deit_mx_pso", "新", "deit_small", _l(16, 512, mx=(8, 512), fmt="dse"), "prof_ms", "h_DSE"),
    ("DeiT-Small", "deit_small", "deit_small", "deit_pso", "有", "deit_small", _l(16, 256), "prof_ms", "ctl"),
    ("ViT-Small", "vit_small_mx", "vit_small_mx", "deit_mx_pso", "新", "vit_small", _l(16, 512, mx=(8, 512), fmt="dse"), "prof_ms", "h_DSE"),
    ("ViT-Small", "vit_small", "vit_small", "deit_pso", "有", "vit_small", _l(16, 256), "prof_ms", "ctl"),
]
#   LLM 的首 token:同一组、同一份日志再读 TTFT_RAW(Qwen / Gemma 的固件 12-09 起也打),组名加「首 token」
TTFT_GROUPS = ("Qwen", "GPT-2", "Gemma")
PREREG_JSON = os.path.join(HERE, "dse_validation_prereg.json")


def plan_rows():
    rows = list(RUN_PLAN)
    for r in RUN_PLAN:
        if r[0] in TTFT_GROUPS:
            rows.append((r[0] + " 首 token", r[1], r[2], r[3], r[4], r[5], r[6], "ttft_raw", r[8]))
    return rows


def compute_prereg():
    out = []
    for g, step, man, bit, st, model, hw, kind, role in plan_rows():
        out.append({"group": g, "step": step, "manifest": man, "bit": bit, "bit_status": st, "model": model,
                    "hw": hw, "kind": kind, "role": role, "pred": round(pred_for(model, hw, kind), 1)})
    return out


def print_plan(pre, logs=None, only_existing=False):
    print("=" * 118)
    print("五、统一重建之后:板上要跑的(步骤 → 测量量)、DSE 事先登记的预测%s" % ("、实测" if logs else ""))
    print("   预测是现行常数下的数(%s 在 bit 建出来之前写好入库);胶水 %.0f%% 算在 CNN / DeiT 的整模型里;LLM 的解码 / 首 token 按 %d 个 token 的提示"
          % (os.path.basename(PREREG_JSON), dse.CAL_GLUE_FRAC * 100, LLM_PROMPT))
    meas = {}
    if only_existing:
        pre = [e for e in pre if e["bit_status"] == "有"]
    if logs:
        for e in pre:
            f = os.path.join(logs, "board_%s.txt" % e["step"])
            if os.path.isfile(f):
                meas[(e["group"], e["step"])] = MEAS_READ[e["kind"]](io.open(f, encoding="utf-8", errors="replace").read())
    groups = []
    for e in pre:
        if e["group"] not in groups:
            groups.append(e["group"])
    summary = []
    for g in groups:
        es = [e for e in pre if e["group"] == g]
        print("-" * 118)
        print("【%s】 测量量 %s" % (g, es[0]["kind"]))
        for e in es:
            m = meas.get((g, e["step"]))
            print("   %-6s %-24s bit %-22s(%s) 预测 %14s%s" % (
                e["role"], e["step"], e["bit"], e["bit_status"], f"{int(e['pred']):,}",
                "" if not logs else ("  实测 %14s  %+6.1f%%" % (f"{int(m):,}", pct(e["pred"], m)) if m else "  实测 缺")))
        got = [(e, meas.get((g, e["step"]))) for e in es if e["role"] != "emu"]
        got = [(e, m) for e, m in got if m]
        if logs and len(got) >= 2:
            s = rank_stats([e["pred"] for e, _ in got], [m for _, m in got])
            hd = [i for i, (e, _) in enumerate(got) if e["role"] == "h_DSE"]
            reg_d = (got[hd[0]][1] / min(m for _, m in got) - 1) if hd else None
            print("   τ = %s,一致 %d / 相反 %d;预测最优 %s,实测最优 %s;遗憾(预测最优)%.2f%%%s" % (
                "—" if s["tau"] != s["tau"] else "%+.2f" % s["tau"], s["C"], s["D"], got[s["h_pred"]][0]["step"], got[s["h_meas"]][0]["step"],
                s["regret"] * 100, "" if reg_d is None else ";遗憾(交付的 h_DSE)%.2f%%" % (reg_d * 100)))
            summary.append((g, s, reg_d))
    if logs and summary:
        print("-" * 118)
        print("   汇总:%d 组,两两一致 %d / 相反 %d;预测最优 = 实测最优 %d 组;遗憾最大 %.2f%%(预测最优)/ %.2f%%(交付)" % (
            len(summary), sum(s["C"] for _, s, _ in summary), sum(s["D"] for _, s, _ in summary), sum(s["same_opt"] for _, s, _ in summary),
            max(s["regret"] for _, s, _ in summary) * 100, max((r or 0) for _, _, r in summary) * 100))
    return summary


# ============================================================================================================
# 9. DSE 硬件排序实验(改进清单第 53 条,owner 2026-12-10 选完整档;docs/rtl-cleanup/2026-12-10-dse-validation.md §8)
# ============================================================================================================
#   三个工作负载(CNN = VGG-16、ViT = DeiT-S、LLM = GPT-2)各约 10 个候选,包括 DSE 预测排在最前面的几档;每个候选在板上真跑。
#   候选的来源三种:现有 / 重建清单里本来就建的 bit;排序实验另建的 3 颗(p64w4、deit_mx256、gpt2_mx256);
#   同一颗 bit 上只换固件模拟的(忠实性见下),固件 md5 登记在 RANK_FW(run_all_manifests.ps1 -Ranking 开跑前核对)。
#   固件模拟的两种:
#     · 卷积权重缓存:固件按 WT_CACHE_BYTES 切批(-DWT_CACHE_BYTES)。bit 的缓存只提供容量,DSE 的缓存档也只是按这个切批算;
#       大缓存的 bit + 小缓存的切批 = 小缓存的那颗(数据流、DRAM 流量、起跑次数都相同)。对照:E2c(p64 + 512 KB 切批)vs vgg16_buf512(p64b512 真 bit)。
#       下限:缓存要装得下最大一层的一个输出组(64×32 上 INT8 147,456 B、INT4 73,728 B),所以 INT8 最小 256 KB、INT4 最小 128 KB。
#     · MX 阵列行数:8 行的 bit 上每次 MX 调用只交 r 个 token(-DMX_CHUNK=r)。权重流遍数 = ⌈T / r⌉,和 r 行的阵列相同;激活逐 token 量化,
#       结果逐位不变。DSE 的 MX 模型本来就按「每遍一份固定开销 CAL_MX_CALL」算(dse.mx_proj_cycles 的 passes·CAL_MX_CALL),
#       所以分批调用正是 DSE 对 r 行阵列的那个模型;真 r 行阵列一次调用里的遍间开销若比一次完整调用小,模拟就偏慢,
#       上界 = (⌈T / r⌉ − 1) × MX 投影数 × CAL_MX_CALL(emu_bound,登记在每一条里;两条的预测差小于两者 emu_bound 之和的那一对记「模拟敏感」,单列)。
#   GPT-2 的测量量是 T = 63 的预填充(固件 -DPROMPT64 印 [TTFT_RAW cycles=]):DSE 对 GPT-2 的目标就是层表走一遍(token 64),
#     预测取 prefill 看法、prompt_len 63。已知:这一档板上有大块 CPU 时间(注意力里的重排,docs/DSE-逐算子标定.md §1.6)DSE 不建模,
#     绝对误差会大;排序只看次序,不受同一份固件里不变的那部分影响。
RANK_TAG = "ranking"
RANK_FW = {
    #   键: (产物, md5, 编法)  —— 都在 WSL 里编(bash sdk/baremetal/build_qwen.sh ...),2026-12-10 编出来的值
    "vgg_w4_1m":  ("sdk/baremetal/build/acc_vgg16_pc_t64_w4_hwcnt.bin", "da9830d32803419b342abaa14afef7b6",
                   "acc_vgg16_pc_t64 '-DNRUN=130 -DWT_CACHE_BYTES=1048576 -DC8_WTDW=4 -DPROF -DHW_CNT -DCYC_PER_MS=100000' acc_vgg16_pc_t64_w4_hwcnt"),
    "vgg_w4_512k": ("sdk/baremetal/build/acc_vgg16_pc_t64_w4_hwcnt_b512.bin", "6efcc3daec045c5439cf71acf1bbe171",
                    "acc_vgg16_pc_t64 '-DNRUN=130 -DWT_CACHE_BYTES=524288 -DC8_WTDW=4 -DPROF -DHW_CNT -DCYC_PER_MS=100000' acc_vgg16_pc_t64_w4_hwcnt_b512"),
    "vgg_w4_256k": ("sdk/baremetal/build/acc_vgg16_pc_t64_w4_hwcnt_b256.bin", "607443ab6ccf291aef51bb353d65d2ee",
                    "acc_vgg16_pc_t64 '-DNRUN=130 -DWT_CACHE_BYTES=262144 -DC8_WTDW=4 -DPROF -DHW_CNT -DCYC_PER_MS=100000' acc_vgg16_pc_t64_w4_hwcnt_b256"),
    "vgg_w4_128k": ("sdk/baremetal/build/acc_vgg16_pc_t64_w4_hwcnt_b128.bin", "665d8c09e7fcea2476de3888f41af9ca",
                    "acc_vgg16_pc_t64 '-DNRUN=130 -DWT_CACHE_BYTES=131072 -DC8_WTDW=4 -DPROF -DHW_CNT -DCYC_PER_MS=100000' acc_vgg16_pc_t64_w4_hwcnt_b128"),
    "vgg_i8_1m":  ("sdk/baremetal/build/acc_vgg16_pc_t64_hwcnt.bin", "713bbb9bbc5f5677525eec8d022f7dbb",
                   "acc_vgg16_pc_t64 '-DNRUN=130 -DWT_CACHE_BYTES=1048576 -DPROF -DHW_CNT -DCYC_PER_MS=100000' acc_vgg16_pc_t64_hwcnt"),
    "vgg_i8_512k": ("sdk/baremetal/build/acc_vgg16_pc_t64_hwcnt_b512.bin", "6549d3870b71b5f416f87ab894cd2c61",
                    "acc_vgg16_pc_t64 '-DNRUN=130 -DWT_CACHE_BYTES=524288 -DPROF -DHW_CNT -DCYC_PER_MS=100000' acc_vgg16_pc_t64_hwcnt_b512"),
    "vgg_i8_256k": ("sdk/baremetal/build/acc_vgg16_pc_t64_hwcnt_b256.bin", "b80ca853741cd21fbfa1366b635837a2",
                    "acc_vgg16_pc_t64 '-DNRUN=130 -DWT_CACHE_BYTES=262144 -DPROF -DHW_CNT -DCYC_PER_MS=100000' acc_vgg16_pc_t64_hwcnt_b256"),
    "vgg32_w4":   ("sdk/baremetal/build/acc_vgg16_pc_t32_w4_hwcnt.bin", "df9b3e79839a42f53fbb76e24d3b9c7c",
                   "acc_vgg16_pc_t32 '-DDATREUSE=1 -DWT_CACHE_BYTES=262144 -DC8_WTDW=4 -DPROF -DHW_CNT -DCYC_PER_MS=100000' acc_vgg16_pc_t32_w4_hwcnt"),
    "vgg32_i8":   ("sdk/baremetal/build/acc_vgg16_pc_t32_hwcnt.bin", "d9fee2d4c5a6b5dfb929ead79799ec56",
                   "acc_vgg16_pc_t32 '-DDATREUSE=1 -DWT_CACHE_BYTES=262144 -DPROF -DHW_CNT -DCYC_PER_MS=100000' acc_vgg16_pc_t32_hwcnt"),
}
_DEIT_FW = ("-DBOARD -DINVAL_FENCE -DTRP_QKT -DTRP_BARRIER -DTOUT16 -DGELU_LUT -DHW_ELEM_GELU -DMULTITILE -DRED_MAX=320 -DOFFLOAD_QCOPY "
            "-DOFFLOAD_RESID -DBIAS_HOIST -DPROF -DCYC_PER_MS=100000 -DUART_BIT_DIV=99 -DMXW")
#   GPT-2 的 RANK_FW 编法带 -DMX_BIAS_TILE:2026-12-17 起模板默认走逐 token 的硬件偏置加(proj() / hw_elem_add_tok),
#     登记的 md5 是那之前「CPU 铺偏置」的固件;加这个宏编出来逐字节等于登记值(12-17 在 WSL 里 6 颗都核过)。
#     新固件上的排序结果另记在 docs/paper-data-2026-12-17/mx-bias-hw.md,不改这里的登记。
_GPT2_FW = ("-DBOARD -DNO_SETTLE -DMULTITILE -DKV_CACHE -DTOUT16 -DMXW -DMX_BIAS_TILE%s -DUART_BIT_DIV=99 -DHW_RESID -DRED_MAX=512 -DKV_KT -DHW_ARGMAX "
            "-DHW_ELEM_GELU_NEW -DPROMPT64")
for _r, _m in ((4, ("e74fc478e03c7089cca5fa331256402c", "b8e15595b5c495ad9f61c765e974b24b", "e7283108418e04d32cfe2923a69b2823", "72ea5691773b3c7f03be2fddb6223aee")),
               (2, ("6f915554720e2409868d907f220367f9", "f553847bb5e215252a30d733d95f2956", "15528dce90b42226d3058811c62da1e9", "af0dbf673ee55959d55afad7a11ffad3")),
               (1, ("e38c5dcd1603ee112dc11af61570b8f9", "caf6beb3ddbd8be47e064d64c27254f6", "87f9ec8811314a5db7a9f55d2872e90c", "cebc0bccb99631af9c695f96a728e88d"))):
    RANK_FW["deit_mx_c%d" % _r] = ("sdk/baremetal/build/acc_deit_mx_c%d.bin" % _r, _m[0],
                                   "acc_deit '%s -DMX_CHUNK=%d' acc_deit_mx_c%d" % (_DEIT_FW, _r, _r))
    RANK_FW["deit_mx256_c%d" % _r] = ("sdk/baremetal/build/acc_deit_mx256_c%d.bin" % _r, _m[1],
                                      "acc_deit '%s -DMX_LAYOUT=deit_layout_mx256.h -DMX_CHUNK=%d' acc_deit_mx256_c%d" % (_DEIT_FW, _r, _r))
    RANK_FW["gpt2_mx_p64_c%d" % _r] = ("sdk/baremetal/build/acc_gpt2_mx_p64_c%d.bin" % _r, _m[2],
                                       "acc_gpt2 '%s -DMX_CHUNK=%d' acc_gpt2_mx_p64_c%d" % (_GPT2_FW % "", _r, _r))
    RANK_FW["gpt2_mx256_p64_c%d" % _r] = ("sdk/baremetal/build/acc_gpt2_mx256_p64_c%d.bin" % _r, _m[3],
                                          "acc_gpt2 '%s -DMX_CHUNK=%d' acc_gpt2_mx256_p64_c%d" % (_GPT2_FW % " -DMX_LAYOUT=gpt2_layout_mx256.h", _r, _r))

_EX, _PLAN, _NEW = "有", "重建清单", "新(排序实验)"
_W4, _I8 = "int4w", "int8"
#   (组, 步骤 = 板上日志 board_<步骤>.txt, 清单, RANK_FW 的键(None = 清单自己的固件), bit, bit 的来历, 模型, 硬件, 测量量, 角色, MX_CHUNK)
#   角色:cand = 参加排序的候选;emu_ctl = 固件模拟的对照(和真 bit 那一条比,不进排序);chk = 新 bit 的 golden 核对(不进排序)
#   同一次板上运行已经在 RUN_PLAN / run_all 里的,步骤名照用(一份日志两处读),不重跑。
RANK_PLAN = [
    ("VGG-16", "E2_vgg16_w4_b512emu", "vgg16", "vgg_w4_512k", "p64w4rd512", _PLAN, "vgg16", _c(32, 64, K512, 512, _W4), "tclkraw", "cand", 0),
    ("VGG-16", "vgg16_w4_timed", "vgg16", "vgg_w4_1m", "p64w4rd512", _PLAN, "vgg16", _c(32, 64, K1M, 512, _W4), "tclkraw", "cand", 0),
    ("VGG-16", "R_vgg16_w4_rd512_b256", "vgg16", "vgg_w4_256k", "p64w4rd512", _PLAN, "vgg16", _c(32, 64, K256, 512, _W4), "tclkraw", "cand", 0),
    ("VGG-16", "R_vgg16_w4_rd512_b128", "vgg16", "vgg_w4_128k", "p64w4rd512", _PLAN, "vgg16", _c(32, 64, 1 << 17, 512, _W4), "tclkraw", "cand", 0),
    ("VGG-16", "R_vgg16_w4_rd256_b512", "vgg16_w4_rd256", "vgg_w4_512k", "p64w4", _NEW, "vgg16", _c(32, 64, K512, 256, _W4), "tclkraw", "cand", 0),
    ("VGG-16", "R_vgg16_w4_rd256_1m", "vgg16_w4_rd256", "vgg_w4_1m", "p64w4", _NEW, "vgg16", _c(32, 64, K1M, 256, _W4), "tclkraw", "cand", 0),
    ("VGG-16", "R_vgg16_w4_rd256_b256", "vgg16_w4_rd256", "vgg_w4_256k", "p64w4", _NEW, "vgg16", _c(32, 64, K256, 256, _W4), "tclkraw", "cand", 0),
    ("VGG-16", "vgg16_rd512_timed", "vgg16_rd512", "vgg_i8_1m", "p64rd512", _PLAN, "vgg16", _c(32, 64, K1M, 512, _I8), "tclkraw", "cand", 0),
    ("VGG-16", "R_vgg16_i8_rd512_b512", "vgg16_rd512", "vgg_i8_512k", "p64rd512", _PLAN, "vgg16", _c(32, 64, K512, 512, _I8), "tclkraw", "cand", 0),
    ("VGG-16", "R_vgg16_i8_rd512_b256", "vgg16_rd512", "vgg_i8_256k", "p64rd512", _PLAN, "vgg16", _c(32, 64, K256, 512, _I8), "tclkraw", "cand", 0),
    ("VGG-16", "vgg16_t32_w4_timed", "vgg16_t32", "vgg32_w4", "p32w4", _PLAN, "vgg16", _c(32, 32, K256, 256, _W4), "tclkraw", "cand", 0),
    ("VGG-16", "vgg16_1mb_timed", "vgg16_int8", "vgg_i8_1m", "p64", _EX, "vgg16", _c(32, 64, K1M, 256, _I8), "tclkraw", "cand", 0),
    ("VGG-16", "vgg16_buf512", "vgg16_buf512", None, "p64b512", _EX, "vgg16", _c(32, 64, K512, 256, _I8), "tclkraw", "cand", 0),
    ("VGG-16", "E2c_vgg16_int8_b512emu", "vgg16_int8", "vgg_i8_512k", "p64", _EX, "vgg16", _c(32, 64, K512, 256, _I8), "tclkraw", "emu_ctl", 0),
    ("VGG-16", "vgg16_t32_buf512", "vgg16_t32_buf512", None, "p32b512", _EX, "vgg16", _c(32, 32, K512, 256, _I8), "tclkraw", "cand", 0),
    ("VGG-16", "vgg16_t32_timed", "vgg16_t32_int8", "vgg32_i8", "p32", _EX, "vgg16", _c(32, 32, K256, 256, _I8), "tclkraw", "cand", 0),
    ("DeiT-S", "deit_small_mx", "deit_small_mx", None, "deit_mx_pso", _PLAN, "deit_small", _l(16, 512, mx=(8, 512), fmt="dse"), "prof_ms", "cand", 0),
    ("DeiT-S", "R_deit_mx256", "deit_small_mx256", None, "deit_mx256_pso", _NEW, "deit_small", _l(16, 256, mx=(8, 256), fmt="dse"), "prof_ms", "cand", 0),
    ("DeiT-S", "R_deit_mx_c4", "deit_small_mx", "deit_mx_c4", "deit_mx_pso", _PLAN, "deit_small", _l(16, 512, mx=(4, 512), fmt="dse"), "prof_ms", "cand", 4),
    ("DeiT-S", "deit_small", "deit_small", None, "deit_pso", _EX, "deit_small", _l(16, 256), "prof_ms", "cand", 0),
    ("DeiT-S", "R_deit_mx256_c4", "deit_small_mx256", "deit_mx256_c4", "deit_mx256_pso", _NEW, "deit_small", _l(16, 256, mx=(4, 256), fmt="dse"), "prof_ms", "cand", 4),
    ("DeiT-S", "R_deit_mx_c2", "deit_small_mx", "deit_mx_c2", "deit_mx_pso", _PLAN, "deit_small", _l(16, 512, mx=(2, 512), fmt="dse"), "prof_ms", "cand", 2),
    ("DeiT-S", "R_deit_mx256_c2", "deit_small_mx256", "deit_mx256_c2", "deit_mx256_pso", _NEW, "deit_small", _l(16, 256, mx=(2, 256), fmt="dse"), "prof_ms", "cand", 2),
    ("DeiT-S", "R_deit_mx_c1", "deit_small_mx", "deit_mx_c1", "deit_mx_pso", _PLAN, "deit_small", _l(16, 512, mx=(1, 512), fmt="dse"), "prof_ms", "cand", 1),
    ("DeiT-S", "R_deit_fp16_t8", "deit_small_t8", None, "deit_t8_pso", _PLAN, "deit_small", _l(8, 256), "prof_ms", "cand", 0),
    ("DeiT-S", "R_deit_mx256_c1", "deit_small_mx256", "deit_mx256_c1", "deit_mx256_pso", _NEW, "deit_small", _l(16, 256, mx=(1, 256), fmt="dse"), "prof_ms", "cand", 1),
    ("GPT-2", "R_gpt2_mx_p64", "gpt2_small_mx_p64", None, "gpt2_mx_pso", _PLAN, "gpt2_small", _l(16, 512, mx=(8, 512), fmt="dse"), "ttft_raw63", "cand", 0),
    ("GPT-2", "R_gpt2_mx256_p64", "gpt2_small_mx256_p64", None, "gpt2_mx256_pso", _NEW, "gpt2_small", _l(16, 256, mx=(8, 256), fmt="dse"), "ttft_raw63", "cand", 0),
    ("GPT-2", "R_gpt2_mx_p64_c4", "gpt2_small_mx_p64", "gpt2_mx_p64_c4", "gpt2_mx_pso", _PLAN, "gpt2_small", _l(16, 512, mx=(4, 512), fmt="dse"), "ttft_raw63", "cand", 4),
    ("GPT-2", "R_gpt2_rd512_p64", "gpt2_small_rd512_p64", None, "gpt2_rd512_pso", _PLAN, "gpt2_small", _l(16, 512, rows=2), "ttft_raw63", "cand", 0),
    ("GPT-2", "R_gpt2_fp16_p64", "gpt2_small_p64", None, "gpt2_pso", _EX, "gpt2_small", _l(16, 256), "ttft_raw63", "cand", 0),
    ("GPT-2", "R_gpt2_mx256_p64_c4", "gpt2_small_mx256_p64", "gpt2_mx256_p64_c4", "gpt2_mx256_pso", _NEW, "gpt2_small", _l(16, 256, mx=(4, 256), fmt="dse"), "ttft_raw63", "cand", 4),
    ("GPT-2", "R_gpt2_mx_p64_c2", "gpt2_small_mx_p64", "gpt2_mx_p64_c2", "gpt2_mx_pso", _PLAN, "gpt2_small", _l(16, 512, mx=(2, 512), fmt="dse"), "ttft_raw63", "cand", 2),
    ("GPT-2", "R_gpt2_mx256_p64_c2", "gpt2_small_mx256_p64", "gpt2_mx256_p64_c2", "gpt2_mx256_pso", _NEW, "gpt2_small", _l(16, 256, mx=(2, 256), fmt="dse"), "ttft_raw63", "cand", 2),
    ("GPT-2", "R_gpt2_mx_p64_c1", "gpt2_small_mx_p64", "gpt2_mx_p64_c1", "gpt2_mx_pso", _PLAN, "gpt2_small", _l(16, 512, mx=(1, 512), fmt="dse"), "ttft_raw63", "cand", 1),
    ("GPT-2", "R_gpt2_mx256_p64_c1", "gpt2_small_mx256_p64", "gpt2_mx256_p64_c1", "gpt2_mx256_pso", _NEW, "gpt2_small", _l(16, 256, mx=(1, 256), fmt="dse"), "ttft_raw63", "cand", 1),
    ("GPT-2", "R_gpt2_mx256", "gpt2_small_mx256", None, "gpt2_mx256_pso", _NEW, "gpt2_small", _l(16, 256, mx=(8, 256), fmt="dse"), "decode", "chk", 0),
]
RANK_BUF_EMU = ("vgg_w4_512k", "vgg_w4_256k", "vgg_w4_128k", "vgg_i8_512k", "vgg_i8_256k")   # 比 bit 的缓存小的切批
RANK_T = {"deit_small": 197, "gpt2_small": 63}      # 一次前向的 token 数(MX_CHUNK 的分批数按它算)
RANK_TOPK = (1, 3)


def rank_pred(model, hw, kind):
    if kind == "ttft_raw63":
        return dse_pred(model, hw, "prefill", 63)
    return pred_for(model, hw, kind)


def _n_mx_proj(model):
    """层表里走 MX 算子的投影个数(DSE 的精度选择;GPT-2 / DeiT-S 都是 12 层 × 4 = 48)。"""
    a = dse_choice(model)
    n = 0
    for L in _net(model)["layers"]:
        if L.get("type") != "proj":
            continue
        k = "head" if L["name"] == "lm_head" else L["name"].split("_", 1)[-1]
        cls = {"up": "ffn_up", "dn": "ffn_down"}.get(k, k)
        if cls not in a and cls in ("qkv", "o"):
            cls = "attn"
        n += a.get(cls, "fp16") != "fp16"
    return n


def emu_bound(model, chunk):
    """MX_CHUNK 模拟比真 r 行阵列可能多出的拍数上界:每个 MX 投影多 ⌈T / r⌉ − 1 次起跑,每次按一整份 CAL_MX_CALL 算。"""
    if not chunk:
        return 0
    return (-(-RANK_T[model] // chunk) - 1) * _n_mx_proj(model) * dse.CAL_MX_CALL


def dse_rank(model, hw):
    """候选在 DSE 自己的可选集合里排第几(按 DSE 的目标函数,不钉硬件时的 unified_best 记录;没有完全相同的记录时给插入位置)
    → (名次, 可选集合大小, 这一档在不在可选集合里)。"""
    v = dse_pred(model, hw, "table")
    vals = sorted(r["obj"]["value"] for r in _ub(model, {})["recs"] if r["selectable"])
    hit = any(abs(x - v) <= 0.5 for x in vals)
    return sum(1 for x in vals if x < v - 0.5) + 1, len(vals), hit


def compute_rank_prereg():
    out = []
    for g, step, man, fw, bit, st, model, hw, kind, role, chunk in RANK_PLAN:
        rk, n, sel = dse_rank(model, hw)
        e = {"group": g, "step": step, "manifest": man, "fw": fw, "fw_md5": RANK_FW[fw][1] if fw else None,
             "bit": bit, "bit_status": st, "model": model, "hw": hw, "kind": kind, "role": role, "mx_chunk": chunk,
             "pred": round(rank_pred(model, hw, kind), 1), "emu_bound": emu_bound(model, chunk),
             "dse_rank": rk, "dse_n": n, "dse_selectable": sel}
        out.append(e)
    return out


#   留一工作负载(LOWO)那一套预测(第一轮论文审稿 D01:上面那套用的是标定时见过这三个工作负载的常数):
#   VGG-16 的候选用拿掉 VGG-16 拟合的常数预测,DeiT-S 拿掉 DeiT,GPT-2 拿掉 GPT-2;两种口径都登记(第 5 节的 strict / augmented,
#   strict = 只有这个工作负载一个来源的常数退回理想值,augmented = 这类常数改用同平台别的工作负载的算子拟合),上板前定死,不挑。
#   GPT-2 层表的 cpu_per_token 是 GPT-2 自己的板上残差,拿掉 GPT-2 时一起清零(和 Qwen 那折同一做法;它只进解码,排序的预填充用不到)。
#   2026-12-17 起预填充有 CPU 段(dse.cpu_prefill),单价出自 GPT-2:拿掉 GPT-2 时它也清零(登记的 ranking_lowo 是加它之前写的)。
RANK_LOWO_TAG = "ranking_lowo"
RANK_LOWO_WL = {"VGG-16": "VGG-16", "DeiT-S": "DeiT", "GPT-2": "GPT-2"}     # 排序实验的组 -> 第 5 节的工作负载名(拿掉的那个)
RANK_LOWO_MODES = ("strict", "augmented")
RANK_SETS = ("insample",) + RANK_LOWO_MODES                                  # --board-logs 逐套报的预测


def rank_lowo_constants(conv_p):
    """{口径: {组: 常数 dict}};常数 = fold_constants(拿掉那个工作负载),GPT-2 另把 cpu_per_token / cpu_prefill 清零。"""
    out = {}
    for mode in RANK_LOWO_MODES:
        out[mode] = {}
        for g, wl in RANK_LOWO_WL.items():
            c = fold_constants(wl, mode, conv_p)
            if wl == "GPT-2":
                c = dict(c, cpu_per_token=_cpu_zero, cpu_prefill=_cpu_pf_zero)
            out[mode][g] = c
    return out


def compute_rank_lowo(conv_p):
    """每条候选在两种 LOWO 常数下的预测和 DSE 名次(和 compute_rank_prereg 同一套 RANK_PLAN、同一种算法,只换常数)。"""
    cs = rank_lowo_constants(conv_p)
    out = []
    for g, step, man, fw, bit, st, model, hw, kind, role, chunk in RANK_PLAN:
        e = {"group": g, "step": step, "kind": kind, "role": role, "held_out": RANK_LOWO_WL[g]}
        for mode in RANK_LOWO_MODES:
            with patched(**cs[mode][g]):
                rk, n, sel = dse_rank(model, hw)
                e[mode] = {"pred": round(rank_pred(model, hw, kind), 1), "emu_bound": emu_bound(model, chunk),
                           "dse_rank": rk, "dse_n": n, "dse_selectable": sel}
        out.append(e)
    return out, cs


def _const_json(c):
    #   cpu_prefill(2026-12-17 加,登记之后才有)不进这张常数表:登记的那一折没有它,比较时也不看(预测的差别照常警告)
    return {k: (0 if k == "cpu_per_token" else float(v)) for k, v in sorted(c.items()) if k != "cpu_prefill"}


def load_rank_lowo():
    if not os.path.isfile(PREREG_JSON):
        return None
    return (json.load(io.open(PREREG_JSON, encoding="utf-8")).get(RANK_LOWO_TAG) or {}).get("entries")


def write_rank_lowo(conv_p):
    """只加 ranking_lowo 一段;已经有了就不动(事先登记不重写)。"""
    d = json.load(io.open(PREREG_JSON, encoding="utf-8"))
    if d.get(RANK_LOWO_TAG):
        print("   %s 里已经有 %s 段,不重写(事先登记)" % (os.path.basename(PREREG_JSON), RANK_LOWO_TAG))
        return
    ent, cs = compute_rank_lowo(conv_p)
    d[RANK_LOWO_TAG] = {
        "_doc": "DSE 硬件排序实验的第二套事先登记(第一轮论文审稿 D01):每个候选用「拿掉它所在工作负载」拟合的常数预测"
                "(VGG-16 组拿掉 VGG-16、DeiT-S 组拿掉 DeiT、GPT-2 组拿掉 GPT-2),strict / augmented 两种口径都登记(定义见"
                "docs/rtl-cleanup/2026-12-10-dse-validation.md §2);cpu_per_token = 0 表示那一折把层表的 CPU 残差清零。"
                "models/dse_validation.py --write-rank-lowo 在新 bit 建出来之前写的,之后不要重写。和 ranking 段(标定内常数)逐条同序。",
        "held_out": RANK_LOWO_WL, "modes": list(RANK_LOWO_MODES),
        "constants": {mode: {g: _const_json(c) for g, c in cs[mode].items()} for mode in RANK_LOWO_MODES},
        "entries": ent}
    json.dump(d, io.open(PREREG_JSON, "w", encoding="utf-8", newline="\n"), ensure_ascii=False, indent=1)
    print("   写了 %s 的 %s 段(%d 条 × %d 种口径)" % (os.path.basename(PREREG_JSON), RANK_LOWO_TAG, len(ent), len(RANK_LOWO_MODES)))


def rank_lowo_diff(reg, now):
    d = []
    for a, b in zip(reg, now):
        if a["step"] != b["step"]:
            d.append((a["step"], b["step"]))
            continue
        for mode in RANK_LOWO_MODES:
            if abs(a[mode]["pred"] - b[mode]["pred"]) > 0.5:
                d.append((a["step"], mode, a[mode]["pred"], b[mode]["pred"]))
    if len(reg) != len(now):
        d.append(("(条数)", len(reg), len(now)))
    return d


def _avg_ranks(xs, tie):
    order = sorted(range(len(xs)), key=lambda i: xs[i])
    r = [0.0] * len(xs)
    i = 0
    while i < len(order):
        j = i
        while j + 1 < len(order) and abs(xs[order[j + 1]] - xs[order[i]]) <= tie * max(xs[order[i]], 1):
            j += 1
        for k in range(i, j + 1):
            r[order[k]] = (i + j) / 2.0 + 1
        i = j + 1
    return r


def rank_metrics(pred, meas, ebound=None):
    """排序实验的四个量:Spearman ρ(平的取平均名次)、两两逆序率 = 相反对 / (一致 + 相反)、top-k 命中 = |预测前 k ∩ 实测前 k| / k、
    实测遗憾 = T(预测最优)/ min T − 1。ebound:每条的 emu_bound,两条预测差 < 两者之和的对记「模拟敏感」,另数它们里的逆序。"""
    n = len(pred)
    rp, rm = _avg_ranks(pred, PRED_TIE), _avg_ranks(meas, MEAS_TIE)
    mp, mm = sum(rp) / n, sum(rm) / n
    num = sum((a - mp) * (b - mm) for a, b in zip(rp, rm))
    den = math.sqrt(sum((a - mp) ** 2 for a in rp) * sum((b - mm) ** 2 for b in rm))
    s = rank_stats(pred, meas)
    sens = sens_inv = 0
    if ebound:
        for i, j in itertools.combinations(range(n), 2):
            if abs(pred[i] - pred[j]) < ebound[i] + ebound[j]:
                sens += 1
                dm = meas[i] - meas[j]
                if abs(dm) > MEAS_TIE * max(meas[i], meas[j]) and (pred[i] - pred[j]) * dm < 0:
                    sens_inv += 1
    po = sorted(range(n), key=lambda i: (pred[i], i))
    mo = sorted(range(n), key=lambda i: (meas[i], i))
    topk = {k: len(set(po[:k]) & set(mo[:k])) / float(k) for k in RANK_TOPK if k <= n}
    return {"rho": num / den if den else float("nan"), "inv": s["D"] / float(s["C"] + s["D"]) if s["C"] + s["D"] else float("nan"),
            "C": s["C"], "D": s["D"], "topk": topk, "regret": s["regret"], "h_pred": s["h_pred"], "h_meas": s["h_meas"],
            "sens": sens, "sens_inv": sens_inv}


def load_rank_prereg():
    if not os.path.isfile(PREREG_JSON):
        return None
    return (json.load(io.open(PREREG_JSON, encoding="utf-8")).get(RANK_TAG) or {}).get("entries")


def write_rank_prereg():
    """只加 ranking 一段;已经有了就不动(事先登记不重写)。原有的 entries 原样留着。"""
    d = json.load(io.open(PREREG_JSON, encoding="utf-8"))
    if d.get(RANK_TAG):
        print("   %s 里已经有 %s 段,不重写(事先登记)" % (os.path.basename(PREREG_JSON), RANK_TAG))
        return
    d[RANK_TAG] = {"_doc": "DSE 硬件排序实验(改进清单第 53 条)的事先登记:每个候选的 DSE 预测(拍)、DSE 可选集合里的名次、固件 md5、"
                           "MX_CHUNK 模拟的上界;models/dse_validation.py --write-rank-prereg 在新 bit 建出来之前写的,之后不要重写。"
                           "分析:python models/dse_validation.py --board-logs <目录>",
                   "constants": {k: float(v) for k, v in current_constants().items()}, "entries": compute_rank_prereg()}
    json.dump(d, io.open(PREREG_JSON, "w", encoding="utf-8", newline="\n"), ensure_ascii=False, indent=1)
    print("   写了 %s 的 %s 段(%d 条)" % (os.path.basename(PREREG_JSON), RANK_TAG, len(d[RANK_TAG]["entries"])))


def print_rank_plan(pre, logs=None, lowo=None):
    print("=" * 118)
    print("六、DSE 硬件排序实验(改进清单第 53 条):候选、DSE 名次、事先登记的预测%s" % ("、实测" if logs else ""))
    print("   名次 = 在 DSE 自己的可选集合里的位置(* = 这一档不在可选集合里,给插入位置);emu = 固件模拟(缓存切批 / MX_CHUNK)")
    meas = {}
    if logs:
        for e in pre:
            f = os.path.join(logs, "board_%s.txt" % e["step"])
            if os.path.isfile(f):
                txt = io.open(f, encoding="utf-8", errors="replace").read()
                meas[e["step"]] = MEAS_READ["ttft_raw" if e["kind"] == "ttft_raw63" else e["kind"]](txt)
    groups = []
    for e in pre:
        if e["group"] not in groups:
            groups.append(e["group"])
    summ = []
    for g in groups:
        es = [e for e in pre if e["group"] == g]
        print("-" * 118)
        print("【%s】 测量量 %s" % (g, es[0]["kind"]))
        for e in es:
            m = meas.get(e["step"])
            emu = ("缓存切批" if e["fw"] in RANK_BUF_EMU else "MX_CHUNK=%d" % e["mx_chunk"] if e["mx_chunk"] else "")
            print("   %-7s %-24s %-15s(%-10s)名次 %3d%s/%-3d 预测 %13s%s%s" % (
                e["role"], e["step"], e["bit"], e["bit_status"], e["dse_rank"], "" if e["dse_selectable"] else "*", e["dse_n"],
                f"{int(e['pred']):,}", ("  emu %-11s" % emu) if emu else "",
                "" if not logs else ("  实测 %13s %+6.1f%%" % (f"{int(m):,}", pct(e["pred"], m)) if m else "  实测 缺")))
        lw = {x["step"]: x for x in (lowo or [])}
        if lowo:
            for e in es:
                x = lw.get(e["step"])
                if x:
                    print("   %-7s %-24s 留一(拿掉 %s)预测 strict %13s(名次 %d%s)  augmented %13s(名次 %d%s)" % (
                        "", e["step"], x["held_out"], f"{int(x['strict']['pred']):,}", x["strict"]["dse_rank"],
                        "" if x["strict"]["dse_selectable"] else "*", f"{int(x['augmented']['pred']):,}",
                        x["augmented"]["dse_rank"], "" if x["augmented"]["dse_selectable"] else "*"))
        got = [(e, meas.get(e["step"])) for e in es if e["role"] == "cand"]
        got = [(e, m) for e, m in got if m]
        if logs and len(got) >= 2:
            #   每套预测各算一遍(标定内 = ranking 段;strict / augmented = ranking_lowo 段);实测同一份
            sets = [("insample", "标定内常数", [e["pred"] for e, _ in got], [e["emu_bound"] for e, _ in got])]
            if lowo and all(e["step"] in lw for e, _ in got):
                for mode in RANK_LOWO_MODES:
                    sets.append((mode, "留一 %s(拿掉 %s)" % (mode, lw[got[0][0]["step"]]["held_out"]),
                                 [lw[e["step"]][mode]["pred"] for e, _ in got], [lw[e["step"]][mode]["emu_bound"] for e, _ in got]))
            print("   %d 个候选;遗憾只在这 %d 个建了、量了的候选里算(不是整个设计空间的最优)" % (len(got), len(got)))
            for key, lab, pr, eb in sets:
                r = rank_metrics(pr, [m for _, m in got], eb)
                print("   [%s] Spearman ρ = %+.3f;两两逆序 %d / %d = %.1f%%;top-1 %s、top-3 %s;实测遗憾 %.2f%%(预测最优 %s,实测最优 %s);"
                      "模拟敏感的对 %d,其中逆序 %d" % (
                          lab, r["rho"], r["D"], r["C"] + r["D"], r["inv"] * 100,
                          "%.0f%%" % (r["topk"].get(1, float("nan")) * 100), "%.0f%%" % (r["topk"].get(3, float("nan")) * 100),
                          r["regret"] * 100, got[r["h_pred"]][0]["step"], got[r["h_meas"]][0]["step"], r["sens"], r["sens_inv"]))
                if key == "insample":
                    r0 = r
                summ.append((g, lab, r))
            r = r0
            ctl = [(e, meas.get(e["step"])) for e in es if e["role"] == "emu_ctl" and meas.get(e["step"])]
            for e, m in ctl:
                twin = [x for x, mx in got if x["hw"] == e["hw"]]
                if twin:
                    print("   模拟对照 %s vs 真 bit %s:%+.2f%%" % (e["step"], twin[0]["step"], pct(meas[twin[0]["step"]], m)))
    if logs and summ:
        print("-" * 118)
        for g, lab, r in summ:
            print("   汇总 %-8s %-28s ρ %+.2f、逆序 %.0f%%、top-1 %.0f%%、遗憾 %.2f%%" % (
                g, lab, r["rho"], r["inv"] * 100, r["topk"].get(1, float("nan")) * 100, r["regret"] * 100))
    return summ


# ============================================================================================================
# 10. 入口
# ============================================================================================================
def load_prereg():
    return json.load(io.open(PREREG_JSON, encoding="utf-8"))["entries"] if os.path.isfile(PREREG_JSON) else None


def prereg_diff(reg, now):
    d = []
    for a, b in zip(reg, now):
        if a["step"] != b["step"] or a["kind"] != b["kind"] or abs(a["pred"] - b["pred"]) > 0.5:
            d.append((a["group"], a["step"], a["pred"], b["pred"]))
    if len(reg) != len(now):
        d.append(("(条数)", "", len(reg), len(now)))
    return d


def main():
    ap = argparse.ArgumentParser(description="DSE 延迟模型的标定 / 留出、LOWO、排序与遗憾、重建之后的板上清单")
    ap.add_argument("--section", choices=["prov", "cv", "rank", "plan", "all"], default="all")
    ap.add_argument("--quick", action="store_true", help="卷积常数用登记的网格结果(dse_validation_fits.json),不重跑网格")
    ap.add_argument("--board-logs", default=None, help="重建之后:读 DIR/board_<步骤>.txt,和登记的预测比、算排序和遗憾")
    ap.add_argument("--only-existing", action="store_true", help="和 --board-logs 一起:只看沿用的 bit(拿重建前的日志目录试跑用)")
    ap.add_argument("--write-prereg", action="store_true", help="把现行常数下的预测写进 dse_validation_prereg.json(bit 建出来之前才该做)")
    ap.add_argument("--write-rank-prereg", action="store_true",
                    help="把排序实验(RANK_PLAN)的预测加进 dse_validation_prereg.json 的 ranking 段(新 bit 建出来之前才该做;已有就不动)")
    ap.add_argument("--write-rank-lowo", action="store_true",
                    help="把排序实验的留一工作负载预测(strict / augmented)加进 dse_validation_prereg.json 的 ranking_lowo 段"
                         "(新 bit 建出来之前才该做;已有就不动)")
    ap.add_argument("--check", action="store_true", help="check_all 用:--quick 的核数,不印大表")
    a = ap.parse_args()
    #   公开发行版(有 docs/NOT-IN-RELEASE.txt)不带实验数据:标定 / 留出验证对的是板上日志,
    #   没有那些日志就没法对 —— 报 SKIP(退出码 2),不算通过也不算失败。内部仓库不受影响。
    if os.path.isfile(os.path.join(ROOT, "docs", "NOT-IN-RELEASE.txt")) and not os.path.isdir(os.path.join(ROOT, "formal", "board")):
        print("SKIP: the board logs this validation compares against are experiment data and are not part of this release")
        sys.exit(2)

    data = ConvFitData()
    if a.check:
        return check(data)
    sec = a.section
    if a.board_logs:
        reg = load_prereg()
        if reg is None:
            sys.exit("没有 %s;先在建 bit 之前跑 --write-prereg" % PREREG_JSON)
        print_plan(reg, a.board_logs, a.only_existing)
        rk = load_rank_prereg()
        if rk:
            print_rank_plan(rk, a.board_logs, load_rank_lowo())
        return 0
    if a.write_rank_prereg:
        write_rank_prereg()
        return 0
    if a.write_rank_lowo:
        write_rank_lowo(conv_fits(data, quick=True)[0])
        return 0
    conv_p, conv_sc = conv_fits(data, quick=a.quick)
    if not a.quick:
        json.dump({"conv": {("_all" if k is None else k): {"params": conv_p[k], "score": conv_sc[k]} for k in conv_p}},
                  io.open(FITS_JSON, "w", encoding="utf-8", newline="\n"), ensure_ascii=False, indent=1)
    if sec in ("prov", "all"):
        allc, _ = refit_all(None, conv=conv_p[None])
        print_prov(allc)
    if sec in ("cv", "all"):
        res = run_lowo(conv_p)
        print_lowo(res, conv_sc)
        print_paper_points(res)
    if sec in ("rank", "all"):
        print_rank(run_rank(conv_p), run_old_platform())
    if sec in ("plan", "all"):
        now = compute_prereg()
        if a.write_prereg:
            json.dump({"_doc": "DSE 对统一重建(docs/重建清单-2026-12-09.md)之后要上板的配置的事先登记预测;"
                               "models/dse_validation.py --write-prereg 在 bit 建出来之前写的,之后不要重写(重写就不是事先登记了)",
                       "constants": {k: float(v) for k, v in current_constants().items()}, "entries": now},
                      io.open(PREREG_JSON, "w", encoding="utf-8", newline="\n"), ensure_ascii=False, indent=1)
        reg = load_prereg()
        if reg is not None:
            d = prereg_diff(reg, now)
            print("   登记的预测和现算的%s" % ("一致" if not d else "有 %d 处不同(常数改过?登记的数不要跟着改):%s" % (len(d), d[:5])))
        print_plan(reg or now)
        rk_now = compute_rank_prereg()
        rk = load_rank_prereg()
        if rk is not None:
            d = rank_prereg_diff(rk, rk_now)
            print("   排序实验登记的预测和现算的%s" % ("一致" if not d else "有 %d 处不同(常数改过?登记的数不要跟着改):%s" % (len(d), d[:5])))
        lw = load_rank_lowo()
        if lw is not None:
            d = rank_lowo_diff(lw, compute_rank_lowo(conv_p)[0])
            print("   排序实验留一那套登记的预测和现算的%s" % ("一致" if not d else "有 %d 处不同:%s" % (len(d), d[:5])))
        print_rank_plan(rk or rk_now, None, lw)
    return 0


def rank_prereg_diff(reg, now):
    d = [(a["step"], a["pred"], b["pred"]) for a, b in zip(reg, now)
         if a["step"] != b["step"] or a["kind"] != b["kind"] or abs(a["pred"] - b["pred"]) > 0.5]
    if len(reg) != len(now):
        d.append(("(条数)", len(reg), len(now)))
    return d


RUN_ALL = os.path.join(ROOT, "fpga", "zcu102_psddr", "board", "run_all_manifests.ps1")


def check_rank(reg):
    """排序实验的登记和上板脚本、清单对得上:每一步在 run_all_manifests.ps1 里(Name="<步骤>")、--prog 的固件 md5 写在那里、
    清单自己的固件 md5 = 清单的 firmware_md5;每组参加排序的候选 ≥ 6 个,DSE 的第 1 名在里面。"""
    assert reg is not None and len(reg) == len(RANK_PLAN), "dse_validation_prereg.json 缺 ranking 段或条数不对"
    ps = io.open(RUN_ALL, encoding="utf-8-sig").read()
    bad = []
    for e in reg:
        if 'Name="%s"' % e["step"] not in ps:
            bad.append("%s 不在 run_all_manifests.ps1" % e["step"])
        if e["fw"]:
            if e["fw_md5"] not in ps:
                bad.append("%s 的固件 md5 %s 不在 run_all_manifests.ps1" % (e["step"], e["fw_md5"]))
        else:
            m = json.load(io.open(os.path.join(ROOT, "models", "deploy", e["manifest"] + ".json"), encoding="utf-8"))
            if not m.get("firmware_md5"):
                bad.append("%s 的清单 %s 没有 firmware_md5" % (e["step"], e["manifest"]))
    for g in {e["group"] for e in reg}:
        c = [e for e in reg if e["group"] == g and e["role"] == "cand"]
        if len(c) < 6 or min(e["dse_rank"] for e in c) != 1:
            bad.append("%s 的候选 %d 个、DSE 最好的名次 %d" % (g, len(c), min(e["dse_rank"] for e in c)))
    assert not bad, bad
    return len({e["group"] for e in reg}), sum(e["role"] == "cand" for e in reg)


def check_rank_lowo(lw, rk, conv_p):
    """排序实验的留一那套:段在、和 ranking 段逐条同序同组、每条两种口径都有、拿掉的工作负载对、登记的常数 = 现算的那一折;
    再整套重算预测,不同只警告(和别的登记段一样:常数改过时登记的数不跟着改)。"""
    assert lw is not None and len(lw) == len(rk), "dse_validation_prereg.json 缺 ranking_lowo 段或条数和 ranking 段不同"
    bad = []
    for a, b in zip(lw, rk):
        if a["step"] != b["step"] or a["group"] != b["group"] or a["held_out"] != RANK_LOWO_WL[b["group"]]:
            bad.append(a["step"])
        if any(m not in a for m in RANK_LOWO_MODES):
            bad.append("%s 缺口径" % a["step"])
    assert not bad, bad
    sec = json.load(io.open(PREREG_JSON, encoding="utf-8"))[RANK_LOWO_TAG]
    now, cs = compute_rank_lowo(conv_p)
    reg_c = sec["constants"]
    cdiff = [(m, g) for m in RANK_LOWO_MODES for g in RANK_LOWO_WL
             if reg_c[m][g] != _const_json(cs[m][g])]
    return rank_lowo_diff(lw, now), cdiff


def check(data):
    """check_all:① 登记的卷积网格结果和数据对得上;② 论文 5 个 FPGA 点在现行常数下仍是 0.6 ~ 5.8%;
    ③ 纯 PS 的 7 组排序:预测最优 = 实测最优、没有相反的对;④ 登记的预测文件在,条数和 RUN_PLAN 一致(数不同只警告);
    ⑤ 排序实验的 ranking 段(标定内常数)和 ranking_lowo 段(留一工作负载常数)都在、和上板脚本对得上;
    ⑥ 留一硬件档(dse_loto.py):登记的分档卷积拟合和数据对得上,loto_tier 段在、条目 / 折和现在的清单一致(数不同只警告)。"""
    conv_p = conv_fits(data, quick=True)[0]
    e = [abs(pct(f(), m)) for _, _, f, m, _ in PAPER_PTS]
    assert abs(min(e) - 0.6) < 0.05 and abs(max(e) - 5.8) < 0.05, ("论文 5 点的误差范围变了", e)
    bad = []
    for name, wl, model, kind, cands in RANK_CASES:
        pr = [pred_for(model, HW[hk], kind) for _, hk, _ in cands]
        ms = [_meas_of(src, kind)[0] for _, _, src in cands]
        s = rank_stats(pr, ms)
        if s["D"] or not s["same_opt"]:
            bad.append(name)
    assert not bad, ("这些组的预测次序和板上反了", bad)
    reg = load_prereg()
    assert reg is not None and len(reg) == len(plan_rows()), "dse_validation_prereg.json 缺或条数不对"
    d = prereg_diff(reg, compute_prereg())
    rk = load_rank_prereg()
    ng, nc = check_rank(rk)
    dr = rank_prereg_diff(rk, compute_rank_prereg())
    dl, cl = check_rank_lowo(load_rank_lowo(), rk, conv_p)
    import dse_loto      # 留一硬件档(LOTO)的分档卷积拟合和事先登记的 loto_tier 段(改进清单第 66 条)
    nl, nf, dt = dse_loto.check_loto(data)
    print("dse_validation: 卷积登记 OK;论文 5 点 %.1f ~ %.1f%%;纯 PS 排序 %d 组一致;登记预测 %d 条%s;排序实验 %d 组 %d 个候选,步骤 / 固件 md5 和 run_all 对上%s;"
          "留一那套 %d 条 × %d 种口径%s" % (
              min(e), max(e), len(RANK_CASES), len(reg), "" if not d else "(警告:%d 条和现算不同,常数改过)" % len(d),
              ng, nc, "" if not dr else "(警告:%d 条预测和现算不同)" % len(dr),
              len(rk), len(RANK_LOWO_MODES), "" if not (dl or cl) else "(警告:%d 条预测 / %d 折常数和现算不同)" % (len(dl), len(cl))))
    print("dse_validation: 留一硬件档(LOTO)分档卷积拟合 OK;loto_tier 登记 %d 条、%d 个(条, 折)× 2 种口径%s" % (
        nl, nf, "" if not dt else "(警告:%d 处和现算不同,常数改过;登记的数不跟着改)" % len(dt)))
    return 0


if __name__ == "__main__":
    sys.exit(main())
