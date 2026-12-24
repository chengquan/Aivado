#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""check_fmt_fanout.py —— 判 scripts/fmt_fanout.tcl 的报告:只编进一种格式的角色,FMT 位不许扇出到 CSR 之外。

    python scripts/check_fmt_fanout.py <..._fmtfanout.txt> [宏 ...]

docs/B6-逐算子精度-设计.md §3.4:单一格式的角色没有运行时选择,它在 FMT 寄存器里的位只喂 CSR 自己(起跑检查 fmt_ok、读回);
多种格式的角色(gemm 的 wt、mx 的 wt,ops_builtin.json 的 fmt_params)才扇出到引擎。
每个 CSR 角色编进了哪些格式:CSR 规格 scripts/csr/specs/<算子>.json 的 fmt_set(交付的选择);
  fmt_params 的角色看宏(命令行给的 <宏>=16'hXXXX,和建这份网表时的宏集相同;没给 = 交付的选择)。
报告里的 CSR 模块名是 <算子>_csr(Vivado 可能加 __parameterized<N> 后缀)。

判定:单一格式的角色有 CSR 之外的端点 → FAIL;多格式的角色没有任何 CSR 之外的端点 → 只提示(引擎没用到格式,值得看一眼)。
退出码:0 通过,1 有越界,2 报告读不了 / 是空的。
"""
import glob
import json
import os
import re
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(ROOT, "scripts"))
from check_fmt_decl import vh_params, mask   # noqa: E402  格式名 → 位号,和 fmt-decl 同一份

ROLES = ("act", "wt", "out")


def compiled_sets(defines):
    """{CSR 算子: {角色: 掩码}}:CSR 规格的 fmt_set,fmt_params 的角色按宏改写。"""
    env = vh_params()
    sets = {}
    for p in glob.glob(os.path.join(ROOT, "scripts", "csr", "specs", "*.json")):
        fs = json.load(open(p, encoding="utf-8")).get("fmt_set", {})
        sets[os.path.splitext(os.path.basename(p))[0]] = {r: mask(fs.get(r, []), env) for r in ROLES}
    vals = dict(d.split("=", 1) for d in defines if "=" in d)
    reg = json.load(open(os.path.join(ROOT, "gui", "ops_builtin.json"), encoding="utf-8"))
    for unit, ent in reg.items():
        if unit.startswith("__"):
            continue
        for op, roles in ent.get("fmt_params", {}).items():
            for r, prm in roles.items():
                if prm["macro"] in vals:
                    sets[op][r] = int(vals[prm["macro"]].split("'h")[-1], 16)
    return sets


def main(argv):
    if not argv:
        print(__doc__)
        return 2
    rep, defines = argv[0], argv[1:]
    if not os.path.isfile(rep):
        print("check_fmt_fanout:没有报告 %s" % rep)
        return 2
    sets = compiled_sets(defines)
    rows = [l.split() for l in open(rep, encoding="utf-8") if l.strip()]
    if not rows:
        print("check_fmt_fanout:%s 是空的(网表里没找到 fmt_q 寄存器)" % rep)
        return 2
    bad, quiet, seen = [], set(), {}
    for row in rows:
        mod, inst, role, n_out = row[0], row[1], row[2], int(row[5])
        op = re.sub(r"__parameterized\d+$", "", mod)
        if not op.endswith("_csr") or op[:-4] not in sets:
            bad.append("%s:模块 %s 对不上任何 CSR 规格" % (inst, mod))
            continue
        op = op[:-4]
        multi = bin(sets[op][role]).count("1") > 1
        key = (inst, role)
        seen.setdefault(key, [op, multi, 0])
        seen[key][2] += n_out
        if n_out and not multi:
            bad.append("%s %s 位 %s:只编进一种格式,却有 %d 个 CSR 之外的端点,例如 %s"
                       % (inst, role, row[3], n_out, " ".join(row[6:9])))
    for (inst, role), (op, multi, n) in sorted(seen.items()):
        if multi and n == 0:
            quiet.add("%s %s(%s 编进多种格式,但 FMT 没有扇出到引擎)" % (inst, role, op))
    for b in bad:
        print("  FAIL " + b)
    for q in sorted(quiet):
        print("  注意 " + q)
    n_multi = sum(1 for v in seen.values() if v[1])
    print("fmt-fanout:%s —— %d 个 CSR 角色(其中多格式 %d 个),%s"
          % (os.path.basename(rep), len(seen), n_multi, "PASS" if not bad else "%d 处越界" % len(bad)))
    return 1 if bad else 0


if __name__ == "__main__":
    try:
        sys.stdout.reconfigure(encoding="utf-8")
    except (AttributeError, ValueError):
        pass
    sys.exit(main(sys.argv[1:]))
