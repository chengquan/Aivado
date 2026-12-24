#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""flexigen_versacore.py —— FlexiGen(KULeuven-MICAS/snax_cluster b999090b)VersaCore 的登记表求值、参数扫描、
FlexiGen 自己的检查 / 选择步骤 vs 登记表(改进清单第 57 条)。

不需要 FlexiGen 的工具链:FlexiGen 的检查是**转写**(versacore/VersaCore.scala、AdderTree.scala、Param.scala 的 require),
和真的 FlexiGen 逐项对照在 flexigen_results.json 的 `elab_grid` 里(formal/secondgen/flexigen/SgElabTest.scala 在 FlexiGen 自己的
sbt 工程里展开 VersaCore 记下的接受 / 拒绝)。登记表谓词用 Aivado 同一个求值器 models/premise_check.eval_pred,
读 Lean 生成的 formal/secondgen/flexigen_premises.json。

    python formal/secondgen/flexigen_versacore.py            # 印结果
    python formal/secondgen/flexigen_versacore.py --json     # 印成 JSON(flexigen_sweep.json 就是它的输出)
"""
import itertools
import json
import os
import random
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(os.path.dirname(HERE))
sys.path.insert(0, os.path.join(ROOT, "models"))
import premise_check as pc  # noqa: E402

REG = json.load(open(os.path.join(HERE, "flexigen_premises.json"), encoding="utf-8"))
SCOPE = "versacore:shape"


def check(env):
    """全部带谓词的登记项在 env 上求值;返回不成立的 id 列表(空 = 可采纳)。"""
    return [p["id"] for p in REG["premises"] if p["scope"] == SCOPE and p["pred"] is not None
            and not pc.eval_pred(p["pred"], env)]


def env_of(mu, ku, nu, p, cw, dw, s_cd=None, d_arr=None):
    """一个(数据类型组, 空间形状)的环境。s_cd / d_arr(C、D 的串行口宽、阵列 D 口宽,第 73 条的 versacore.d_serial 用)
    缺省取扫描用的「刚好够」:mu·nu·max(cw, dw)(= natural_widths 的 sCD / wD)。"""
    wc = mu * nu * max(cw, dw)
    return {"mu": mu, "ku": ku, "nu": nu, "ku_lg": ku.bit_length() - 1 if ku > 0 else 0, "p": p, "c_w": cw, "d_w": dw,
            "s_cd": wc if s_cd is None else s_cd, "d_arr": wc if d_arr is None else d_arr}


def is_pow2(x):
    """chisel3.util.isPow2:x > 0 且 x & (x − 1) == 0。"""
    return x > 0 and (x & (x - 1)) == 0


# ------------------------------------------------------------------ FlexiGen 自己的检查(转写)

def fg_requires(P, aw, bw, cw, dw, shapes, wA, wB, wC, wD, sA, sB, sCD, dataflow_len=3, p2s=2):
    """一个数据类型组的 VersaCore(versacore/VersaCore.scala 63-125、216-218、296-390,AdderTree.scala 29-47,Param.scala 35)。
    返回不成立的 require 的说明(空 = FlexiGen 展开得出来)。"""
    bad = []
    if not (p2s >= 2 and is_pow2(p2s)):
        bad.append("p2sChunksPerGroup")
    if dataflow_len > 1 and not (wA == sA and wB == sB and wC == sCD and wD == sCD):
        bad.append("multi-dataflow: array widths == serial widths")
    for mu, ku, nu in shapes:
        if mu * ku * nu > P:
            bad.append("Mu*Ku*Nu <= multiplierNum")
        if wA < mu * ku * aw:
            bad.append("arrayInputAWidth")
        if wB < ku * nu * bw:
            bad.append("arrayInputBWidth")
        if wC < mu * nu * cw:
            bad.append("arrayInputCWidth")
        if wD < mu * nu * dw:
            bad.append("arrayOutputDWidth")
        if not is_pow2(ku):
            bad.append("isPow2(Ku)")
    if not (1 <= len(shapes) < 32):
        bad.append("shape count")
    if sA != wA or sB != wB:
        bad.append("serial A/B width == array width")
    if wC != wD:
        bad.append("arrayInputCWidth == arrayOutputDWidth")
    ratioC = max(1, wC // sCD)
    for mu, ku, nu in shapes:
        for w in (cw, dw):
            real = mu * nu * w
            if max(1, real // sCD) > ratioC:
                bad.append("terminate factor <= ratio")
            if real > sCD and real % sCD != 0:
                bad.append("real bandwidth divisible by serial width")
    if not is_pow2(P):
        bad.append("isPow2(multiplierNum) (AdderTree)")
    return sorted(set(bad))


def natural_widths(mu, ku, nu, aw, bw, cw, dw):
    """扫描用的总线宽:刚好够、阵列宽 = 串行宽(这样总线那几条 require 都成立,只看语义参数)。"""
    wc = mu * nu * max(cw, dw)
    return dict(wA=mu * ku * aw, wB=ku * nu * bw, wC=wc, wD=wc, sA=mu * ku * aw, sB=ku * nu * bw, sCD=wc)


# ------------------------------------------------------------------ 模型(和 FlexiGenArray.lean 同一份定义)

def M(w):
    return 1 << w


def sx(w, v):
    return v if v < (1 << (w - 1) if w > 0 else 1) else v - M(w)


def bits(w, x):
    return x % M(w)


def opnd(aw, cw, a):
    return sx(aw, bits(aw, a)) if aw <= cw else sx(cw, bits(cw, bits(aw, a)))


def model_out(mu, ku, nu, P, aw, bw, cw, dw, A, B, C):
    """一步(K = 1):照 Lean 的 mulOut / tree / add / acc。A[m*ku+k]、B[n*ku+k]、C[m*nu+n] 是位模式。"""
    def mul(i):
        if i < P and i < mu * nu * ku:
            return bits(cw, opnd(aw, cw, A[(i // ku // nu % mu) * ku + i % ku]) * opnd(bw, cw, B[(i // ku % nu) * ku + i % ku]))
        return 0
    s = ku.bit_length() - 1 if is_pow2(ku) else ku.bit_length()   # log2Ceil(Ku):AdderTree 的 runTimeStageNum
    layer = [bits(dw, mul(i)) for i in range(max(P, 1))]
    for _ in range(s):
        layer = [bits(dw, sx(dw, layer[2 * i]) + sx(dw, layer[2 * i + 1])) if 2 * i + 1 < len(layer) else 0
                 for i in range(len(layer) // 2 + 1)]
    out = []
    for j in range(mu * nu):
        c = bits(dw, bits(cw, C[j])) if j < P else 0
        out.append(bits(dw, sx(dw, layer[j] if j < len(layer) else 0) + sx(dw, c)))
    return out


def ref_out(mu, ku, nu, aw, bw, cw, dw, A, B, C):
    return [bits(dw, sx(cw, bits(cw, C[m * nu + n])) + sum(sx(aw, bits(aw, A[m * ku + k])) * sx(bw, bits(bw, B[n * ku + k]))
                                                          for k in range(ku)))
            for m in range(mu) for n in range(nu)]


# ------------------------------------------------------------------ 扫描

SHAPE_VALS = list(range(1, 17))
P_VALS = [16, 32, 64, 128, 256, 512, 1024, 24, 48, 96, 384]
CD_W = [8, 16, 32]
AB_W = [(8, 8)]   # 总线宽按配置取「刚好够」,Aw / Bw 不影响任何一条检查;模拟另外换 (4, 4)、(16, 4)


def sweep(seed=1, sim_per_class=300):
    rnd = random.Random(seed)
    c = {"configs": 0, "tool_accept": 0, "registry_accept": 0, "tool_acc_reg_rej": 0, "tool_rej_reg_acc": 0,
         "tool_acc_reg_rej_by": {}, "tool_rej_reg_acc_by": {}}
    sim = {"registry_accept_sim": 0, "registry_accept_wrong": 0, "tool_acc_reg_rej_sim": 0, "tool_acc_reg_rej_wrong": 0,
           "inputs": "random full-range signed A, B, C; K = 1; configs with Mu, Ku, Nu <= 4 and multiplierNum <= 64"}
    for (aw0, bw0), cw, dw, P, mu, ku, nu in itertools.product(AB_W, CD_W, CD_W, P_VALS, SHAPE_VALS, SHAPE_VALS, SHAPE_VALS):
        aw, bw = aw0, bw0
        c["configs"] += 1
        t_bad = fg_requires(P, aw, bw, cw, dw, [(mu, ku, nu)], **natural_widths(mu, ku, nu, aw, bw, cw, dw))
        r_bad = check(env_of(mu, ku, nu, P, cw, dw))
        t, r = not t_bad, not r_bad
        c["tool_accept"] += t
        c["registry_accept"] += r
        if t and not r:
            c["tool_acc_reg_rej"] += 1
            k = ",".join(r_bad)
            c["tool_acc_reg_rej_by"][k] = c["tool_acc_reg_rej_by"].get(k, 0) + 1
        if r and not t:
            c["tool_rej_reg_acc"] += 1
            k = ",".join(t_bad)
            c["tool_rej_reg_acc_by"][k] = c["tool_rej_reg_acc_by"].get(k, 0) + 1
        if max(mu, ku, nu) <= 4 and P <= 64 and (r or t):
            aw, bw = rnd.choice([(8, 8), (4, 4), (16, 4)])
            A = [rnd.randrange(M(aw)) for _ in range(mu * ku)]
            B = [rnd.randrange(M(bw)) for _ in range(nu * ku)]
            C = [rnd.randrange(M(cw)) for _ in range(mu * nu)]
            right = model_out(mu, ku, nu, P, aw, bw, cw, dw, A, B, C) == ref_out(mu, ku, nu, aw, bw, cw, dw, A, B, C)
            if r:
                sim["registry_accept_sim"] += 1
                sim["registry_accept_wrong"] += not right
            if t and not r:
                sim["tool_acc_reg_rej_sim"] += 1
                sim["tool_acc_reg_rej_wrong"] += not right
    return {"space": "(Aw,Bw) in %s x Cw, Dw in %s x multiplierNum in %s x Mu, Ku, Nu in [1, 16]; bus widths just sufficient"
            % (AB_W, CD_W, P_VALS), "counts": c, "simulation": sim}


def elab_grid_rows(lines):
    """SgElabTest.scala 记下的真 FlexiGen 展开结果(SGELAB 行)vs 这里的转写和登记表。"""
    rows = []
    for line in lines:
        if not line.startswith("SGELAB "):
            continue
        f = line.split()
        mu, ku, nu, P, aw, bw, cw, dw = map(int, f[1:9])
        rows.append((mu, ku, nu, P, aw, bw, cw, dw, f[9] == "ACCEPT", " ".join(f[10:])))
    out = {"configs": len(rows), "flexigen_accept": 0, "transcription_differs": 0, "flexigen_accept_registry_reject": 0,
           "accept_reject_examples": []}
    for mu, ku, nu, P, aw, bw, cw, dw, acc, msg in rows:
        mine = not fg_requires(P, aw, bw, cw, dw, [(mu, ku, nu)], **natural_widths(mu, ku, nu, aw, bw, cw, dw))
        out["flexigen_accept"] += acc
        out["transcription_differs"] += mine != acc
        if acc and check(env_of(mu, ku, nu, P, cw, dw)):
            out["flexigen_accept_registry_reject"] += 1
            if len(out["accept_reject_examples"]) < 4:
                out["accept_reject_examples"].append([mu, ku, nu, P, cw, dw])
    return out


def shipped(cfg_dir):
    """snax_cluster 自带的全部 VersaCore 集群配置(target/snitch_cluster/cfg/*.hjson;要 hjson 模块):每个数据类型组 × 每个空间形状
    的登记表判定和 FlexiGen 检查(转写,用配置里真的总线宽)。"""
    import hjson
    out = []
    for fn in sorted(os.listdir(cfg_dir)):
        if not fn.endswith(".hjson"):
            continue
        cfg = hjson.load(open(os.path.join(cfg_dir, fn), encoding="utf-8"))

        def deref(node):
            if isinstance(node, dict) and "$ref" in node:
                return cfg[node["$ref"].split("/")[-1]]
            return node
        for hive in cfg.get("cluster", {}).get("hives", []):
            for core in hive.get("cores", []):
                for acc in deref(core).get("snax_acc_cfg", []) or []:
                    if acc.get("snax_acc_name") != "snax_versacore":
                        continue
                    for g, shapes in enumerate(acc["snax_versacore_spatial_unrolling"]):
                        cw = acc["snax_versacore_input_c_element_width"][g]
                        dw = acc["snax_versacore_output_d_element_width"][g]
                        P = acc["snax_versacore_mac_num"][g]
                        kinds = (acc["snax_versacore_input_a_data_type"][g], acc["snax_versacore_input_c_data_type"][g])
                        tbad = fg_requires(P, acc["snax_versacore_input_a_element_width"][g],
                                           acc["snax_versacore_input_b_element_width"][g], cw, dw, [tuple(s) for s in shapes],
                                           acc["snax_versacore_array_input_a_width"], acc["snax_versacore_array_input_b_width"],
                                           acc["snax_versacore_array_input_c_width"], acc["snax_versacore_array_output_d_width"],
                                           acc["snax_versacore_serial_a_width"], acc["snax_versacore_serial_b_width"],
                                           acc["snax_versacore_serial_c_d_width"],
                                           len(acc.get("snax_versacore_temporal_unrolling", [1, 2, 3])))
                        for mu, ku, nu in shapes:
                            out.append({"cfg": fn, "group": g, "types": list(kinds), "shape": [mu, ku, nu], "p": P,
                                        "c_w": cw, "d_w": dw, "s_cd": acc["snax_versacore_serial_c_d_width"],
                                        "d_arr": acc["snax_versacore_array_output_d_width"], "flexigen_ok": not tbad,
                                        "registry": check(env_of(mu, ku, nu, P, cw, dw,
                                                                 acc["snax_versacore_serial_c_d_width"],
                                                                 acc["snax_versacore_array_output_d_width"]))})
    return out


def main(argv):
    try:
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    except (AttributeError, ValueError):
        pass
    if "--shipped" in argv:
        rows = shipped(argv[argv.index("--shipped") + 1])
        print(json.dumps(rows, ensure_ascii=False, indent=1))
        return 0
    res = {"registry": "formal/secondgen/flexigen_premises.json", "sweep": sweep()}
    if "--json" in argv:
        print(json.dumps(res, ensure_ascii=False, indent=1))
    else:
        print(json.dumps(res["sweep"], ensure_ascii=False, indent=1))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
