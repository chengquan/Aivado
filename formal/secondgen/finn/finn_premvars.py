#!/usr/bin/env python3
"""P7 FINN premise variables: the registry environment (finn_premises.json "vars") of one case, and the
evaluation of registry predicates and of their atomic conjuncts.

env(case, derived) uses the case (configuration + inputs) and the attributes FINN derived for it (the harness's
"derived", or finn_csim.derive_only). Range variables are the worst case over the input type with the case's
actual weights (calculate_matvec_accumulator_range semantics), which bounds every input of that type; for
ElementwiseBinary the operand types are FINN's (after MinimizeWeightBitWidth narrowed a constant operand).

Atomic premises (prereg 5, arm D): every conjunct of every registry predicate ("<entry>#<k>"), plus every registry
entry without a predicate, as a named Python check over (case, derived) (NOPRED below).
"""
import json
import math
import os

HERE = os.path.dirname(os.path.abspath(__file__))
REGISTRY = os.path.join(HERE, "finn_premises.json")

OPSCOPE = {"MVAU": "op:mvau", "VVAU": "op:vvau", "Thresholding": "op:thr", "Requant": "op:rq",
           "GlobalAccPool": "op:gap"}


def scope_of(case):
    op = case["op"]
    if op == "ElementwiseBinary":
        return {"Add": "op:add", "Sub": "op:sub", "Mul": "op:mul"}[case["cfg"]["op"]]
    if op == "Pool":
        return "op:qavg" if case["cfg"]["op"] == "QuantAvgPool2d" else "op:maxpool"
    return OPSCOPE[op]


# ---------------------------------------------------------------------------------------------- datatypes
def dtype(name):
    """(w, s, lo, hi, bipolar) of a QONNX integer type name; BIPOLAR is exported as 1-bit BINARY (w=1, s=0)."""
    if name == "BIPOLAR":
        return 1, 0, -1, 1, True
    if name == "BINARY":
        return 1, 0, 0, 1, False
    if name.startswith("UINT"):
        w = int(name[4:])
        return w, 0, 0, 2 ** w - 1, False
    if name.startswith("INT"):
        w = int(name[3:])
        return w, 1, -(2 ** (w - 1)), 2 ** (w - 1) - 1, False
    raise ValueError("not an integer datatype: %s" % name)


def node(derived):
    vals = [v for k, v in derived.items() if not k.startswith("Transpose")]
    return vals[0]


def prod(bx, bw, x, w):
    if bx and bw:
        return 1 if x == w else 0
    return x * w


def dot_bounds(idt, wdt, cols):
    """(acc_hi, acc_lo) over every output column (a list of weight lists), inputs anywhere in idt."""
    _, _, lo, hi, bx = dtype(idt)
    bw = dtype(wdt)[4]
    xs = [lo, hi] if not bx else [-1, 1]
    H, L = 0, 0
    for col in cols:
        h = sum(max(prod(bx, bw, x, w) for x in xs) for w in col)
        l = sum(min(prod(bx, bw, x, w) for x in xs) for w in col)
        H, L = max(H, h), max(L, -l)
    return H, L


def _act_env(e, nd, cfg):
    if cfg.get("noActivation", 0) == 1:
        return
    av = int(nd["ActVal"])
    e["act_pos"], e["act_neg"] = max(av, 0), max(-av, 0)
    e["n_steps"] = int(nd.get("numSteps", 0)) if "numSteps" in nd else None


