#!/usr/bin/env python3
"""P7 FINN C-sim harness: runs one case through FINN's own flow and C simulation.

A case (one JSON object) names an operator of the declared domain (finn_domain.json), its configuration
fields and its input tensors in canonical layout. The harness builds the node the way the project's own
test builds it, runs the FINN build-flow steps (step_minimize_bit_width_datatype_only, SpecializeLayers
to HLS, folding, step_minimize_bit_width incl. RoundAndClipThresholds), then FINN's cppsim
(PrepareCppSim / CompileCppSim / execute_onnx with the open-header fake Vitis of env.sh).

Result per case: status (ok / rejected / short / crash / timeout), the C-sim output (flat, canonical
order), FINN's own Python execution of the same final node (ablation oracle, prereg 5), the attributes
FINN derived, and timings.

Usage (WSL, after `source ~/p7finn/env.sh`):
  $PY finn_csim.py run CASES.jsonl OUT.jsonl [--workers 4] [--timeout 300]
Each worker forks per case after the imports, so a crash or hang only loses that case.
"""
import json
import os
import sys
import time
import traceback

import numpy as np

# Heavy FINN / QONNX imports happen once per worker (see _imports()).
_M = {}


def _imports():
    if _M:
        return _M
    import warnings

    warnings.filterwarnings("ignore")
    from onnx import TensorProto, helper
    from qonnx.core.datatype import DataType
    from qonnx.core.modelwrapper import ModelWrapper
    from qonnx.custom_op.registry import getCustomOp
    from qonnx.transformation.general import GiveUniqueNodeNames
    from qonnx.transformation.infer_datatypes import InferDataTypes
    from qonnx.transformation.infer_shapes import InferShapes
    from qonnx.util.basic import qonnx_make_model

    import finn.core.onnx_exec as oxe
    import finn.transformation.fpgadataflow.convert_to_hw_layers as to_hw
    from finn.transformation.fpgadataflow.compile_cppsim import CompileCppSim
    from finn.transformation.fpgadataflow.minimize_accumulator_width import MinimizeAccumulatorWidth
    from finn.transformation.fpgadataflow.minimize_weight_bit_width import MinimizeWeightBitWidth
    from finn.transformation.fpgadataflow.prepare_cppsim import PrepareCppSim
    from finn.transformation.fpgadataflow.set_exec_mode import SetExecMode
    from finn.transformation.fpgadataflow.specialize_layers import SpecializeLayers
    from finn.transformation.streamline.round_thresholds import RoundAndClipThresholds

    _M.update(locals())
    return _M


FPGAPART = "xczu3eg-sbva484-1-e"


def _dt(name):
    return _imports()["DataType"][name]


# --------------------------------------------------------------------------------------------------
# Model construction per operator (mirrors the project's own test helpers)


def _hw_node(op, inputs, **attrs):
    m = _imports()
    return m["helper"].make_node(
        op, inputs, ["outp"], domain="finn.custom_op.fpgadataflow", backend="fpgadataflow", **attrs
    )


def _wrap(node, ishape, oshape, name="p7finn"):
    m = _imports()
    h, TP = m["helper"], m["TensorProto"]
    inp = h.make_tensor_value_info("inp", TP.FLOAT, list(ishape))
    outp = h.make_tensor_value_info("outp", TP.FLOAT, list(oshape))
    graph = h.make_graph(nodes=[node], name=name, inputs=[inp], outputs=[outp])
    return m["ModelWrapper"](m["qonnx_make_model"](graph, producer_name=name))


def _nvec(cfg):
    return list(cfg.get("numInputVectors", [1]))


