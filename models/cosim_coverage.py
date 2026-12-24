#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""cosim_coverage.py —— 哪些(算子, 档 / 模式)在冻结的提交上协同仿真过(改进清单第 67 条,外部审稿意见「合同要标出没协同仿真过的 DSE 档」)。

    python models/cosim_coverage.py --write     # 从冻结回归的记录重新生成 models/cosim_coverage.json
    python models/cosim_coverage.py             # 印表:每个组合、哪些作业

来源(唯一的事实来源):冻结回归记录 docs/rtl-cleanup/2026-12-10-frozen-regression-2.csv —— scripts/frozen_regress.py 在
tag frozen-1210(3e5985e4)上跑出来的 498 个作业(id、组、算子、档、模式、kind、verdict、cmd);外加补缺口的记录
docs/rtl-cleanup/2026-12-10-frozen-regression-2-gaps.csv(改进清单第 67 条:交付清单用到、上面 498 个作业没跑过的 4 个组合,
同一个驱动的 gap / gap_elem 两条线,同样在 frozen-1210 的树上跑;作业在本仓库的 scripts/frozen_regress.py 里,每行的 id 和 cmd
都必须和作业表逐字一致)。只收 kind = pos、verdict = PASS、
组是 lean(Lean 监视器 / Lean 参考对拍)、unit-ref(单元台对 Python 参考逐位比)、soc-flat(生成的平铺顶层)的作业;
soc(整片回归,每个台自己的缺省档)、neg(反向对照)、lean-proof / dse(不是仿真)不算。
每个作业按它的命令行(宏、环境变量、运行器的缺省档)推出它跑的是哪个(算子, 档 / 模式);规则在 job_combos 里逐条写明,
和运行器在 frozen-1210 上的缺省值一致(formal/cosim/run_*.sh、src/operator/ops/*/tb/run_*.sh、conv_shell.v / convdw_shell.v 的缓存缺省)。

档 / 模式的键(TIER_KEYS)= DSE 选的旋钮(Tout、Tin、权重缓存、读通路 / 装载宽度、MX 行数 / 读口)+ 精度 / 功能模式(INT4 / INT8 权重、
MX 编进的格式、逐元素查表的函数)。别的构建宏(时序流水级数、MCIF 额度、互联的 outstanding)不进键,合同里照列(NOT_KEYED_MACROS)。

保证合同(models/assurance_contract.py)的 cosim 一节按设计的算子实例(matrix 组拆成 GEMM / Softmax / LayerNorm / CHPool,
elem 组拆成 Elementwise / Filter)逐个查这张表:档 / 模式完全相同的组合在不在、哪些作业;不在的标 NOT co-simulated,
并给出最近的组合(差哪几个键)。scripts/check_cosim_coverage.py 查 27 份交付清单。
"""
import csv
import hashlib
import json
import os
import re
import subprocess
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
FROZEN_TAG = "frozen-1210"
FROZEN_COMMIT = "3e5985e475fa8c165ba96757490450509c23fe1b"
CSV_REL = "docs/rtl-cleanup/2026-12-10-frozen-regression-2.csv"
GAPS_CSV_REL = "docs/rtl-cleanup/2026-12-10-frozen-regression-2-gaps.csv"   # 第 67 条补的作业(同一 tag 的树)
SCRIPT_REL = "scripts/frozen_regress.py"
TABLE_REL = "models/cosim_coverage.json"
SCHEMA = "aivado-cosim-coverage/1"
EVIDENCE_GROUPS = ("lean", "unit-ref", "soc-flat")
#   每种算子实例的键(次序就是印出来的次序)
TIER_KEYS = {
    "convint8": ("tin", "tout", "wt_fmt", "wt_port", "wt_buf_bytes"),
    "convdw": ("tin", "tout", "wt_fmt", "wt_port", "wt_buf_bytes"),
    "conv": ("tout", "tin"),
    "depthwise": ("tout",),
    "pool": ("tout",),
    "matrix.gemm": ("tout", "wt_intake", "prefetch"),
    "matrix.softmax": ("tout",),
    "matrix.ln": ("tout",),
    "matrix.chpool": ("tout",),
    "elem.elem": ("tout", "lut", "vla"),
    "elem.filter": ("tout",),
    "mx": ("rows", "rd_dw", "rd_path", "fmt_set", "kmax"),
}
#   不进键、但会改这个实例 RTL 的构建宏(合同照列,读的人知道键没管它们)
NOT_KEYED_MACROS = ("GELU_PIPE7", "MCIF_CREDIT_2X", "RSZ_OUT_RD_PIPE=1", "ARB_MULTI_OUTSTANDING", "SPLIT_MULTI_OUTSTANDING",
                    "XBAR_INORDER_ID", "CI8_NARROW_ACC", "SPLIT_POW2_SHIFT")
MX_FMT_DEFAULT = "0x1080"          # MATRIX_defines.vh:MXINT8 | MXFP4
MX_KMAX_DEFAULT = 8192
#   run_mx_acc.sh / run_rd2p.sh 的模式 → 编进的格式(frozen-1210 的 run_mx_acc.sh 第 43-53 行;没列的模式用缺省掩码)
MX_MODE_FMT = {"nv": "0x3080", "nvperf": "0x3080", "f6": "0x1880", "f6perf": "0x1880", "all4": "0x3880", "kmax": "0x3880",
               "f8": "0x1090", "m8": "0x1180", "all6": "0x3990", "m5": "0x1280", "all7": "0x3B90"}


def _sha(data):
    return hashlib.sha256(data).hexdigest()


def _file_sha(rel):
    with open(os.path.join(ROOT, rel), "rb") as f:
        return _sha(f.read().replace(b"\r\n", b"\n"))


def conv_buf_default(tout):
    """conv_shell.v / convdw_shell.v(frozen-1210):INT8 档没给 WT_BUF_LOG2_OVR 时,权重缓存 2^20 / 2^21 / 2^22 位(Tout ≤ 16 / ≤ 32 / 更大)。"""
    return (1 << (20 if tout <= 16 else 21 if tout <= 32 else 22)) // 8


def fmt_set(text):
    """16'h1880 / 0x1880 → "0x1880"。"""
    m = re.search(r"h([0-9A-Fa-f]{4})", text) or re.search(r"0x([0-9A-Fa-f]{4})", text)
    return "0x" + m.group(1).upper() if m else MX_FMT_DEFAULT


def _num(cmd, name, default):
    #   -DMX_ROWS=8 里 D 和 M 之间没有词边界,\b 不行:前面是行首、空白、引号或 -D
    m = re.search(r"(?:^|[\s\"']|-D)%s=(\d+)" % re.escape(name), cmd)
    return int(m.group(1)) if m else default


def _conv_attrs(macros, port512=False, int4=None):
    tout = 32 if "TOUT_T32" in macros else 8
    tin = 64 if "CI8_TIN_T64" in macros else 32 if "CI8_TIN_T32" in macros else 16
    m = re.search(r"WT_BUF_LOG2_OVR=(\d+)", macros)
    buf = (1 << int(m.group(1))) // 8 if m else conv_buf_default(tout)
    if int4 is None:
        int4 = "TB_WT_INT4" in macros
    return {"tin": tin, "tout": tout, "wt_fmt": "int4" if int4 else "int8",
            "wt_port": 512 if (port512 or "TB_WT_RD512" in macros) else 256, "wt_buf_bytes": buf}


P64_FLAT = "-DTOUT_T32 -DCI8_TIN_T64 -DTIN_T64 -DCI8_ARR_TIN=64 -DCI8_ARR_TOUT=32 -DWT_BUF_LOG2_OVR=23"   # run_e2e_flat.sh 的缺省档


def job_combos(row):
    """一个冻结回归作业 → [(算子实例, 键 dict)];不是算子档的(互联、单元件、证明)返回 []。"""
    cmd, tier = row["cmd"], row["tier"]
    tout_lbl = re.match(r"Tout (\d+)", tier)
    tout_lbl = int(tout_lbl.group(1)) if tout_lbl else None
    if re.search(r"run_(conv|flow|flowq)\.sh", cmd) or "frozen_regress_zero.sh i8" in cmd:
        return [("convint8", _conv_attrs(cmd))]
    if "run_e2e_flat.sh" in cmd:
        return [("convint8", _conv_attrs(P64_FLAT, port512=_num(cmd, "WT512", 0) == 1))]
    if "run_conv_w4_layers.sh" in cmd:                         # TIERS 缺省 "t32 t64",W4 宏
        return [("convint8", _conv_attrs("-DTOUT_T32 -DCI8_TIN_T32", int4=True)),
                ("convint8", _conv_attrs("-DTOUT_T32 -DCI8_TIN_T64 -DWT_BUF_LOG2_OVR=23", int4=True))]
    if "run_fuseq.sh" in cmd:                                  # 运行器里写死的 TIER:Tout 32、Tin 32,convdw_shell 的缓存缺省
        return [("convdw", {"tin": 32, "tout": 32, "wt_fmt": "int8", "wt_port": 256, "wt_buf_bytes": conv_buf_default(32)})]
    if "run_convfp_tiers.sh" in cmd:
        return [("conv", {"tout": a, "tin": b}) for a, b in ((8, 16), (16, 16), (16, 32), (32, 32), (32, 64))]
    if "run_convfp.sh" in cmd:
        return [("conv", {"tout": _num(cmd, "TOUT", 16), "tin": _num(cmd, "TIN", 16)})]
    if "run_dw.sh" in cmd:
        return [("depthwise", {"tout": _num(cmd, "T", 32)})]
    if "run_pool.sh" in cmd:
        return [("pool", {"tout": _num(cmd, "T", 32)})]
    if "run_mvm.sh" in cmd:
        return [("matrix.gemm", {"tout": _num(cmd, "TOUT", 16), "wt_intake": "rd512" if "ACC_GEMM_WT_RD512" in cmd else "native",
                                 "prefetch": _num(cmd, "GEMM_WT_PREFETCH", 0)})]
    for sub, sc in (("softmax", "run_softmax.sh"), ("ln", "run_ln.sh"), ("chpool", "run_chpool.sh")):
        if sc in cmd:
            return [("matrix." + sub, {"tout": _num(cmd, "TOUT", 16)})]
    if "run_filter.sh" in cmd:
        return [("elem.filter", {"tout": _num(cmd, "TOUT", 16)})]
    if "run_elem.sh" in cmd:
        lut = "gelu_new" if "ELEM_GELU_NEW" in cmd else "gelu" if "ELEM_GELU" in cmd else "silu"
        return [("elem.elem", {"tout": _num(cmd, "TOUT", 16), "lut": lut, "vla": int("ELEM_VLA" in cmd)})]
    if "run_mx.sh" in cmd:                                     # Lean 对拍台:256 位读口、单路、缺省掩码
        return [("mx", {"rows": _num(cmd, "MX_ROWS", 1), "rd_dw": 256, "rd_path": "single", "fmt_set": MX_FMT_DEFAULT,
                        "kmax": MX_KMAX_DEFAULT})]
    if "run_mx_acc.sh" in cmd:
        mode = cmd.split("run_mx_acc.sh", 1)[1].split()[0]
        return [("mx", {"rows": _num(cmd, "MX_ROWS", 1), "rd_dw": _num(cmd, "MX_RD_DW", 256),
                        "rd_path": "2path" if "MX_TB_2PATH=1" in cmd else "single",
                        "fmt_set": MX_MODE_FMT.get(mode, MX_FMT_DEFAULT), "kmax": 16384 if mode == "kmax" else MX_KMAX_DEFAULT})]
    if "run_rd2p.sh" in cmd:                                   # 8 行、512 位读口经 axi_rd_2path 拆两路(作业的档那一栏)
        modes = cmd.split("run_rd2p.sh", 1)[1].split() or ["quick"]
        out = []
        for m in modes:
            a = {"rows": 8, "rd_dw": 512, "rd_path": "2path", "fmt_set": MX_MODE_FMT.get(m, MX_FMT_DEFAULT),
                 "kmax": 16384 if m == "kmax" else MX_KMAX_DEFAULT}
            if ("mx", a) not in out:
                out.append(("mx", a))
        return out
    return []


def _frozen_job_ids():
    """tag frozen-1210 上 scripts/frozen_regress.py 的作业表(只执行它定义作业的那部分:模块级代码,不跑 main)。"""
    src = subprocess.run(["git", "-C", ROOT, "show", "%s:%s" % (FROZEN_TAG, SCRIPT_REL)], capture_output=True,
                         check=True).stdout
    ns = {"__name__": "frozen_regress_at_tag", "__file__": os.path.join(ROOT, SCRIPT_REL)}
    exec(compile(src.decode("utf-8"), SCRIPT_REL + "@" + FROZEN_TAG, "exec"), ns)
    return [j["id"] for j in ns["JOBS"]], _sha(src.replace(b"\r\n", b"\n"))


def _current_jobs():
    """本仓库 scripts/frozen_regress.py 的作业表 {id: cmd}(补缺口的作业在这里,不在 tag 上)。"""
    p = os.path.join(ROOT, SCRIPT_REL)
    with open(p, encoding="utf-8") as f:
        src = f.read()
    ns = {"__name__": "frozen_regress_here", "__file__": p}
    exec(compile(src, SCRIPT_REL, "exec"), ns)
    return {j["id"]: j["cmd"] for j in ns["JOBS"]}


def build_table(include_gaps=True):
    """冻结回归记录(+ 补缺口的记录)→ 表(dict,键的次序固定、不含时间:同样的输入逐字相同)。
    include_gaps=False:只用 498 个作业的主记录(check_cosim_coverage.py 的反向对照:那 4 个组合必须重新变成没仿真过)。"""
    tag_commit = subprocess.run(["git", "-C", ROOT, "rev-parse", FROZEN_TAG + "^{commit}"], capture_output=True, text=True,
                                check=True).stdout.strip()
    if tag_commit != FROZEN_COMMIT:
        raise SystemExit("tag %s 指向 %s,不是记录的 %s" % (FROZEN_TAG, tag_commit, FROZEN_COMMIT))
    ids, script_sha = _frozen_job_ids()
    with open(os.path.join(ROOT, CSV_REL), encoding="utf-8", newline="") as f:
        rows = list(csv.DictReader(f))
    gap_rows, gap_src = [], None
    if include_gaps:
        with open(os.path.join(ROOT, GAPS_CSV_REL), encoding="utf-8", newline="") as f:
            gap_rows = list(csv.DictReader(f))
        here = _current_jobs()
        gap_src = {"record": GAPS_CSV_REL, "record_sha256": _file_sha(GAPS_CSV_REL), "jobs_in_record": len(gap_rows),
                   "job_list": "%s (this tree; lines gap / gap_elem), run on the %s tree" % (SCRIPT_REL, FROZEN_TAG),
                   "ids_not_in_job_list": sorted(r["id"] for r in gap_rows if r["id"] not in here),
                   "cmd_differs_from_job_list": sorted(r["id"] for r in gap_rows if r["id"] in here and here[r["id"]] != r["cmd"]),
                   "ids_also_in_main_record": sorted(set(r["id"] for r in gap_rows) & set(r["id"] for r in rows))}
        bad = gap_src["ids_not_in_job_list"] + gap_src["cmd_differs_from_job_list"] + gap_src["ids_also_in_main_record"]
        if bad:
            raise SystemExit("%s: 这些行的 id / cmd 和 %s 的作业表对不上(或和主记录重名):%s" % (GAPS_CSV_REL, SCRIPT_REL, ", ".join(bad)))
    combos, skipped = {}, []
    for r in rows + gap_rows:
        if r["kind"] != "pos" or r["verdict"] != "PASS" or r["group"] not in EVIDENCE_GROUPS:
            skipped.append({"id": r["id"], "why": "kind %s, group %s, verdict %s" % (r["kind"], r["group"], r["verdict"])})
            continue
        cs = job_combos(r)
        if not cs:
            skipped.append({"id": r["id"], "why": "not an operator tier (%s)" % r["operator"]})
            continue
        for op, a in cs:
            key = json.dumps([op, a], sort_keys=True)
            combos.setdefault(key, {"operator": op, "tier": dict((k, a[k]) for k in TIER_KEYS[op]), "jobs": []})
            combos[key]["jobs"].append({"id": r["id"], "group": r["group"], "mode": r["mode"]})
    order = list(TIER_KEYS)
    out = sorted(combos.values(), key=lambda c: (order.index(c["operator"]), json.dumps(c["tier"], sort_keys=True)))
    return {"schema": SCHEMA,
            "generator": "models/cosim_coverage.py --write (from the frozen regression record; do not edit)",
            "frozen": {"tag": FROZEN_TAG, "commit": FROZEN_COMMIT},
            "source": {"record": CSV_REL, "record_sha256": _file_sha(CSV_REL), "jobs_in_record": len(rows),
                       "job_list": "%s at %s" % (SCRIPT_REL, FROZEN_TAG), "job_list_sha256": script_sha,
                       "jobs_in_job_list": len(ids),
                       "record_ids_not_in_job_list": sorted(set(r["id"] for r in rows) - set(ids)),
                       "job_list_ids_not_in_record": sorted(set(ids) - set(r["id"] for r in rows))},
            "gap_record": gap_src,
            "evidence": {"groups": list(EVIDENCE_GROUPS), "kind": "pos", "verdict": "PASS",
                         "tier_keys": {k: list(v) for k, v in TIER_KEYS.items()},
                         "not_keyed_macros": list(NOT_KEYED_MACROS)},
            "combos": out,
            "skipped": skipped}


def to_json(t):
    return json.dumps(t, ensure_ascii=False, indent=1) + "\n"


_TABLE = None


def load_table():
    global _TABLE
    if _TABLE is None:
        with open(os.path.join(ROOT, TABLE_REL), encoding="utf-8") as f:
            _TABLE = json.load(f)
    return _TABLE


def _def_val(defines, name):
    for d in defines:
        if d.startswith(name + "="):
            return d.split("=", 1)[1]
    return None


def instances(design, defines):
    """设计(保证合同的 design + 构建宏)→ 算子实例 [(实例名, 键 dict)]。matrix / elem 组按子算子拆开(被 DISABLE_* 关掉的不算)。"""
    defines = list(defines or [])
    ds = set(defines)
    tout, tin, buf = design.get("tout") or {}, design.get("tin") or {}, design.get("conv_wt_buf_bytes") or {}
    out = []
    for k in design.get("operators") or []:
        t = int(tout.get(k, 0) or 0)
        if k in ("convint8", "convdw"):
            int4 = "CONV_WT_FMT_SET" in "".join(defines) and fmt_set(_def_val(defines, "CONV_WT_FMT_SET") or "") == "0x0001"
            out.append((k, {"tin": int(tin.get(k) or t), "tout": t, "wt_fmt": "int4" if int4 else "int8",
                            "wt_port": 512 if "ACC_CONV_WT_RD512" in ds else 256,
                            "wt_buf_bytes": int(buf.get(k) or conv_buf_default(t))}))
        elif k == "conv":
            out.append((k, {"tout": t, "tin": int(tin.get(k) or t)}))
        elif k in ("pool", "depthwise"):
            out.append((k, {"tout": t}))
        elif k == "matrix":
            for sub, dis in (("gemm", "DISABLE_GEMM"), ("softmax", "DISABLE_SOFTMAX"), ("ln", "DISABLE_LN"),
                             ("chpool", "DISABLE_CHPOOL")):
                if dis in ds:
                    continue
                a = {"tout": t}
                if sub == "gemm":
                    a.update(wt_intake="rd512" if "ACC_GEMM_WT_RD512" in ds else "native",
                             prefetch=int(_def_val(defines, "GEMM_WT_PREFETCH") or 0))
                out.append(("matrix." + sub, a))
        elif k == "elem":
            lut = "gelu_new" if "ELEM_GELU_NEW" in ds else "gelu" if "ELEM_GELU" in ds else "silu"
            out.append(("elem.elem", {"tout": t, "lut": lut, "vla": int("ELEM_VLA" in ds)}))
            if "DISABLE_FILTER" not in ds:
                out.append(("elem.filter", {"tout": t}))
        elif k == "mx":
            mx = design.get("mx") or {}
            out.append(("mx", {"rows": int(mx.get("mx_rows") or _def_val(defines, "MX_ROWS") or 1),
                               "rd_dw": int(_def_val(defines, "MX_RD_DW") or 256),
                               "rd_path": "2path" if "ACC_MX_RD512" in ds else "single",
                               "fmt_set": fmt_set(_def_val(defines, "MX_WT_FMT_SET") or MX_FMT_DEFAULT),
                               "kmax": int(mx.get("kmax") or MX_KMAX_DEFAULT)}))
        else:
            out.append((k, {"tout": t}))
    return out


def _label(op, a):
    return "%s %s" % (op, " ".join("%s=%s" % (k, a[k]) for k in TIER_KEYS.get(op, sorted(a))))


def status(design, defines, table=None):
    """保证合同的 cosim 一节。table:别的表(反向对照用;缺省是入库的 models/cosim_coverage.json)。"""
    tab = table if table is not None else load_table()
    by = {}
    for c in tab["combos"]:
        by.setdefault(c["operator"], []).append(c)
    insts, miss = [], []
    for op, a in instances(design, defines):
        hit = next((c for c in by.get(op, []) if c["tier"] == a), None)
        it = {"operator": op, "tier": a}
        if hit:
            it["status"] = "co-simulated"
            it["jobs"] = [j["id"] for j in hit["jobs"]]
            it["evidence_groups"] = sorted(set(j["group"] for j in hit["jobs"]))
        else:
            it["status"] = "NOT co-simulated"
            near = sorted(by.get(op, []), key=lambda c: (sum(c["tier"].get(k) != a.get(k) for k in a),
                                                        json.dumps(c["tier"], sort_keys=True)))[:3]
            it["nearest"] = [{"tier": c["tier"], "differs_in": [k for k in a if c["tier"].get(k) != a.get(k)],
                              "jobs": [j["id"] for j in c["jobs"]][:4]} for c in near]
            miss.append(_label(op, a))
        insts.append(it)
    return {"source": TABLE_REL, "table_sha256": _file_sha(TABLE_REL),
            "frozen": dict(tab["frozen"]),
            "key": "an instance counts as co-simulated only if a passing frozen-regression job (groups %s) ran exactly "
                   "its tier / mode key (tier_keys in %s); the matrix group is split into GEMM / Softmax / LayerNorm / "
                   "CHPool and the elem group into Elementwise / Filter" % ("/".join(EVIDENCE_GROUPS), TABLE_REL),
            "build_macros_not_in_key": [m for m in NOT_KEYED_MACROS if m in set(defines or [])],
            "instances": insts,
            "all_cosimulated": not miss,
            "not_cosimulated": miss}


def main(argv):
    try:
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    except (AttributeError, ValueError):
        pass
    t = build_table()
    if "--write" in argv:
        with open(os.path.join(ROOT, TABLE_REL), "w", encoding="utf-8", newline="\n") as f:
            f.write(to_json(t))
        print("写 %s:%d 个组合,%d 个作业没用上" % (TABLE_REL, len(t["combos"]), len(t["skipped"])))
        return 0
    for c in t["combos"]:
        print("%-60s %s" % (_label(c["operator"], c["tier"]), ", ".join(j["id"] for j in c["jobs"])[:150]))
    print("%d 个组合;没用上的作业 %d 个;记录里有、tag 的作业表里没有的:%s" % (
        len(t["combos"]), len(t["skipped"]), ", ".join(t["source"]["record_ids_not_in_job_list"]) or "-"))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
