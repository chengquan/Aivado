#!/usr/bin/env python3
"""P7 FINN porting validation (prereg 4.1): at most 50 deterministic cases, built only from the project's own
test configurations and example-input generators.

Per operator, the cppsim parametrization grid of the project's own test (integer / HLS / in-scope entries only,
the test's own skip rules applied) is enumerated in the test's parameter order; QUOTA[op] entries are drawn with
random.Random("FINN-portval-" + op).sample and kept in grid order. Inputs come from the test's own generators (gen_finn_dt_tensor, the
threshold recipes, generate_edge_*), seeded with numpy seed 7000 + case number. Requant scale / bias are what
the project's own test model (brevitas QuantReLU / QuantIdentity -> ConvertQONNXtoFINN ->
AbsorbScalarBiasIntoMultiThreshold -> InferRequantLayer) derives.

minimize: the build-flow default (1) for even case numbers, 0 (what the unit tests do) for odd ones.

Usage (WSL, after `source ~/p7finn/env.sh`): $PY finn_portval.py OUT.jsonl
"""
import importlib.util
import itertools
import json
import os
import random
import sys

import numpy as np
from qonnx.core.datatype import DataType
from qonnx.util.basic import gen_finn_dt_tensor

TESTS = os.path.join(os.environ.get("FINN_ROOT", ""), "tests", "fpgadataflow")
QUOTA = {"MVAU": 10, "VVAU": 8, "Thresholding": 8, "Requant": 6, "ElementwiseBinary": 6, "GlobalAccPool": 4,
         "Pool": 8}


def pick(grid, quota, op):
    """QUOTA[op] grid entries drawn by random.Random("FINN-portval-" + op), kept in grid order."""
    n = len(grid)
    if n <= quota:
        return list(grid)
    return [grid[i] for i in sorted(random.Random("FINN-portval-" + op).sample(range(n), quota))]


def ints(a):
    return [int(v) for v in np.asarray(a).flatten().tolist()]


def dot_range(idt, wdt, n):
    """test_fpgadataflow_mvau: calculate_signed_dot_prod_range; vvau: _calculate_dot_prod_range (same values)."""
    vals = [idt.min() * wdt.min(), idt.min() * wdt.max(), idt.max() * wdt.min(), idt.max() * wdt.max()]
    return n * min(vals), n * max(vals)


# ------------------------------------------------------------------------------------------------ MVAU
def mvau_grid():
    g = []
    for mem_mode, act, wdt, idt, nf, sf, mw, mh in itertools.product(
        ["internal_embedded", "internal_decoupled", "external"], [None, "BIPOLAR", "INT4"],
        ["BIPOLAR", "INT4"], ["BIPOLAR", "INT4"], [-1, 2, 1], [-1, 2, 1], [16], [16]):
        g.append(dict(mem_mode=mem_mode, act=act, wdt=wdt, idt=idt, nf=nf, sf=sf, mw=mw, mh=mh))
    return g


def mvau_case(p):
    mw, mh = p["mw"], p["mh"]
    nf = mh if p["nf"] == -1 else p["nf"]
    sf = mw if p["sf"] == -1 else p["sf"]
    pe, simd = mh // nf, mw // sf
    idt, wdt = DataType[p["idt"]], DataType[p["wdt"]]
    W = gen_finn_dt_tensor(wdt, (mw, mh))
    x = gen_finn_dt_tensor(idt, (1, mw))
    cfg = dict(MW=mw, MH=mh, SIMD=simd, PE=pe, inputDataType=p["idt"], weightDataType=p["wdt"],
               mem_mode=p["mem_mode"], resType="auto", runtime_writeable_weights=0, numInputVectors=[1])
    inp = {"x": ints(x), "W": ints(W)}
    if p["act"] is None:
        cfg.update(noActivation=1)
    else:
        act = DataType[p["act"]]
        lo, hi = dot_range(idt, wdt, mw)
        n_steps = act.get_num_possible_values() - 1
        T = np.random.randint(lo, hi - 1, (mh, n_steps)).astype(np.float32)
        T = np.sort(T, axis=1)
        if p["wdt"] == "BIPOLAR" and p["idt"] == "BIPOLAR":
            T = np.ceil((T + mw) / 2)
        cfg.update(noActivation=0, outputDataType=p["act"], ActVal=0 if p["act"] == "BIPOLAR" else int(act.min()))
        inp["T"] = [ints(r) for r in T]
    return cfg, inp