def build_mvau(cfg, inp):
    mw, mh = cfg["MW"], cfg["MH"]
    idt, wdt = cfg["inputDataType"], cfg["weightDataType"]
    noact = cfg["noActivation"]
    vecs = _nvec(cfg)
    if noact:
        odt = "UINT32" if (idt == "BIPOLAR" and wdt == "BIPOLAR") else "INT32"
        ins, actval = ["inp", "weights"], 0
    else:
        odt, ins, actval = cfg["outputDataType"], ["inp", "weights", "thresh"], cfg["ActVal"]
    node = _hw_node(
        "MVAU", ins, MW=mw, MH=mh, SIMD=1, PE=1, inputDataType=idt, weightDataType=wdt,
        outputDataType=odt, ActVal=actval, noActivation=noact, numInputVectors=vecs,
        mem_mode=cfg["mem_mode"], resType=cfg["resType"],
        runtime_writeable_weights=cfg["runtime_writeable_weights"], preferred_impl_style="hls",
    )
    model = _wrap(node, vecs + [mw], vecs + [mh])
    model.set_tensor_datatype("inp", _dt(idt))
    model.set_tensor_datatype("outp", _dt(odt))
    model.set_tensor_datatype("weights", _dt(wdt))
    model.set_initializer("weights", np.asarray(inp["W"], dtype=np.float32).reshape(mw, mh))
    if not noact:
        T = np.asarray(inp["T"], dtype=np.float32)
        model.set_tensor_datatype("thresh", _dt("FLOAT32"))
        model.set_initializer("thresh", T)
    x = np.asarray(inp["x"], dtype=np.float32).reshape(vecs + [mw])
    return model, {"inp": x}, {"SIMD": cfg["SIMD"], "PE": cfg["PE"]}


def build_vvau(cfg, inp):
    ch, (kh, kw), (dh, dw) = cfg["Channels"], cfg["Kernel"], cfg["Dim"]
    idt, wdt = cfg["inputDataType"], cfg["weightDataType"]
    noact = cfg["noActivation"]
    if noact:
        odt = "UINT32" if (idt == "BIPOLAR" and wdt == "BIPOLAR") else "INT32"
        ins, actval = ["inp", "weights"], 0
    else:
        odt, ins, actval = cfg["outputDataType"], ["inp", "weights", "thresh"], cfg["ActVal"]
    node = _hw_node(
        "VVAU", ins, PE=1, SIMD=1, Dim=[dh, dw], Channels=ch, Kernel=[kh, kw],
        resType=cfg["resType"], ActVal=actval, inputDataType=idt, weightDataType=wdt,
        outputDataType=odt, noActivation=noact, mem_mode=cfg["mem_mode"],
        runtime_writeable_weights=cfg["runtime_writeable_weights"], preferred_impl_style="hls",
    )
    model = _wrap(node, [1, dh, dw, kh * kw * ch], [1, dh, dw, ch])
    model.set_tensor_datatype("inp", _dt(idt))
    model.set_tensor_datatype("outp", _dt(odt))
    model.set_tensor_datatype("weights", _dt(wdt))
    model.set_initializer("weights", np.asarray(inp["W"], dtype=np.float32).reshape(ch, 1, kh, kw))
    model.set_tensor_shape("weights", (ch, 1, kh, kw))
    if not noact:
        model.set_tensor_datatype("thresh", _dt("FLOAT32"))
        model.set_initializer("thresh", np.asarray(inp["T"], dtype=np.float32))
    # canonical x: [h][w][kh*kw][ch]; FINN's VVAU input interleaves channels by PE (SWG layout),
    # laid out after folding in _finalize_inputs.
    x = np.asarray(inp["x"], dtype=np.float32).reshape(1, dh, dw, kh * kw, ch)
    return model, {"inp": x}, {"SIMD": cfg["SIMD"], "PE": cfg["PE"]}


def build_thresholding(cfg, inp):
    c = cfg["NumChannels"]
    vecs = _nvec(cfg)
    T = np.asarray(inp["T"], dtype=np.float32)
    node = _hw_node(
        "Thresholding", ["inp", "thresh"], NumChannels=c, PE=1, numSteps=int(T.shape[1]),
        inputDataType=cfg["inputDataType"], weightDataType="FLOAT32",
        outputDataType=cfg["outputDataType"], ActVal=cfg["ActVal"], numInputVectors=vecs,
        depth_trigger_bram=cfg["depth_trigger_bram"], depth_trigger_uram=cfg["depth_trigger_uram"],
        runtime_writeable_weights=cfg["runtime_writeable_weights"], preferred_impl_style="hls",
    )
    model = _wrap(node, vecs + [c], vecs + [c])
    model.set_tensor_datatype("inp", _dt(cfg["inputDataType"]))
    model.set_tensor_datatype("outp", _dt(cfg["outputDataType"]))
    model.set_tensor_datatype("thresh", _dt("FLOAT32"))
    model.set_initializer("thresh", T)
    x = np.asarray(inp["x"], dtype=np.float32).reshape(vecs + [c])
    return model, {"inp": x}, {"PE": cfg["PE"]}


def _f32(bits):
    return np.asarray(bits, dtype=np.uint32).view(np.float32)


