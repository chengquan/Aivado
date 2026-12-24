#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""hls4ml_csim.py —— 在装了 hls4ml 1.3.1(+ PyTorch、g++)的环境里,用 hls4ml 自己的 C-sim(`ModelGraph.compile()` +
`predict()`,g++ 编 nnet_utils,不需要 Vivado)复现登记表查出来的东西,并把 hls4ml_dense.py 的转写和真的 hls4ml 逐项比对。

    python3 formal/secondgen/hls4ml_csim.py [--out formal/secondgen/csim_results.json] [--work ~/sg_csim]

每个 C-sim 在单独的子进程里跑(C 的 assert 失败会 abort 整个进程)。只读公开的 pip 包,不上传任何东西。
"""
import json
import os
import subprocess
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)


def one(spec):
    """子进程:按 spec 建一个只有一层 Linear 的 PyTorch 模型,转成 hls4ml(Vivado 后端、io_parallel),C-sim。"""
    import numpy as np
    import torch
    import hls4ml
    from hls4ml.backends.fpga.fpga_backend import FPGABackend
    if spec.get("bypass_rf_check"):
        # 去掉 hls4ml 的 Python RF 检查(模拟「只剩 C assert 这一道关」),生成代码的其余部分(选核等)照旧
        FPGABackend._validate_reuse_factor = lambda self, a, b, r: True
    n_in, n_out = spec["n_in"], spec["n_out"]

    class M(torch.nn.Module):
        def __init__(s):
            super().__init__()
            s.fc = torch.nn.Linear(n_in, n_out)

        def forward(s, x):
            return s.fc(x)
    m = M()
    with torch.no_grad():
        m.fc.weight[:] = torch.tensor(spec["W"], dtype=torch.float64).reshape(n_out, n_in)
        m.fc.bias[:] = torch.tensor(spec["b"], dtype=torch.float64)
    gran = spec.get("granularity", "name")
    cfg = hls4ml.utils.config_from_pytorch_model(m, input_shape=(n_in,), granularity=gran, backend="Vivado")
    if gran == "name":
        if "x_type" in spec:
            cfg["LayerName"]["x"]["Precision"]["result"] = spec["x_type"]
        p = cfg["LayerName"]["fc"]["Precision"]
        for k in ("weight", "bias", "accum", "result"):
            if k + "_type" in spec:
                p[k] = spec[k + "_type"]
        if "rf" in spec:
            cfg["LayerName"]["fc"]["ReuseFactor"] = spec["rf"]
        if spec.get("strategy"):
            cfg["LayerName"]["fc"]["Strategy"] = spec["strategy"]
    if spec.get("strategy"):
        cfg["Model"]["Strategy"] = spec["strategy"]
    hm = hls4ml.converters.convert_from_pytorch_model(m, hls_config=cfg, output_dir=spec["dir"], backend="Vivado",
                                                       io_type="io_parallel")
    hm.compile()
    L = [l for l in hm.get_layers() if l.class_name == "Dense"][0]
    types = {k: str(v.precision) for k, v in L.types.items()}
    xin = [l for l in hm.get_layers() if l.class_name == "Input"][0]
    types["input"] = str(xin.get_output_variable().type.precision)
    import re
    ph = open(os.path.join(spec["dir"], "firmware", "parameters.h")).read()
    used_rf = [int(v) for v in re.findall(r"reuse_factor = (\d+);", ph)]
    kern = re.findall(r"using kernel = (\S+)<", ph)
    x = np.array([spec["x"]], dtype=np.float64)
    y = np.ravel(hm.predict(x)).tolist()
    exact = (np.array(spec["W"], dtype=np.float64).reshape(n_out, n_in) @ x[0] + np.array(spec["b"])).tolist()
    return {"types": types, "rf_used": used_rf, "kernel": kern, "csim": y, "exact": exact,
            "match": all(abs(a - b) < 1e-9 for a, b in zip(y, exact))}


def run_sub(spec, work):
    spec = dict(spec, dir=os.path.join(work, spec["name"]))
    r = subprocess.run([sys.executable, os.path.abspath(__file__), "--one", json.dumps(spec)], capture_output=True,
                       text=True)
    tail = [l for l in r.stdout.splitlines() if l.startswith("RESULT ")]
    if r.returncode != 0 or not tail:
        err = [l for l in (r.stderr + r.stdout).splitlines() if "Assertion" in l or "rror" in l][-1:]
        return {"name": spec["name"], "aborted": True, "returncode": r.returncode, "message": " ".join(err)[:400]}
    out = json.loads(tail[-1][7:])
    out["name"] = spec["name"]
    return out


def ramp(n, scale, off):
    return [round(k * scale - off, 6) for k in range(n)]


def main(argv):
    import hls4ml
    import hls4ml_dense as hd
    out_path = os.path.join(HERE, "csim_results.json")
    work = os.path.expanduser("~/sg_csim")
    if "--out" in argv:
        out_path = argv[argv.index("--out") + 1]
    if "--work" in argv:
        work = os.path.expanduser(argv[argv.index("--work") + 1])
    os.makedirs(work, exist_ok=True)
    res = {"hls4ml_version": hls4ml.__version__}

    # 1. 转写 ≡ 真的 hls4ml:_validate_reuse_factor,n_in, n_out ≤ 32、RF ∈ [1, n_in·n_out]
    be = hls4ml.backends.get_backend("Vivado")
    tot = diff = 0
    for n_in in range(1, 33):
        for n_out in range(1, 33):
            for rf in range(1, n_in * n_out + 1):
                tot += 1
                diff += bool(be._validate_reuse_factor(n_in, n_out, rf)) != hd.hls_validate_rf(n_in, n_out, rf)
    res["validate_rf_transcription"] = {"compared": tot, "different": diff}
    # 1b. hls4ml 自己的 RF 选择步骤:get_valid_reuse_factors + get_closest_reuse_factor(set_closest_reuse_factor 用的),每个请求的 RF
    tot = diff = 0
    for n_in in range(1, 33):
        for n_out in range(1, 33):
            valid = be.get_valid_reuse_factors(n_in, n_out)
            mine = hd.hls_valid_rfs(n_in, n_out)
            for req in range(1, n_in * n_out + 1):
                tot += 1
                diff += (valid != mine) or be.get_closest_reuse_factor(valid, req) != hd.hls_closest_rf(mine, req)
    res["closest_rf_transcription"] = {"compared": tot, "different": diff}

    runs = []
    # 2. 累加器:hls4ml 缺省(granularity = 'model',accum = ap_fixed<16,6>)
    runs.append({"name": "acc_default_model_gran", "n_in": 16, "n_out": 4, "W": [1.0] * 64, "b": [0.0] * 4,
                 "x": [4.0] * 16, "granularity": "model"})
    runs.append({"name": "acc_auto_name_gran", "n_in": 16, "n_out": 4, "W": [1.0] * 64, "b": [0.0] * 4,
                 "x": [4.0] * 16, "granularity": "name"})
    # hls4ml 教程 jet-tagging MLP 的第 0 层(16→64,Resource,RF 64):accum 取缺省 ap_fixed<16,6> / 'auto'(hls4ml 自己推);
    # 输入取 ap_fixed<16,6> 的最大值附近,权重取 ap_fixed<8,2> 的最大值
    x_wc = [31.0] * 16
    W_wc = [1.96875] * (16 * 64)
    for nm, acc in (("l0_16x64_rf64_accum_default", "fixed<16,6>"), ("l0_16x64_rf64_accum_auto", "auto")):
        runs.append({"name": nm, "n_in": 16, "n_out": 64, "W": W_wc, "b": [0.0] * 64, "x": x_wc,
                     "x_type": "fixed<16,6>", "weight_type": "fixed<8,2>", "bias_type": "fixed<8,2>",
                     "accum_type": acc, "result_type": "fixed<32,16>", "rf": 64, "strategy": "Resource"})
    # 3. RF:C assert 放行、登记表拒绝 / hls4ml 拒绝、登记表接受 / C assert 拒绝
    rf_cases = [(5, 2, 3), (2, 3, 4), (2, 3, 3)]
    sw = hd.sweep_rf(nmax=32, simmax=12)
    rf_cases += [tuple(e) for e in sw["examples"]["cassert_acc_reg_rej"][:4]]
    rf_cases += [tuple(e) for e in sw["examples"]["tool_rej_reg_acc"][:4]]
    seen = set()
    for (n_in, n_out, rf) in rf_cases:
        if (n_in, n_out, rf) in seen:
            continue
        seen.add((n_in, n_out, rf))
        W = ramp(n_in * n_out, 0.125, 1.0)
        for bypass in (0, 1):
            runs.append({"name": "rf_%d_%d_%d_bypass%d" % (n_in, n_out, rf, bypass), "n_in": n_in, "n_out": n_out,
                         "W": W, "b": [0.0] * n_out, "x": [float(i + 1) for i in range(n_in)], "rf": rf,
                         "strategy": "Resource", "bypass_rf_check": bypass,
                         "tool_valid": hd.hls_validate_rf(n_in, n_out, rf),
                         "registry_ok": not hd.check("layer:dense_resource", hd.env_resource(n_in, n_out, rf)),
                         "c_asserts": hd.c_asserts(n_in, n_out, rf)})
    # 4. accum 的 'auto' 推断:转写 ≡ 真的 hls4ml(几种输入 / 权重 / 偏置类型和 n_in)
    infer = [("fixed<8,3>", "fixed<6,2>", "fixed<16,6>", 16), ("ufixed<8,0>", "fixed<4,1>", "fixed<8,3>", 64),
             ("fixed<16,6>", "fixed<8,2>", "fixed<8,2>", 17), ("ufixed<12,6>", "fixed<16,8>", "fixed<16,6>", 3),
             ("fixed<4,4>", "fixed<4,0>", "fixed<16,6>", 256), ("ufixed<4,1>", "fixed<8,8>", "fixed<8,3>", 1)]
    for k, (xt, wt, bt, n_in) in enumerate(infer):
        runs.append({"name": "infer_%d" % k, "n_in": n_in, "n_out": 2, "W": [0.0] * (2 * n_in), "b": [0.0, 0.0],
                     "x": [0.0] * n_in, "x_type": xt, "weight_type": wt, "bias_type": bt, "accum_type": "auto",
                     "check_infer": [xt, wt, bt, n_in]})
    results = []
    for spec in runs:
        r = run_sub(spec, work)
        for k in ("tool_valid", "registry_ok", "c_asserts", "check_infer"):
            if k in spec:
                r[k] = spec[k]
        if "check_infer" in spec and not r.get("aborted"):
            def parse(t):
                u = t.startswith("ufixed")
                w, i = t[t.index("<") + 1:t.index(">")].split(",")[:2]
                return hd.FP(int(w), int(i), not u)
            xt, wt, bt, n_in = spec["check_infer"]
            mine = hd.hls_infer_accum(parse(xt), parse(wt), parse(bt), n_in)
            r["transcribed_accum"] = repr(mine)
            got = r["types"]["accum_t"]
            g = parse(got)
            r["infer_match"] = (g.w, g.i, g.s) == (mine.w, mine.i, mine.s)
        results.append(r)
        print(json.dumps(r)[:300], flush=True)
    res["runs"] = results
    with open(out_path, "w", encoding="utf-8", newline="\n") as f:
        json.dump(res, f, ensure_ascii=False, indent=1)
        f.write("\n")
    return 0


if __name__ == "__main__":
    if sys.argv[1:2] == ["--one"]:
        print("RESULT " + json.dumps(one(json.loads(sys.argv[2]))))
        sys.exit(0)
    sys.exit(main(sys.argv[1:]))