def env(case, derived):
    op, cfg, inp = case["op"], case["cfg"], case["inputs"]
    nd = node(derived)
    e = {}
    if op in ("MVAU", "VVAU"):
        if op == "MVAU":
            mw, mh = nd["MW"], nd["MH"]
            W = inp["W"]
            cols = [[W[j * mh + o] for j in range(mw)] for o in range(mh)]
            e.update(mw=mw, mh=mh)
        else:
            ch, (kh, kw) = cfg["Channels"], cfg["Kernel"]
            kk = kh * kw
            W = inp["W"]
            cols = [[W[c * kk + k] for k in range(kk)] for c in range(ch)]
            e.update(kk=kk, ch=ch)
        e.update(simd=nd["SIMD"], pe=nd["PE"])
        e["acc_hi"], e["acc_lo"] = dot_bounds(cfg["inputDataType"], cfg["weightDataType"], cols)
        odt = nd["outputDataType"]
        if cfg.get("noActivation", 0) == 1:
            k = dtype(odt)
        else:
            k = dtype(nd["tensor_dt_in2"])
            a = dtype(nd["accDataType"])
            e.update(a_w=a[0], a_s=a[1])
            # MVAU / VVAU keep every threshold column (RoundAndClipThresholds only clips the values)
            e["n_steps"] = len(inp["T"][0]) if inp.get("T") else 0
            av = int(nd["ActVal"])
            e["act_pos"], e["act_neg"] = max(av, 0), max(-av, 0)
        e.update(k_w=k[0], k_s=k[1])
        o = dtype(odt)
        e.update(o_w=o[0], o_s=o[1])
    elif op == "Thresholding":
        o = dtype(nd["outputDataType"])
        av = int(nd["ActVal"])
        e.update(o_w=o[0], o_s=o[1], act_pos=max(av, 0), act_neg=max(-av, 0), n_steps=int(nd["numSteps"]))
    elif op == "ElementwiseBinary":
        l, r, o = dtype(nd["lhs_dtype"]), dtype(nd["rhs_dtype"]), dtype(nd["out_dtype"])
        e.update(l_hi=max(l[3], 0), l_lo=max(-l[2], 0), r_hi=max(r[3], 0), r_lo=max(-r[2], 0), o_w=o[0], o_s=o[1])
    elif op == "Pool" and cfg["op"] == "QuantAvgPool2d":
        i = dtype(cfg["inputDataType"])
        k = cfg["kernel"]
        o = dtype(nd["OutputDataType"])
        e.update(s_hi=max(i[3], 0) * k * k, s_lo=max(-i[2], 0) * k * k, acc_w=int(nd["AccumBits"]), i_s=i[1],
                 shift=int(nd["Size"]), o_w=o[0], o_s=o[1])
    elif op == "GlobalAccPool":
        i = dtype(cfg["inputDataType"])
        npx = math.prod(cfg["numInputVectors"])
        o = dtype(nd["tensor_dt_out"])
        e.update(s_hi=max(i[3], 0) * npx, s_lo=max(-i[2], 0) * npx, o_w=o[0], o_s=o[1])
    return e