# ------------------------------------------------------------------------------------------------ VVAU
def vvau_grid():
    g = []
    for idt, wdt, act, pe, simd, dh, dw, kh, kw, ch, mem_mode in itertools.product(
        ["BIPOLAR", "UINT4"], ["BIPOLAR", "UINT4"], ["BIPOLAR", "UINT4", None], [1, 3, 6], [1, 3, 9], [10],
        [10, 1], [3], [3, 1], [3, 6], ["internal_embedded", "internal_decoupled"]):
        if dw == 1 and kw != 1:
            continue
        if ch % pe != 0 or (kh * kw) % simd != 0:
            continue
        g.append(dict(idt=idt, wdt=wdt, act=act, pe=pe, simd=simd, dh=dh, dw=dw, kh=kh, kw=kw, ch=ch,
                      mem_mode=mem_mode))
    return g


def vvau_case(p):
    ch, kh, kw, dh, dw = p["ch"], p["kh"], p["kw"], p["dh"], p["dw"]
    idt, wdt = DataType[p["idt"]], DataType[p["wdt"]]
    W = gen_finn_dt_tensor(wdt, (ch, 1, kh, kw))
    x = gen_finn_dt_tensor(idt, (1, dh, dw, kh * kw * ch))  # canonical [h][w][kk][ch]
    cfg = dict(Channels=ch, Kernel=[kh, kw], Dim=[dh, dw], SIMD=p["simd"], PE=p["pe"], inputDataType=p["idt"],
               weightDataType=p["wdt"], mem_mode=p["mem_mode"], resType="auto", runtime_writeable_weights=0)
    inp = {"x": ints(x), "W": ints(W.reshape(ch, kh * kw))}
    if p["act"] is None:
        cfg.update(noActivation=1)
    else:
        act = DataType[p["act"]]
        lo, hi = dot_range(idt, wdt, kh * kw)
        n_steps = act.get_num_possible_values() - 1
        T = np.sort(np.random.randint(lo, hi - 1, (ch, n_steps)).astype(np.float32), axis=1)
        if p["wdt"] == "BIPOLAR" and p["idt"] == "BIPOLAR":
            T = np.ceil((T + kh * kw) / 2)
        cfg.update(noActivation=0, outputDataType=p["act"], ActVal=0 if p["act"] == "BIPOLAR" else int(act.min()))
        inp["T"] = [ints(r) for r in T]
    return cfg, inp