def build_requant(cfg, inp):
    m = _imports()
    h, TP = m["helper"], m["TensorProto"]
    c = cfg["NumChannels"]
    vecs = _nvec(cfg)
    node = h.make_node(
        "Requant", ["inp", "scale", "bias"], ["outp"], domain="finn.custom_op.fpgadataflow",
        backend="fpgadataflow", NumChannels=c, PE=1, inputDataType=cfg["inputDataType"],
        outputDataType=cfg["outputDataType"], narrow=cfg["narrow"], numInputVectors=vecs,
        mem_mode=cfg["mem_mode"], preferred_impl_style="hls",
    )
    model = _wrap(node, vecs + [c], vecs + [c])
    model.set_tensor_datatype("inp", _dt(cfg["inputDataType"]))
    model.set_tensor_datatype("outp", _dt(cfg["outputDataType"]))
    model.set_initializer("scale", _f32(inp["scale_bits"]))
    model.set_initializer("bias", _f32(inp["bias_bits"]))
    x = np.asarray(inp["x"], dtype=np.float32).reshape(vecs + [c])
    return model, {"inp": x}, {"PE": cfg["PE"]}


def build_eltwise(cfg, inp):
    m = _imports()
    h, TP = m["helper"], m["TensorProto"]
    ls, rs = list(cfg["lhs_shape"]), list(cfg["rhs_shape"])
    os_ = list(np.broadcast_shapes(tuple(ls), tuple(rs)))
    node = h.make_node(cfg["op"], ["in_x", "in_y"], ["out"])
    graph = h.make_graph(
        [node],
        inputs=[h.make_tensor_value_info("in_x", TP.FLOAT, ls), h.make_tensor_value_info("in_y", TP.FLOAT, rs)],
        outputs=[h.make_tensor_value_info("out", TP.FLOAT, os_)],
        name="elementwise-binary",
    )
    model = m["ModelWrapper"](m["qonnx_make_model"](graph, producer_name="elementwise-binary"))
    model.set_tensor_datatype("in_x", _dt(cfg["lhs_dtype"]))
    model.set_tensor_datatype("in_y", _dt(cfg["rhs_dtype"]))
    model.set_tensor_datatype("out", _dt("FLOAT32"))
    ctx = {
        "in_x": np.asarray(inp["lhs"], dtype=np.float32).reshape(ls),
        "in_y": np.asarray(inp["rhs"], dtype=np.float32).reshape(rs),
    }
    if cfg["initializers"] == "lhs":
        model.set_initializer("in_x", ctx["in_x"])
    elif cfg["initializers"] == "rhs":
        model.set_initializer("in_y", ctx["in_y"])
    model = model.transform(m["InferDataTypes"]())
    model = model.transform(m["InferShapes"]())
    model = model.transform(m["to_hw"].InferElementwiseBinaryOperation())
    feed = {k: v for k, v in ctx.items() if model.get_initializer(k) is None}
    return model, feed, {"PE": cfg["PE"], "mem_mode": cfg["mem_mode"]}