# ---------------------------------------------------------------------------------------------- predicates
def ev(t, e):
    """Evaluate a registry term (E) over env e (Nat semantics; sub truncates at 0, cdiv / mod by 0 give 0)."""
    if "lit" in t:
        return t["lit"]
    if "var" in t:
        v = e.get(t["var"])
        if v is None:
            raise KeyError(t["var"])
        return v
    a = [ev(x, e) for x in t["args"]]
    o = t["op"]
    if o == "add":
        return a[0] + a[1]
    if o == "mul":
        return a[0] * a[1]
    if o == "sub":
        return max(a[0] - a[1], 0)
    if o == "mod":
        return a[0] % a[1] if a[1] else a[0]
    if o == "cdiv":
        return -(-a[0] // a[1]) if a[1] else 0
    if o == "pow2":
        return 2 ** a[0]
    raise ValueError(o)


def holds(p, e):
    o = p["op"]
    if o == "tt":
        return True
    if o in ("le", "lt", "eq"):
        a, b = ev(p["args"][0], e), ev(p["args"][1], e)
        return a <= b if o == "le" else (a < b if o == "lt" else a == b)
    if o == "and":
        return all(holds(x, e) for x in p["args"])
    if o == "or":
        return any(holds(x, e) for x in p["args"])
    if o == "imp":
        return (not holds(p["args"][0], e)) or holds(p["args"][1], e)
    if o == "mem":
        v = ev(p["args"][0], e)
        return v in [ev(x, e) for x in p["args"][1:]]
    raise ValueError(o)


def margin(p, e):
    """Signed distance of an atom: >= 0 holds (0 = tight), < 0 violated. le: b - a; lt: b - a - 1;
    eq: -|a - b| (0 = holds)."""
    o = p["op"]
    a, b = ev(p["args"][0], e), ev(p["args"][1], e)
    if o == "le":
        return b - a
    if o == "lt":
        return b - a - 1
    if o == "eq":
        return -abs(a - b)
    raise ValueError(o)


def conjuncts(p):
    if p["op"] == "and":
        out = []
        for x in p["args"]:
            out += conjuncts(x)
        return out
    return [p]


def term_text(t):
    if "lit" in t:
        return str(t["lit"])
    if "var" in t:
        return t["var"]
    a = [term_text(x) for x in t["args"]]
    sym = {"add": "+", "mul": "*", "sub": "-", "mod": "%", "cdiv": "/^"}
    if t["op"] == "pow2":
        return "2^(%s)" % a[0]
    return "(%s %s %s)" % (a[0], sym[t["op"]], a[1])


def atom_text(p):
    sym = {"le": "<=", "lt": "<", "eq": "=="}
    return "%s %s %s" % (term_text(p["args"][0]), sym[p["op"]], term_text(p["args"][1]))


# ---------------------------------------------------------------------------------------------- no-pred entries
def _rows_sorted(T):
    return all(all(a <= b for a, b in zip(r, r[1:])) for r in T)


def _f32(bits):
    import struct

    return struct.unpack("<f", struct.pack("<I", bits & 0xFFFFFFFF))[0]


def _exact_frac(bits):
    from fractions import Fraction

    return Fraction(_f32(bits))


def nopred_margin(eid, case, derived):
    """Margin of a predicate-free entry on a case (>= 0 holds, < 0 violated; None: not applicable)."""
    op, cfg, inp = case["op"], case["cfg"], case["inputs"]
    nd = node(derived) if derived else {}
    if eid == "thr.sorted":
        if op != "Thresholding":
            return None
        # what reaches the kernel: unsorted rows survive only with runtime_writeable_weights (no sort) or as
        # the case's own input when FINN does not sort; measured on the case's rows
        return 0 if _rows_sorted(inp["T"]) else -1
    if eid in ("thr.tt_type", "mvau.thr_type", "vvau.thr_type"):
        return None  # FINN asserts it (generate_params); a violation is a category (iii) rejection
    if eid in ("rq.exact", "rq.no_tie"):
        if op != "Requant":
            return None
        from fractions import Fraction

        c = cfg["NumChannels"]
        sb, bb = inp["scale_bits"], inp["bias_bits"]
        worst = 1
        for i, x in enumerate(inp["x"]):
            ch = i % c
            s = _exact_frac(sb[0] if len(sb) == 1 else sb[ch])
            b = _exact_frac(bb[0] if len(bb) == 1 else bb[ch])
            v = Fraction(x) * s + b
            if eid == "rq.no_tie":
                if (v - Fraction(1, 2)).denominator == 1:
                    return -1
            else:
                import numpy as np

                xs = np.float32(x) * np.float32(_f32(sb[0] if len(sb) == 1 else sb[ch]))
                y = np.float32(xs) + np.float32(_f32(bb[0] if len(bb) == 1 else bb[ch]))
                if Fraction(float(np.float32(y))) != v:
                    worst = -1
        return 0 if worst > 0 else -1
    if eid == "pool.window_real":
        if not (op == "Pool" and cfg["op"] == "MaxPool"):
            return None
        (kh, kw), p = cfg["kernel"], cfg["pads"]
        return min(kh - 1 - p[0], kh - 1 - p[2], kw - 1 - p[1], kw - 1 - p[3])
    return None


NOPRED = ["mvau.thr_type", "vvau.thr_type", "thr.sorted", "thr.tt_type", "rq.exact", "rq.no_tie", "pool.window_real"]


def load_registry(path=REGISTRY):
    with open(path, encoding="utf-8") as f:
        return json.load(f)


def atoms(reg=None):
    """[{id, entry, scope, pred (atom) | None, text}] in registry order."""
    reg = reg or load_registry()
    out = []
    for p in reg["premises"]:
        if p.get("pred") is None:
            out.append({"id": p["id"], "entry": p["id"], "scope": p["scope"], "pred": None, "text": p["en"]})
            continue
        for k, a in enumerate(conjuncts(p["pred"])):
            out.append({"id": "%s#%d" % (p["id"], k), "entry": p["id"], "scope": p["scope"], "pred": a,
                        "text": atom_text(a)})
    return out


def applies(entry, case, derived):
    """Whether a registry entry's theorem covers the case's configuration class (scope refinement): the
    activation entries need an activation, out_range a non-BIPOLAR output, bip_out a BIPOLAR output."""
    cfg = case["cfg"]
    nd = node(derived) if derived else {}
    bip = nd.get("outputDataType", cfg.get("outputDataType")) == "BIPOLAR"
    act = cfg.get("noActivation", 0) == 0
    tail = entry.split(".", 1)[1]
    if case["op"] in ("MVAU", "VVAU"):
        if tail in ("thr_clip", "thr_type", "out_range", "bip_out") and not act:
            return False
        if tail == "out_range" and bip:
            return False
        if tail == "bip_out" and not bip:
            return False
    if case["op"] == "Thresholding" and bip:
        return False  # no theorem for BIPOLAR-output Thresholding (scope limitation of the port)
    return True


def case_atoms(case, derived, reg=None):
    """{atom id: margin or None} for the atoms in the case's scope (None: not evaluable on the case)."""
    sc = scope_of(case)
    e = env(case, derived)
    res = {}
    for a in atoms(reg):
        if sc not in a["scope"].split() or not applies(a["entry"], case, derived):
            continue
        if a["pred"] is None:
            res[a["id"]] = nopred_margin(a["entry"], case, derived)
        else:
            try:
                res[a["id"]] = margin(a["pred"], e)
            except KeyError:
                res[a["id"]] = None
    return res


if __name__ == "__main__":
    import sys

    if len(sys.argv) > 1 and sys.argv[1] == "atoms":
        for a in atoms():
            print("%-24s %-12s %s" % (a["id"], a["scope"], a["text"]))