# ------------------------------------------------------------------------------------------------ Thresholding
def thr_grid():
    g = []
    for nch, vecs, act, (idt, tdt), fold, narrow, per_tensor, round_thresh in itertools.product(
        [6, 16], [[1], [1, 2, 2]], ["UINT4", "INT4", "BIPOLAR"],
        [("INT8", "INT25"), ("UINT5", "UINT8"), ("INT8", "INT7")], [-1, 1, 2], [True, False], [True, False],
        [True, False]):
        if narrow and act == "BIPOLAR":
            continue
        f = nch if fold == -1 else fold
        if nch % (nch // f) != 0:
            continue
        g.append(dict(nch=nch, vecs=vecs, act=act, idt=idt, tdt=tdt, fold=f, narrow=narrow, per_tensor=per_tensor))
    return g


def thr_case(p):
    act, idt, tdt = DataType[p["act"]], DataType[p["idt"]], DataType[p["tdt"]]
    nch = p["nch"]
    num_steps = act.get_num_possible_values() - 1
    if p["act"] == "BIPOLAR":
        bias = 0
    else:
        bias = int(act.min()) + (1 if (p["narrow"] and act.signed()) else 0)
    # generate_edge_threshold_values + sort_thresholds_increasing
    rows, steps = (1 if p["per_tensor"] else nch), num_steps - (1 if p["narrow"] else 0)
    T = gen_finn_dt_tensor(tdt, (rows, steps))
    if steps >= 2:
        T[:, 0] = tdt.min()
        T[:, -1] = tdt.max()
    T = np.sort(T, axis=1)
    # generate_edge_input_tensor
    shape = tuple(p["vecs"] + [nch])
    v = gen_finn_dt_tensor(idt, shape).flatten()
    ne = max(1, min(len(v) // 4, 10))
    v[:ne] = idt.min()
    v[ne:2 * ne] = idt.max()
    np.random.shuffle(v)
    cfg = dict(NumChannels=nch, PE=nch // p["fold"], inputDataType=p["idt"], outputDataType=p["act"], ActVal=bias,
               depth_trigger_bram=512, depth_trigger_uram=0, runtime_writeable_weights=0, numInputVectors=p["vecs"])
    return cfg, {"x": ints(v), "T": [ints(r) for r in T]}


# ------------------------------------------------------------------------------------------------ Requant
def rq_grid():
    g = []
    # test_requant_hls; abits 16 (scale 2^16 - 1 > cap 2^12) and FLOAT32 inputs are outside the declared domain
    for abits, ishape, per_channel, input_dtype, pe, signed_out in itertools.product(
        [8, 16], [(1, 16), (1, 32, 1, 1)], [False, True], ["FLOAT32", "INT8"], [1, 16], [False, True]):
        if abits != 8 or input_dtype != "INT8" or ishape[1] % pe != 0:
            continue
        g.append(dict(abits=abits, ishape=ishape, per_channel=per_channel, input_dtype=input_dtype, pe=pe,
                      signed_out=signed_out))
    return g


_RQ = {}


def rq_test_module():
    if "m" not in _RQ:
        spec = importlib.util.spec_from_file_location("p7_test_requant", os.path.join(TESTS, "test_fpgadataflow_requant.py"))
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        _RQ["m"] = mod
    return _RQ["m"]


def rq_case(p):
    t = rq_test_module()
    from qonnx.custom_op.registry import getCustomOp
    from qonnx.transformation.infer_datatypes import InferDataTypes
    from qonnx.transformation.infer_shapes import InferShapes

    mk = t.create_signed_requant_model if p["signed_out"] else t.create_requant_model
    model = mk(p["abits"], 1.0, p["ishape"], p["per_channel"])
    model.set_tensor_datatype(model.graph.input[0].name, DataType[p["input_dtype"]])
    model = model.transform(InferDataTypes())
    inp = gen_finn_dt_tensor(DataType[p["input_dtype"]], p["ishape"])
    model = model.transform(t.AbsorbScalarBiasIntoMultiThreshold())
    model = model.transform(t.InferRequantLayer())
    model = model.transform(InferShapes())
    model = model.transform(InferDataTypes())
    nodes = model.get_nodes_by_op_type("Requant")
    assert len(nodes) == 1, [n.op_type for n in model.graph.node]
    n = nodes[0]
    inst = getCustomOp(n)
    sc = np.asarray(model.get_initializer(n.input[1]), dtype=np.float32).flatten()
    bi = np.asarray(model.get_initializer(n.input[2]), dtype=np.float32).flatten()
    c = inst.get_nodeattr("NumChannels")
    # canonical x: channels last (the Requant node's own input layout)
    x = np.asarray(inp, dtype=np.float32)
    if x.ndim == 4:
        x = x.transpose(0, 2, 3, 1)
    vecs = list(model.get_tensor_shape(n.input[0]))[:-1]
    cfg = dict(NumChannels=c, PE=p["pe"], inputDataType=inst.get_nodeattr("inputDataType"),
               outputDataType=inst.get_nodeattr("outputDataType"), narrow=inst.get_nodeattr("narrow"),
               mem_mode="internal_embedded", numInputVectors=vecs)
    return cfg, {"x": ints(x), "scale_bits": ints(sc.view(np.uint32)), "bias_bits": ints(bi.view(np.uint32))}


# ------------------------------------------------------------------------------------------------ Elementwise
def elt_grid():
    g = []
    for op, lhs_shape, init, pe in itertools.product(
        ["Add", "Sub", "Mul"], [[3, 1, 7, 1], [1]], ["none", "lhs", "rhs"], [1, 2, 4]):
        g.append(dict(op=op, lhs_shape=lhs_shape, rhs_shape=[3, 32, 1, 16], init=init, pe=pe))
    return g


def elt_case(p):
    lhs = gen_finn_dt_tensor(DataType["INT8"], p["lhs_shape"])
    rhs = gen_finn_dt_tensor(DataType["INT8"], p["rhs_shape"])
    cfg = dict(op=p["op"], lhs_shape=p["lhs_shape"], rhs_shape=p["rhs_shape"], lhs_dtype="INT8", rhs_dtype="INT8",
               initializers=p["init"], PE=p["pe"], mem_mode="internal_embedded")
    return cfg, {"lhs": ints(lhs), "rhs": ints(rhs)}


# ------------------------------------------------------------------------------------------------ GlobalAccPool
def gap_grid():
    g = []
    for idt, ch, fold, imdim in itertools.product(["UINT4", "UINT16", "INT8"], [64], [-1, 2, 1], [7, (5, 9)]):
        f = ch if fold == -1 else fold
        g.append(dict(idt=idt, ch=ch, pe=ch // f, imdim=imdim))
    return g


def gap_case(p):
    h, w = (p["imdim"], p["imdim"]) if isinstance(p["imdim"], int) else p["imdim"]
    x = gen_finn_dt_tensor(DataType[p["idt"]], (1, h, w, p["ch"]))
    cfg = dict(NumChannels=p["ch"], PE=p["pe"], inputDataType=p["idt"], numInputVectors=[1, h, w])
    return cfg, {"x": ints(x)}


# ------------------------------------------------------------------------------------------------ Pool
def pool_grid():
    g = []
    for idt, odt, (k, s, pad, dim), ch, pe, op in itertools.product(
        ["UINT4", "INT4", "INT8"], ["UINT4", "INT4"], [(7, 7, 0, 7), (3, 2, 1, 5)], [1, 4], [1, 2, 4],
        ["QuantAvgPool2d", "MaxPool", "MaxPool1D"]):
        if ch % pe != 0:
            continue
        if op.startswith("MaxPool") and idt != odt:
            continue
        if op == "QuantAvgPool2d" and (pad != 0 or DataType[idt].signed() != DataType[odt].signed()):
            continue
        g.append(dict(idt=idt, odt=odt, k=k, s=s, pad=pad, dim=dim, ch=ch, pe=pe, op=op, ceil=0))
    # test_convert_to_hw_maxpool_ceil_mode
    for k, s, pad, dim in [(2, 2, 0, 8), (2, 2, 1, 9), (2, 2, 0, 7)]:
        g.append(dict(idt="UINT4", odt="UINT4", k=k, s=s, pad=pad, dim=dim, ch=4, pe=2, op="MaxPool", ceil=1))
    return g


def pool_case(p):
    k, s, pad, dim, ch = p["k"], p["s"], p["pad"], p["dim"], p["ch"]
    if p["op"] == "MaxPool1D":
        ih, iw, kern, strd, pads = 1, dim, [1, k], [1, s], [0, pad, 0, pad]
    else:
        ih, iw, kern, strd, pads = dim, dim, [k, k], [s, s], [pad] * 4
    x = gen_finn_dt_tensor(DataType[p["idt"]], (1, ch, ih, iw))  # the test's NCHW tensor
    xc = np.asarray(x).transpose(0, 2, 3, 1)  # canonical [h][w][c]
    cfg = dict(Channels=ch, IFMDim=[ih, iw], inputDataType=p["idt"], PE=p["pe"], Eager=0)
    if p["op"] == "QuantAvgPool2d":
        cfg.update(op="QuantAvgPool2d", kernel=k, stride=s, obits=DataType[p["odt"]].bitwidth())
    else:
        cfg.update(op="MaxPool", kernel=kern, stride=strd, pads=pads, ceil_mode=p["ceil"])
    return cfg, {"x": ints(xc)}


OPS = [("MVAU", mvau_grid, mvau_case), ("VVAU", vvau_grid, vvau_case), ("Thresholding", thr_grid, thr_case),
       ("Requant", rq_grid, rq_case), ("ElementwiseBinary", elt_grid, elt_case),
       ("GlobalAccPool", gap_grid, gap_case), ("Pool", pool_grid, pool_case)]


def main(argv):
    out = argv[0]
    cases = []
    for op, grid, mk in OPS:
        g = grid()
        for p in pick(g, QUOTA[op], op):
            n = len(cases)
            np.random.seed(7000 + n)
            cfg, inp = mk(p)
            if op in ("MVAU", "VVAU", "Thresholding", "ElementwiseBinary"):
                cfg["minimize"] = 1 if n % 2 == 0 else 0
            cases.append({"id": "pv%02d_%s" % (n, op), "op": op, "cfg": cfg, "inputs": inp,
                          "source": {"grid_size": len(g), "params": {k: (list(v) if isinstance(v, tuple) else v)
                                                                      for k, v in p.items()}}})
    assert len(cases) <= 50
    with open(out, "w") as f:
        for c in cases:
            f.write(json.dumps(c) + "\n")
    print("%d cases -> %s" % (len(cases), out))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
