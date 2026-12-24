#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""把 run_flexigen_tests.sh 的输出(sbt 日志)收成 formal/secondgen/flexigen_results.json。

    python3 formal/secondgen/flexigen/collect.py <sbt 日志> [<另一份日志> ...] > formal/secondgen/flexigen_results.json
"""
import json
import re
import sys

res = {"flexigen": {"repo": "https://github.com/KULeuven-MICAS/snax_cluster",
                    "commit": "b999090b9bb819d22ccf757f63f0383040392205",
                    "commit_date": "2026-12-07",
                    "chisel_float_submodule": "8b0b24b29c9ddb2594b331eb551af923fa6f05fd",
                    "license": "Apache-2.0 (repository); versacore/*.scala headers: Solderpad Hardware License 0.51",
                    "paper": "X. Yi et al., FlexiGen, IEEE TCAS-I 73(6):4164-4177, 2026 (code link in the abstract)"},
       "array_tests": [], "hjson_c16_d32": None, "elab_grid": []}
pat = re.compile(r"SGRESULT (\w+) (\w+) aw=(\d+) bw=(\d+) cw=(\d+) dw=(\d+) shape=\((\d+),(\d+),(\d+)\) P=(\d+) "
                 r"got=\[([^\]]*)\] ref=\[([^\]]*)\] match=(\w+)")
for path in sys.argv[1:]:
    for line in open(path, encoding="utf-8", errors="replace"):
        m = pat.search(line)
        if m:
            g = m.groups()
            res["array_tests"].append({"backend": g[0], "case": g[1], "aw": int(g[2]), "bw": int(g[3]), "cw": int(g[4]),
                                       "dw": int(g[5]), "shape": [int(g[6]), int(g[7]), int(g[8])], "p": int(g[9]),
                                       "got": [int(x) for x in g[10].split(",")], "ref": [int(x) for x in g[11].split(",")],
                                       "match": g[12] == "true"})
        elif "SGHJSON" in line:
            res["hjson_c16_d32"] = line[line.index("SGHJSON") + 8:].strip()
        elif line.startswith("SGELAB "):
            res["elab_grid"].append(line.strip())
print(json.dumps(res, ensure_ascii=False, indent=1))