def pool_out_dims(cfg):
    """ONNX output spatial dims (floor, or ceil with ceil_mode) of the source pool node."""
    h, w = cfg["IFMDim"]
    if cfg["op"] == "MaxPool":
        (kh, kw), (sh, sw), p = cfg["kernel"], cfg["stride"], cfg["pads"]
        cm = cfg.get("ceil_mode", 0)

        def od(i, k, s, a, b):
            n = i + a + b - k
            if n < 0:
                return 0
            return (-(-n // s) if cm else n // s) + 1

        return od(h, kh, sh, p[0], p[2]), od(w, kw, sw, p[1], p[3])
    k, s = cfg["kernel"], cfg["stride"]
    return ((h - k) // s + 1 if h >= k else 0), ((w - k) // s + 1 if w >= k else 0)


def build_pool(cfg, inp):
    m = _imports()
    h, TP = m["helper"], m["TensorProto"]
    ch, (ih, iw) = cfg["Channels"], cfg["IFMDim"]
    idt = cfg["inputDataType"]
    oh, ow = pool_out_dims(cfg)
    ishape, oshape = [1, ch, ih, iw], [1, ch, oh, ow]
    if cfg["op"] == "MaxPool":
        node = h.make_node(
            "MaxPool", ["inp"], ["outp"], kernel_shape=list(cfg["kernel"]), pads=list(cfg["pads"]),
            strides=list(cfg["stride"]), ceil_mode=cfg["ceil_mode"],
        )
        odt = idt
    else:
        d = _dt(idt)
        odt = ("INT%d" if d.signed() else "UINT%d") % cfg["obits"]
        if odt == "UINT1":
            odt = "BINARY"
        node = h.make_node(
            "QuantAvgPool2d", ["inp"], ["outp"], domain="qonnx.custom_op.general",
            stride=cfg["stride"], kernel=cfg["kernel"], ibits=d.bitwidth(), obits=cfg["obits"],
            signed=1 if d.signed() else 0, data_layout="NCHW",
        )
    model = _wrap(node, ishape, oshape, "pool")
    model.set_tensor_datatype("inp", _dt(idt))
    model.set_tensor_datatype("outp", _dt(odt))
    model = model.transform(m["InferShapes"]())
    # canonical x is [h][w][c]; the source model is NCHW
    x = np.asarray(inp["x"], dtype=np.float32).reshape(1, ih, iw, ch).transpose(0, 3, 1, 2).copy()
    model = model.transform(m["to_hw"].InferPool())
    return model, {"inp": x}, {"PE": cfg["PE"], "Eager": cfg["Eager"]}


def build_globalaccpool(cfg, inp):
    c = cfg["NumChannels"]
    vecs = _nvec(cfg)
    node = _hw_node(
        "GlobalAccPool", ["inp"], NumChannels=c, PE=1, inputDataType=cfg["inputDataType"],
        numInputVectors=vecs, preferred_impl_style="hls",
    )
    model = _wrap(node, vecs + [c], [1, 1, 1, c])
    model.set_tensor_datatype("inp", _dt(cfg["inputDataType"]))
    x = np.asarray(inp["x"], dtype=np.float32).reshape(vecs + [c])
    return model, {"inp": x}, {"PE": cfg["PE"]}


BUILD = {
    "MVAU": build_mvau, "VVAU": build_vvau, "Thresholding": build_thresholding,
    "Requant": build_requant, "ElementwiseBinary": build_eltwise, "Pool": build_pool,
    "GlobalAccPool": build_globalaccpool,
}

# FINN HW op (pre-specialization) and its Python execute_node class, for the ablation oracle
HWCLASS = {
    "MVAU": ("finn.custom_op.fpgadataflow.matrixvectoractivation", "MVAU"),
    "VVAU": ("finn.custom_op.fpgadataflow.vectorvectoractivation", "VVAU"),
    "Thresholding": ("finn.custom_op.fpgadataflow.thresholding", "Thresholding"),
    "Requant": ("finn.custom_op.fpgadataflow.requant", "Requant"),
    "Pool": ("finn.custom_op.fpgadataflow.pool", "Pool"),
    "GlobalAccPool": ("finn.custom_op.fpgadataflow.globalaccpool", "GlobalAccPool"),
}


# --------------------------------------------------------------------------------------------------
# FINN flow


def _hw_nodes(model):
    return [n for n in model.graph.node if n.domain.startswith("finn.custom_op.fpgadataflow")]


def _finalize_inputs(op, model, feed):
    """VVAU only: lay the canonical input out as the SWG stream FINN expects (interleaved by PE)."""
    if op != "VVAU":
        return feed
    m = _imports()
    inst = m["getCustomOp"](_hw_nodes(model)[0])
    ch, pe = inst.get_nodeattr("Channels"), inst.get_nodeattr("PE")
    x = feed["inp"]
    _, dh, dw, kk, _ = x.shape
    if ch % pe != 0:  # FINN rejects this folding later; keep the unfolded layout
        return {"inp": x.reshape(1, dh, dw, kk * ch)}
    x = x.reshape(1, dh, dw, kk, ch // pe, pe).transpose(0, 1, 2, 4, 3, 5).reshape(1, dh, dw, kk * ch)
    return {"inp": x}


def run_flow(case, workdir):
    m = _imports()
    op, cfg, inp = case["op"], case["cfg"], case["inputs"]
    minimize = cfg.get("minimize", 1)
    t0 = time.time()
    model, feed, fold = BUILD[op](cfg, inp)
    model = model.transform(m["InferShapes"]())
    model = model.transform(m["InferDataTypes"]())
    model = model.transform(m["GiveUniqueNodeNames"]())
    # step_minimize_bit_width_datatype_only (always runs)
    model = model.transform(m["MinimizeWeightBitWidth"](datatype_only=True))
    model = model.transform(m["MinimizeAccumulatorWidth"](datatype_only=True))
    model = model.transform(m["InferDataTypes"]())
    # step_specialize_layers (HLS)
    for n in _hw_nodes(model):
        m["getCustomOp"](n).set_nodeattr("preferred_impl_style", "hls")
    model = model.transform(m["SpecializeLayers"](FPGAPART))
    model = model.transform(m["GiveUniqueNodeNames"]())
    # step_apply_folding_config
    for n in _hw_nodes(model):
        inst = m["getCustomOp"](n)
        for k, v in fold.items():
            inst.set_nodeattr(k, v)
    # step_minimize_bit_width
    if minimize:
        model = model.transform(m["MinimizeWeightBitWidth"]())
        model = model.transform(m["MinimizeAccumulatorWidth"]())
        model = model.transform(m["InferDataTypes"]())
    model = model.transform(m["RoundAndClipThresholds"]())
    model = model.transform(m["InferDataTypes"]())
    if minimize:
        model = model.transform(m["MinimizeWeightBitWidth"]())
        model = model.transform(m["InferDataTypes"]())
    feed = _finalize_inputs(op, model, feed)
    derived = derived_attrs(model)
    t_flow = time.time() - t0
    # FINN's own Python execution of the final node (ablation oracle)
    py = None
    try:
        py = python_exec(op, model, feed)
    except Exception as e:  # recorded, the C-sim still runs
        py = {"error": "%s: %s" % (type(e).__name__, str(e)[:300])}
    # cppsim
    model = model.transform(m["SetExecMode"]("cppsim"))
    model = model.transform(m["PrepareCppSim"]())
    t1 = time.time()
    model = model.transform(m["CompileCppSim"]())
    t_comp = time.time() - t1
    t2 = time.time()
    out = m["oxe"].execute_onnx(model, dict(feed))[model.graph.output[0].name]
    t_run = time.time() - t2
    return {
        "csim": canon_out(op, out), "python": py, "derived": derived,
        "t_flow": round(t_flow, 3), "t_compile": round(t_comp, 3), "t_run": round(t_run, 3),
    }


def canon_out(op, out):
    out = np.asarray(out)
    if op == "Pool":  # model output NCHW -> canonical [oh][ow][c]
        out = out.transpose(0, 2, 3, 1)
    return [int(v) if float(v).is_integer() else float(v) for v in out.flatten().tolist()]


def derived_attrs(model):
    m = _imports()
    res = {}
    for n in _hw_nodes(model):
        inst = m["getCustomOp"](n)
        a = {}
        for k in inst.get_nodeattr_types().keys():
            if k.startswith(("code_gen", "executable", "ip", "rtlsim", "res_", "cycles", "exec_mode",
                             "inFIFO", "outFIFO", "partition", "device", "slr", "mem_port", "backend")):
                continue
            try:
                v = inst.get_nodeattr(k)
            except Exception:
                continue
            if isinstance(v, (int, float, str)) or (isinstance(v, list) and len(v) <= 16):
                a[k] = v
        for i, t in enumerate(n.input):
            a["tensor_dt_in%d" % i] = model.get_tensor_datatype(t).name
        a["tensor_dt_out"] = model.get_tensor_datatype(n.output[0]).name
        res[n.op_type] = a
    return res


def python_exec(op, model, feed):
    """FINN's own Python execution (execute_node of the HW op class) on the final node."""
    import importlib

    m = _imports()
    if op == "ElementwiseBinary":
        node = _hw_nodes(model)[0]
        from finn.custom_op.fpgadataflow.elementwise_binary import ElementwiseBinaryOperation as cls
    else:
        mod, name = HWCLASS[op]
        cls = getattr(importlib.import_module(mod), name)
        node = _hw_nodes(model)[0]
    inst = m["getCustomOp"](node)
    if op == "Pool":
        # Transpose + Pool + Transpose: transposes in numpy, Pool via its python execute_node
        ctx = dict(feed)
        for nd in model.graph.node:
            if nd.op_type == "Transpose":
                perm = [a.ints for a in nd.attribute if a.name == "perm"][0]
                ctx[nd.output[0]] = np.transpose(ctx[nd.input[0]], list(perm))
            else:
                ctx[nd.output[0]] = np.zeros(model.get_tensor_shape(nd.output[0]), dtype=np.float32)
                cls.execute_node(inst, ctx, model.graph)
        return canon_out(op, ctx[model.graph.output[0].name])
    ctx = dict(feed)
    for t in node.input:
        if t not in ctx:
            ctx[t] = model.get_initializer(t)
    ctx[node.output[0]] = np.zeros(model.get_tensor_shape(node.output[0]), dtype=np.float32)

    class G:  # Requant.execute_node reads graph.model for its initializers
        pass

    g = model.graph
    if op == "Requant":
        g = G()
        g.model = model
        g.node = model.graph.node
        g.initializer = model.graph.initializer
    cls.execute_node(inst, ctx, g)
    return canon_out(op, ctx[node.output[0]])


# --------------------------------------------------------------------------------------------------
# Case execution with fork isolation


def classify_exception(e):
    """FINN rejecting a configuration (assert / ValueError / Exception raised by FINN code, or a C++ compile
    error) is 'rejected'; a short C-sim output (missing results: the free-running kernel stalled) is 'short'."""
    msg = "%s: %s" % (type(e).__name__, str(e))
    if "did not produce expected output shape" in msg or "cannot reshape array" in msg:
        return "short", msg
    return "rejected", msg


def run_case_child(case, out_path, build_dir):
    os.environ["FINN_BUILD_DIR"] = build_dir
    os.makedirs(build_dir, exist_ok=True)
    t0 = time.time()
    try:
        r = run_flow(case, build_dir)
        r["status"] = "ok"
    except BaseException as e:
        st, msg = classify_exception(e)
        r = {"status": st, "msg": msg[-2000:], "trace": traceback.format_exc()[-3000:]}
    r["t_total"] = round(time.time() - t0, 3)
    with open(out_path, "w") as f:
        json.dump(r, f)
    os._exit(0)


def run_case(case, tmpdir, timeout):
    """Run one case in a forked child; returns the result dict (status crash / timeout on abnormal ends)."""
    import shutil
    import signal

    cid = str(case.get("id", "case"))
    out_path = os.path.join(tmpdir, "res_%s_%d.json" % (cid.replace("/", "_"), os.getpid()))
    build_dir = os.path.join(tmpdir, "build_%s_%d" % (cid.replace("/", "_"), os.getpid()))
    t0 = time.time()
    pid = os.fork()
    if pid == 0:
        os.setsid()
        run_case_child(case, out_path, build_dir)
    status = None
    while True:
        done, st = os.waitpid(pid, os.WNOHANG)
        if done:
            status = st
            break
        if time.time() - t0 > timeout:
            try:
                os.killpg(pid, signal.SIGKILL)
            except Exception:
                pass
            os.waitpid(pid, 0)
            status = "timeout"
            break
        time.sleep(0.05)
    if status == "timeout":
        r = {"status": "timeout", "t_total": round(time.time() - t0, 3)}
    elif os.path.exists(out_path):
        with open(out_path) as f:
            r = json.load(f)
        os.remove(out_path)
    else:
        r = {"status": "crash", "msg": "child exit status %s" % status, "t_total": round(time.time() - t0, 3)}
    if not case.get("keep_build"):
        shutil.rmtree(build_dir, ignore_errors=True)
    r["id"] = case.get("id")
    return r


def worker(args):
    cases, out_file, tmpdir, timeout = args
    _imports()
    with open(out_file, "a") as f:
        for c in cases:
            r = run_case(c, tmpdir, timeout)
            f.write(json.dumps(r) + "\n")
            f.flush()


def main(argv):
    import argparse
    import multiprocessing as mp

    ap = argparse.ArgumentParser()
    ap.add_argument("cmd", choices=["run"])
    ap.add_argument("cases")
    ap.add_argument("out")
    ap.add_argument("--workers", type=int, default=1)
    ap.add_argument("--timeout", type=float, default=300.0)
    ap.add_argument("--tmp", default=os.path.join(os.environ.get("FINN_BUILD_DIR", "/tmp"), "p7cases"))
    a = ap.parse_args(argv)
    os.makedirs(a.tmp, exist_ok=True)
    with open(a.cases) as f:
        cases = [json.loads(l) for l in f if l.strip()]
    if a.workers <= 1:
        worker((cases, a.out, a.tmp, a.timeout))
        return 0
    parts = [cases[i:: a.workers] for i in range(a.workers)]
    outs = ["%s.w%d" % (a.out, i) for i in range(a.workers)]
    ctx = mp.get_context("fork")
    procs = [ctx.Process(target=worker, args=((p, o, a.tmp, a.timeout),)) for p, o in zip(parts, outs)]
    for p in procs:
        p.start()
    for p in procs:
        p.join()
    with open(a.out, "a") as f:
        for o in outs:
            if os.path.exists(o):
                f.write(open(o).read())
                os.remove(o)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
