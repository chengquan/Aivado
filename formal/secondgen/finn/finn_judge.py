#!/usr/bin/env python3
"""P7 FINN judge: compares the harness results (finn_csim.py) with the oracle.

Oracle (prereg 6.1): the Lean executable specification, `lake exe finnprem --spec` (formal/.lake/build/bin/finnprem),
one case per line on stdin. No Python transcription of the spec is used.

Per case the verdict is
  pass        C-sim output == spec on every element
  mismatch    some element differs, or the output length differs (detection candidate)
  undefined   equal on every element the spec defines, and the spec leaves some element undefined
              (prereg 6.2: "semantics undefined", not counted); also: all elements undefined
  rejected    FINN rejected the configuration (assert / exception / compile error): category (iii) candidate
  short       the C-sim produced fewer outputs than expected (stalled free-running kernel): detection candidate
  crash / timeout   the flow crashed / did not finish (detection candidates, prereg 5)
  spec_error  the oracle executable failed on the case (oracle error, prereg 6.3)
Next to it, for the explanation only (never the verdict): FINN's own Python execution vs C-sim (`python_eq`) and,
with --model, the Lean transcription model vs C-sim (`model_eq`, plus the Thresholding pre-processing
numSteps / ActVal vs FINN's derived attributes).

Usage: finn_judge.py CASES.jsonl RESULTS.jsonl VERDICTS.jsonl [--model] [--exe PATH]
"""
import json
import os
import subprocess
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
EXE = os.path.normpath(os.path.join(HERE, "..", "..", ".lake", "build", "bin", "finnprem"))


def run_exe(exe, mode, lines):
    p = subprocess.run([exe, mode], input="".join(l + "\n" for l in lines), capture_output=True, text=True,
                       check=True)
    out = [json.loads(l) for l in p.stdout.splitlines() if l.strip()]
    assert len(out) == len(lines), (mode, len(out), len(lines))
    return out


def spec_of(cases, exe=EXE):
    """id -> {"spec": [...]} or {"error": ...}, for a list of case dicts."""
    res = run_exe(exe, "--spec", [json.dumps({k: c[k] for k in ("id", "op", "cfg", "inputs")}) for c in cases])
    return {str(c["id"]): r for c, r in zip(cases, res)}


def compare(out, ref):
    """(n_diff, n_undef, first diffs); ref elements None are undefined."""
    if len(out) != len(ref):
        return None, 0, [("len", len(out), len(ref))]
    nd, nu, first = 0, 0, []
    for i, (a, b) in enumerate(zip(out, ref)):
        if b is None:
            nu += 1
        elif a != b:
            nd += 1
            if len(first) < 8:
                first.append((i, a, b))
    return nd, nu, first


def verdict(res, spec):
    st = res.get("status")
    if st != "ok":
        return {"verdict": st, "msg": (res.get("msg") or "")[-400:]}
    if "error" in spec:
        return {"verdict": "spec_error", "msg": spec["error"]}
    nd, nu, first = compare(res["csim"], spec["spec"])
    v = {"n_out": len(res["csim"]), "n_undef": nu, "diffs": first}
    if nd is None or nd > 0:
        v.update(verdict="mismatch", n_diff=nd)
    elif nu > 0:
        v.update(verdict="undefined", n_diff=0)
    else:
        v.update(verdict="pass", n_diff=0)
    return v


def main(argv):
    import argparse

    ap = argparse.ArgumentParser()
    ap.add_argument("cases")
    ap.add_argument("results")
    ap.add_argument("verdicts")
    ap.add_argument("--model", action="store_true")
    ap.add_argument("--exe", default=EXE)
    a = ap.parse_args(argv)
    cases = [json.loads(l) for l in open(a.cases) if l.strip()]
    results = {str(r["id"]): r for r in (json.loads(l) for l in open(a.results) if l.strip())}
    cases = [c for c in cases if str(c["id"]) in results]
    spec = spec_of(cases, a.exe)
    model = {}
    if a.model:
        ok = [c for c in cases if results[str(c["id"])].get("status") == "ok"]
        lines = [json.dumps({"case": {k: c[k] for k in ("id", "op", "cfg", "inputs")},
                             "derived": results[str(c["id"])]["derived"]}) for c in ok]
        model = {str(c["id"]): r for c, r in zip(ok, run_exe(a.exe, "--model", lines))}
    tally = {}
    with open(a.verdicts, "w") as f:
        for c in cases:
            cid = str(c["id"])
            r = results[cid]
            v = {"id": cid, "op": c["op"]}
            v.update(verdict(r, spec[cid]))
            if r.get("status") == "ok":
                py = r.get("python")
                if isinstance(py, list):
                    nd, _, first = compare(r["csim"], py)
                    v["python_eq"] = nd == 0
                    if nd != 0:
                        v["python_diffs"] = first
                else:
                    v["python_eq"] = None
                    v["python_error"] = (py or {}).get("error") if isinstance(py, dict) else None
                if cid in model:
                    m = model[cid]
                    if "error" in m:
                        v["model_eq"] = None
                        v["model_error"] = m["error"]
                    else:
                        nd, _, first = compare(r["csim"], m["model"])
                        v["model_eq"] = nd == 0
                        if nd != 0:
                            v["model_diffs"] = first
                        if "prep_numSteps" in m:
                            node = list(r["derived"].values())[0]
                            v["prep_eq"] = (m["prep_numSteps"] == node.get("numSteps")
                                            and m["prep_ActVal"] == node.get("ActVal"))
            f.write(json.dumps(v) + "\n")
            key = v["verdict"]
            tally[key] = tally.get(key, 0) + 1
    print(json.dumps(tally, sort_keys=True))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
