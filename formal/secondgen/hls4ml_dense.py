#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""hls4ml_dense.py —— 第二个生成器(hls4ml 1.3.1 的 Dense)的登记表求值、参数扫描、hls4ml 自己的 RF 选择步骤 vs 登记表(改进清单第 57 条)。

不需要装 hls4ml:这里的 hls4ml 规则是**转写**(出处见每个函数),和真的 hls4ml 逐项对照由 hls4ml_csim.py 在装了 hls4ml
的环境里做(结果在 csim_results.json)。登记表谓词用 Aivado 同一个求值器 models/premise_check.eval_pred,读的是 Lean 生成的
formal/secondgen/hls4ml_premises.json。

    python formal/secondgen/hls4ml_dense.py            # 跑扫描和选择步骤的比较,印结果
    python formal/secondgen/hls4ml_dense.py --json     # 同上,印成 JSON(sweep_results.json 就是它的输出)
"""
import itertools
import json
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(os.path.dirname(HERE))
sys.path.insert(0, os.path.join(ROOT, "models"))
import premise_check as pc  # noqa: E402

REG_PATH = os.path.join(HERE, "hls4ml_premises.json")


def load_registry():
    with open(REG_PATH, encoding="utf-8") as f:
        return json.load(f)


REG = load_registry()
PRED = {p["id"]: p for p in REG["premises"]}
SCOPE_VARS = {}
for _v in REG["vars"]:
    for _s in _v["scope"].split():
        SCOPE_VARS.setdefault(_s, set()).add(_v["name"])


def check(scope, env):
    """作用域 scope 上全部带谓词的登记项在 env 上求值;返回不成立的 id 列表(空 = 可采纳)。"""
    missing = SCOPE_VARS[scope] - set(env)
    if missing:
        raise KeyError("环境缺变量 %s" % sorted(missing))
    return [p["id"] for p in REG["premises"] if p["scope"] == scope and p["pred"] is not None
            and not pc.eval_pred(p["pred"], env)]


# ------------------------------------------------------------------ hls4ml 自己的规则(转写)

def _cdiv(a, b):
    return (a + b - 1) // b


def hls_validate_rf(n_in, n_out, rf):
    """hls4ml 1.3.1 backends/fpga/fpga_backend.py FPGABackend._validate_reuse_factor(浮点 ceil 换成整数上取整,
    n_in·n_out < 2^53 时相同;hls4ml_csim.py 对 n_in, n_out ≤ 32 的全部 RF 和真的函数逐项比过)。"""
    multfactor = min(n_in, rf)
    multiplier_limit = _cdiv(n_in * n_out, multfactor)
    ok = (multiplier_limit % n_out == 0) or (rf >= n_in)
    ok = ok and ((rf % n_in == 0) or (rf < n_in))
    return ok and ((n_in * n_out) % rf == 0)


def kernel_of(n_in, rf):
    """backends/vivado/passes/core_templates.py:Resource 的 Dense,RF <= n_in 用 rf_leq_nin,否则 rf_gt_nin_rem0。"""
    return "leq" if rf <= n_in else "rem0"


def c_asserts(n_in, n_out, rf):
    """nnet_dense_resource.h 里所选的核开头的 C assert(只在 C-sim 里查)。"""
    if kernel_of(n_in, rf) == "leq":
        ml = _cdiv(n_in * n_out, min(n_in, rf))
        return (ml % n_out == 0 or rf >= n_in) and ml == _cdiv(n_in * n_out, rf)
    ru = min(rf, n_in * n_out)
    ml = _cdiv(n_in * n_out, min(n_in, rf))
    return (ml % n_out == 0 or ru >= n_in) and (ru > n_in and ru % n_in == 0)


def run_kernel(n_in, n_out, rf, x, W, b):
    """两个核的 C 循环逐条照抄(和 Lean 的 leqStep / rem0Step 同一段代码);返回 (输出, 越界访问次数)。
    越界的权重读 / 累加器写按 0 / 丢弃算(C 里是未定义行为,C-sim 的结果见 csim_results.json)。"""
    nm = n_in * n_out
    acc = list(b)
    oob = 0

    def wget(i):
        nonlocal oob
        if 0 <= i < nm:
            return W[i]
        oob += 1
        return 0

    def add(o, v):
        nonlocal oob
        if 0 <= o < n_out:
            acc[o] += v
        else:
            oob += 1
    if kernel_of(n_in, rf) == "leq":
        ml = _cdiv(nm, min(n_in, rf))
        bf = _cdiv(nm, rf)
        ms = ml // n_out
        for ir in range(rf):
            w, inn, out, step = ir, ir, 0, 0
            for _ in range(bf):
                add(out, (x[inn] if inn < n_in else 0) * wget(w))
                w += rf
                inn += rf
                if inn >= n_in:
                    inn = ir
                if step + 1 >= ms:
                    step = 0
                    out += 1
                else:
                    step += 1
    else:
        ru = min(rf, nm)
        bf = _cdiv(nm, rf)
        os_ = ru // n_in
        outidx, outstep = [], 0
        for ir in range(ru):
            outidx.append(outstep)
            if (ir + 1) % n_in == 0:
                outstep += 1
        inn = 0
        for ir in range(ru):
            w, out = ir, outidx[ir]
            for _ in range(bf):
                add(out, x[inn] * wget(w))
                w += ru
                if w >= nm:
                    break
                out += os_
            inn += 1
            if inn >= n_in:
                inn = 0
    return acc, oob


def dense_ref(n_in, n_out, x, W, b):
    return [b[j] + sum(x[i] * W[j * n_in + i] for i in range(n_in)) for j in range(n_out)]


class FP:
    """ap_fixed<W, I>(signed = True)/ ap_ufixed<W, I>:W 总位宽、I 整数位、f = W − I 小数位。"""

    def __init__(self, w, i, signed=True):
        self.w, self.i, self.s = w, i, 1 if signed else 0

    @property
    def f(self):
        return self.w - self.i

    def __repr__(self):
        return "%sfixed<%d,%d>" % ("" if self.s else "u", self.w, self.i)


def hls_infer_accum(x, w, b, n_in, no_bias=False, maximum=None):
    """hls4ml 1.3.1 model/optimizer/passes/infer_precision.py InferPrecisionTypes._infer_common_precision
    (accum 设成 'auto' 时;n_ops = n_in)的转写。"""
    import math
    lg = math.ceil(math.log2(n_in)) if n_in > 0 else 0
    bitwidth = w.w + x.w + lg
    integers = w.i + x.i + lg
    signed = bool(w.s or x.s)
    frac = bitwidth - integers
    if not no_bias:
        integers = max(integers + (b.s and not signed), b.i + (signed and not b.s)) + 1
        bitwidth = integers + max(frac, b.w - b.i)
        signed = signed or bool(b.s)
    if maximum is not None:
        bitwidth = min(bitwidth, maximum.w)
        integers = min(integers, maximum.i)
    return FP(bitwidth, integers, signed)


# ------------------------------------------------------------------ 环境构造(层 → 变量)

def env_resource(n_in, n_out, rf):
    return {"n_in": n_in, "n_out": n_out, "rf": rf}


def env_dense(n_in, x, w, b, a):
    return {"n_in": n_in, "x_w": x.w, "x_f": x.f, "x_s": x.s, "w_w": w.w, "w_f": w.f, "w_s": w.s,
            "b_w": b.w, "b_f": b.f, "b_s": b.s, "a_w": a.w, "a_f": a.f, "a_s": a.s}


def overflow_possible(n_in, x, w, b, a):
    """独立的判据(不用登记表):各类型取值范围的端点上,b + Σ x·w 的实数值能不能超出 accum_t 的范围。
    小数位对齐时和 dense.acc_range 的谓词同义;不对齐时这里不算截位(近似)。用有理数精确算。"""
    from fractions import Fraction as Fr

    def rng(t):
        lo = -(2 ** (t.w - 1)) if t.s else 0
        hi = (2 ** (t.w - t.s)) - 1
        return Fr(lo, 2 ** t.f), Fr(hi, 2 ** t.f)
    xl, xh = rng(x)
    wl, wh = rng(w)
    bl, bh = rng(b)
    al, ah = rng(a)
    prods = [xl * wl, xl * wh, xh * wl, xh * wh]
    smax = bh + n_in * max(prods)
    smin = bl + n_in * min(prods)
    return smax > ah or smin < al


# ------------------------------------------------------------------ 扫描

def sweep_rf(nmax=32, simmax=12, seed=1):
    """Resource 策略:n_in, n_out ∈ [1, nmax],RF ∈ [1, n_in·n_out]。对每个配置:hls4ml 的 Python 检查、C assert、登记表;
    n_in, n_out ≤ simmax 的再用 C 循环的转写跑一遍,看结果对不对。"""
    import random
    rnd = random.Random(seed)
    cnt = {"configs": 0, "tool_accept": 0, "registry_accept": 0, "tool_acc_reg_rej": 0, "tool_rej_reg_acc": 0,
           "cassert_acc_reg_rej": 0, "cassert_acc_reg_rej_leq": 0, "cassert_acc_reg_rej_rem0": 0}
    sim = {"simulated": 0, "reg_accept_wrong": 0, "reg_reject_cassert_pass_wrong": 0,
           "reg_reject_cassert_pass_right": 0, "tool_rej_reg_acc_right": 0, "tool_rej_reg_acc_sim": 0}
    examples = {"tool_rej_reg_acc": [], "cassert_acc_reg_rej": []}
    for n_in in range(1, nmax + 1):
        for n_out in range(1, nmax + 1):
            for rf in range(1, n_in * n_out + 1):
                cnt["configs"] += 1
                t = hls_validate_rf(n_in, n_out, rf)
                r = not check("layer:dense_resource", env_resource(n_in, n_out, rf))
                ca = c_asserts(n_in, n_out, rf)
                cnt["tool_accept"] += t
                cnt["registry_accept"] += r
                if t and not r:
                    cnt["tool_acc_reg_rej"] += 1
                if r and not t:
                    cnt["tool_rej_reg_acc"] += 1
                    if len(examples["tool_rej_reg_acc"]) < 8:
                        examples["tool_rej_reg_acc"].append([n_in, n_out, rf])
                if ca and not r:
                    cnt["cassert_acc_reg_rej"] += 1
                    cnt["cassert_acc_reg_rej_" + kernel_of(n_in, rf)] += 1
                    if len(examples["cassert_acc_reg_rej"]) < 8:
                        examples["cassert_acc_reg_rej"].append([n_in, n_out, rf])
                if n_in <= simmax and n_out <= simmax and (r or ca):
                    x = [rnd.randint(-7, 7) for _ in range(n_in)]
                    W = [rnd.randint(-7, 7) for _ in range(n_in * n_out)]
                    b = [rnd.randint(-7, 7) for _ in range(n_out)]
                    out, oob = run_kernel(n_in, n_out, rf, x, W, b)
                    right = out == dense_ref(n_in, n_out, x, W, b) and oob == 0
                    sim["simulated"] += 1
                    if r and not right:
                        sim["reg_accept_wrong"] += 1
                    if ca and not r:
                        sim["reg_reject_cassert_pass_" + ("right" if right else "wrong")] += 1
                    if r and not t:
                        sim["tool_rej_reg_acc_sim"] += 1
                        sim["tool_rej_reg_acc_right"] += right
    return {"range": "n_in, n_out in [1, %d], RF in [1, n_in*n_out]" % nmax, "counts": cnt,
            "simulation": dict(sim, range="n_in, n_out <= %d, C loops transcribed, random int inputs" % simmax),
            "examples": examples}


def _types(widths, signed):
    out = []
    for w in widths:
        for i in sorted({0, w // 4, w // 2, w - w // 4, w}):
            out.append(FP(w, i, signed))
    return out


X_TYPES = _types([4, 8, 12, 16], True) + _types([4, 8, 16], False)
W_TYPES = _types([4, 8, 16], True)
B_TYPES = [FP(16, 6), FP(8, 3)]
N_INS = [1, 3, 4, 16, 17, 64, 256, 1024]
ACC_MODES = {
    "auto": None,                                    # hls4ml 推出来的(granularity = 'name' 的缺省)
    "auto_max_24_12": FP(24, 12),                    # 'auto' + Model.Precision.maximum = fixed<24,12>
    "model_default_16_6": FP(16, 6),                 # granularity = 'model'(config_from_*_model 的缺省):accum = ap_fixed<16,6>
    "explicit_24_12": FP(24, 12),
    "explicit_32_16": FP(32, 16),
}


def acc_of(mode, n_in, x, w, b):
    if mode == "auto":
        return hls_infer_accum(x, w, b, n_in)
    if mode == "auto_max_24_12":
        return hls_infer_accum(x, w, b, n_in, maximum=ACC_MODES[mode])
    return ACC_MODES[mode]


def sweep_acc():
    """累加器:输入类型 × 权重类型 × 偏置类型 × n_in × accum 的来源。hls4ml 不拒绝其中任何一个(它对 accum 不做检查)。"""
    res = {}
    for mode in ACC_MODES:
        c = {"configs": 0, "tool_reject": 0, "registry_reject": 0, "reject_frac": 0, "reject_range": 0,
             "oracle_overflow": 0, "range_reject_and_overflow": 0, "range_reject_no_overflow": 0,
             "overflow_not_range_rejected": 0, "frac_ok": 0, "frac_ok_range_ne_oracle": 0}
        for x, w, b, n_in in itertools.product(X_TYPES, W_TYPES, B_TYPES, N_INS):
            a = acc_of(mode, n_in, x, w, b)
            bad = check("layer:dense", env_dense(n_in, x, w, b, a))
            ov = overflow_possible(n_in, x, w, b, a)
            c["configs"] += 1
            c["registry_reject"] += bool(bad)
            c["reject_frac"] += "dense.acc_frac" in bad
            rr = "dense.acc_range" in bad
            c["reject_range"] += rr
            c["oracle_overflow"] += ov
            c["range_reject_and_overflow"] += rr and ov
            c["range_reject_no_overflow"] += rr and not ov
            c["overflow_not_range_rejected"] += ov and not rr
            if "dense.acc_frac" not in bad:
                c["frac_ok"] += 1
                c["frac_ok_range_ne_oracle"] += rr != ov
        res[mode] = c
    return {"space": "%d input types x %d weight types x %d bias types x n_in in %s" %
            (len(X_TYPES), len(W_TYPES), len(B_TYPES), N_INS), "by_accum_source": res}


# ------------------------------------------------------------------ hls4ml 自己的选择步骤 vs 登记表
#
# 不搬 Aivado 的 DSE / 代价模型。hls4ml 自己的「选择」是:
#   RF   —— Resource 策略的 Dense 在 VivadoBackend.init_dense 里调 set_target_reuse_factor(给了 TargetCycles 时由它算出请求的 RF)
#           和 set_closest_reuse_factor:请求的 RF 不在 get_valid_reuse_factors(n_in, n_out)(= 全部 _validate_reuse_factor 为真的 RF)
#           里时,换成 get_closest_reuse_factor 给的最近一个(一样近取小的),印 WARNING;
#   类型 —— config_from_pytorch_model 的 granularity:'model'(缺省)全部取 default_precision = ap_fixed<16,6>,
#           'name' 时 accum 写 'auto',由 InferPrecisionTypes 推(可用 Model.Precision.maximum 封顶)。
# 这里对每个请求比较:hls4ml 最后用的配置登记表接不接受;登记表接受的请求 hls4ml 有没有改掉。类型那一半就是 sweep_acc 的 5 种来源。

def hls_valid_rfs(n_in, n_out):
    """FPGABackend.get_valid_reuse_factors 的转写。"""
    return [rf for rf in range(1, n_in * n_out + 1) if hls_validate_rf(n_in, n_out, rf)]


def hls_closest_rf(valid, chosen):
    """FPGABackend.get_closest_reuse_factor 的转写(bisect_left;一样近取小的)。"""
    import bisect
    pos = bisect.bisect_left(valid, chosen)
    if pos == 0:
        return valid[0]
    if pos == len(valid):
        return valid[-1]
    before, after = valid[pos - 1], valid[pos]
    return after if after - chosen < chosen - before else before


def tool_selection(nmax=32):
    """n_in, n_out ∈ [1, nmax],每个请求的 RF ∈ [1, n_in·n_out]:hls4ml 的 set_closest_reuse_factor 选出来的 RF 和登记表的判定。"""
    c = {"requests": 0, "kept": 0, "moved": 0, "chosen_registry_reject": 0, "request_registry_ok": 0,
         "request_registry_ok_moved": 0, "request_registry_reject": 0, "request_registry_reject_moved": 0,
         "layers": 0, "layers_tool_valid_eq_registry_valid": 0}
    moved_dist = []
    examples = []
    for n_in in range(1, nmax + 1):
        for n_out in range(1, nmax + 1):
            valid = hls_valid_rfs(n_in, n_out)
            reg = [rf for rf in range(1, n_in * n_out + 1)
                   if not check("layer:dense_resource", env_resource(n_in, n_out, rf))]
            c["layers"] += 1
            c["layers_tool_valid_eq_registry_valid"] += valid == reg
            for req in range(1, n_in * n_out + 1):
                got = hls_closest_rf(valid, req)
                ok_req = req in reg
                c["requests"] += 1
                c["kept" if got == req else "moved"] += 1
                c["chosen_registry_reject"] += got not in reg
                if ok_req:
                    c["request_registry_ok"] += 1
                    if got != req:
                        c["request_registry_ok_moved"] += 1
                        moved_dist.append(abs(got - req))
                        if len(examples) < 8:
                            examples.append([n_in, n_out, req, got])
                else:
                    c["request_registry_reject"] += 1
                    c["request_registry_reject_moved"] += got != req
    c["registry_ok_moved_max_distance"] = max(moved_dist) if moved_dist else 0
    return {"range": "n_in, n_out in [1, %d], requested RF in [1, n_in*n_out]" % nmax, "counts": c,
            "examples_registry_ok_moved": examples}


def main(argv):
    try:
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    except (AttributeError, ValueError):
        pass
    res = {"registry": os.path.relpath(REG_PATH, ROOT).replace(os.sep, "/"),
           "rf": sweep_rf(), "accum": sweep_acc(), "tool_selection": tool_selection()}
    if "--json" in argv:
        print(json.dumps(res, ensure_ascii=False, indent=1))
    else:
        r = res["rf"]["counts"]
        print("RF:", res["rf"]["range"], r, res["rf"]["simulation"])
        for m, c in res["accum"]["by_accum_source"].items():
            print("accum", m, c)
        print("hls4ml RF selection:", res["tool_selection"]["counts"])
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
