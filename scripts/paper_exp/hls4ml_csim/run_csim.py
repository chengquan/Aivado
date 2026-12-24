#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""run_csim.py —— 把 make_tuples.py 取回的每组数据交给真的 hls4ml:生成 C++ 工程、g++ 编译、C 仿真(compile() + predict())。

两种运行方式,结果分开存:
  public  —— hls4ml 不做任何改动。请求的 RF 不合法时 hls4ml 自己会印 WARNING 并换成最近的合法 RF,这里如实记下它最后用的 RF。
  bypass  —— 把 FPGABackend._validate_reuse_factor 换成恒真(只剩 C 头文件里的 assert 这一道关),其余生成步骤不动。
             只对 public 方式里被 hls4ml 前端拒绝的那些组有意义,结果要单独标明。

每组数据是一个独立的工程(n_in、n_out、RF、权重都不同),各编译一次。每个工程在单独的子进程里生成、编译、运行,
C 的 assert 失败、段错误、超时都只影响这一组,并记进结果。

    python run_csim.py --tuples ~/r2work/hls4ml1216/tuples.json --work ~/r2work/hls4ml1216 --mode public --jobs 8
    python run_csim.py --tuples ~/r2work/hls4ml1216/tuples.json --work ~/r2work/hls4ml1216 --mode bypass --jobs 8

要用装了 hls4ml(这里是 1.3.1)和 PyTorch 的 Python 来跑,还要 g++。不需要 Vivado / Vitis。
可以中途停、再跑同一条命令接着做(已有结果的组会跳过)。
"""
import argparse
import json
import os
import re
import shutil
import signal
import subprocess
import sys
import time

# 类型:全部取整数格式而且留足位宽,保证这批数据(x、W、b 都是 [-7, 7] 的整数)在 C 仿真里既不舍入也不回绕,
# 这样比的只是两个 Resource 核的下标 / 循环,不是累加器位宽。
X_TYPE = "fixed<8,8>"
W_TYPE = "fixed<8,8>"
B_TYPE = "fixed<8,8>"
ACC_TYPE = "fixed<32,32>"
RES_TYPE = "fixed<32,32>"
TIMEOUT_S = 600


def build_and_run(spec, proj, bypass):
    """在子进程里:一层 Linear 的 PyTorch 模型 → hls4ml(Vivado 后端、io_parallel、Strategy = Resource)→ 编译 → C 仿真。"""
    import numpy as np
    import torch
    import hls4ml
    from hls4ml.backends.fpga.fpga_backend import FPGABackend
    torch.set_num_threads(1)
    if bypass:
        FPGABackend._validate_reuse_factor = lambda self, a, b, r: True
    n_in, n_out, rf = spec["n_in"], spec["n_out"], spec["rf"]

    class M(torch.nn.Module):
        def __init__(s):
            super().__init__()
            s.fc = torch.nn.Linear(n_in, n_out)

        def forward(s, x):
            return s.fc(x)

    m = M()
    with torch.no_grad():
        m.fc.weight[:] = torch.tensor(spec["W"], dtype=torch.float32).reshape(n_out, n_in)
        m.fc.bias[:] = torch.tensor(spec["b"], dtype=torch.float32)
    cfg = hls4ml.utils.config_from_pytorch_model(m, input_shape=(n_in,), granularity="name", backend="Vivado")
    cfg["Model"]["Strategy"] = "Resource"
    names = [k for k in cfg["LayerName"] if k != "fc"]
    assert len(names) == 1, names
    cfg["LayerName"][names[0]]["Precision"]["result"] = X_TYPE
    lc = cfg["LayerName"]["fc"]
    lc["Precision"]["weight"] = W_TYPE
    lc["Precision"]["bias"] = B_TYPE
    lc["Precision"]["accum"] = ACC_TYPE
    lc["Precision"]["result"] = RES_TYPE
    lc["ReuseFactor"] = rf
    lc["Strategy"] = "Resource"
    hm = hls4ml.converters.convert_from_pytorch_model(m, hls_config=cfg, output_dir=proj, backend="Vivado",
                                                       io_type="io_parallel")
    t0 = time.time()
    hm.compile()
    t_compile = time.time() - t0
    dense = [l for l in hm.get_layers() if l.class_name == "Dense"][0]
    types = {k: str(v.precision) for k, v in dense.types.items()}
    xin = [l for l in hm.get_layers() if l.class_name == "Input"][0]
    types["input"] = str(xin.get_output_variable().type.precision)
    ph = open(os.path.join(proj, "firmware", "parameters.h")).read()
    rf_used = [int(v) for v in re.findall(r"reuse_factor = (\d+);", ph)]
    kern = re.findall(r"using kernel = (\S+)<", ph)
    res = {"types": types, "rf_used": rf_used, "kernel": kern, "t_compile": round(t_compile, 2),
           "strategy": str(dense.get_attr("strategy"))}
    # 先把"已经编译好"记下来,万一 C 仿真 abort,父进程还能知道走到了哪一步
    with open(os.path.join(proj, "stage.json"), "w") as f:
        json.dump(res, f)
    x = np.array([spec["x"]], dtype=np.float64)
    y = np.ravel(hm.predict(x)).tolist()
    res["csim"] = y
    return res


def run_child(spec, proj, bypass):
    """fork 一个子进程跑 build_and_run;输出重定向到 <proj>/run.log;返回这一组的结果记录。"""
    if os.path.isdir(proj):
        shutil.rmtree(proj)
    os.makedirs(proj)
    log = os.path.join(proj, "run.log")
    out = os.path.join(proj, "result.json")
    t0 = time.time()
    pid = os.fork()
    if pid == 0:
        try:
            fd = os.open(log, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o644)
            os.dup2(fd, 1)
            os.dup2(fd, 2)
            sys.stdout = os.fdopen(1, "w", buffering=1)
            sys.stderr = os.fdopen(2, "w", buffering=1)
            r = build_and_run(spec, proj, bypass)
            with open(out, "w") as f:
                json.dump(r, f)
            sys.stdout.flush()
            os._exit(0)
        except BaseException:  # noqa: BLE001
            import traceback
            traceback.print_exc()
            sys.stderr.flush()
            os._exit(3)
    status = None
    while time.time() - t0 < TIMEOUT_S:
        p, st = os.waitpid(pid, os.WNOHANG)
        if p == pid:
            status = st
            break
        time.sleep(0.05)
    timed_out = status is None
    if timed_out:
        os.kill(pid, signal.SIGKILL)  # 只杀自己刚 fork 出来的这个子进程
        _, status = os.waitpid(pid, 0)
    rec = {"id": spec["id"], "n_in": spec["n_in"], "n_out": spec["n_out"], "rf": spec["rf"],
           "wall": round(time.time() - t0, 2)}
    try:
        logtxt = open(log, errors="replace").read()
    except OSError:
        logtxt = ""
    warn = [l for l in logtxt.splitlines() if "Invalid ReuseFactor" in l]
    if warn:
        w = warn[0]
        rec["frontend_warning"] = (w[:160] + " ...") if len(w) > 160 else w
    if os.path.exists(out) and os.WIFEXITED(status) and os.WEXITSTATUS(status) == 0:
        rec.update(json.load(open(out)))
        rec["status"] = "ran"
    else:
        if os.path.exists(os.path.join(proj, "stage.json")):
            rec.update(json.load(open(os.path.join(proj, "stage.json"))))
            rec["stage"] = "csim"
        else:
            rec["stage"] = "generate_or_compile"
        if timed_out:
            rec["status"] = "timeout"
        elif os.WIFSIGNALED(status):
            rec["status"] = "signal_%d" % os.WTERMSIG(status)
        else:
            rec["status"] = "exit_%d" % os.WEXITSTATUS(status)
        msg = [l for l in logtxt.splitlines() if "Assertion" in l or "rror" in l or "smashing" in l or "Aborted" in l]
        rec["message"] = " | ".join(msg[-2:])[:500]
    return rec


def slim(proj):
    """工程目录里只留生成的固件源码、权重和日志;hls4ml 每个工程都拷一份的公共头文件(ap_types、nnet_utils)和 .so 删掉。"""
    for sub in ("firmware/ap_types", "firmware/nnet_utils", "tb_data"):
        shutil.rmtree(os.path.join(proj, sub), ignore_errors=True)
    fw = os.path.join(proj, "firmware")
    if os.path.isdir(fw):
        for fn in os.listdir(fw):
            if fn.endswith(".so"):
                os.remove(os.path.join(fw, fn))
    for fn in ("result.json", "stage.json"):
        try:
            os.remove(os.path.join(proj, fn))
        except OSError:
            pass


def worker(a):
    import hls4ml  # noqa: F401  父进程只 import,不做任何张量运算;每组在 fork 出来的子进程里做
    import torch  # noqa: F401
    tuples = json.load(open(a.tuples))["tuples"]
    if a.mode == "bypass":
        tuples = [t for t in tuples if not t["tool"]]
    if a.limit:
        tuples = tuples[:a.limit]
    mine = tuples[a.worker::a.jobs]
    resf = os.path.join(a.work, "results_%s_w%d.jsonl" % (a.mode, a.worker))
    done = set()
    if os.path.exists(resf):
        for line in open(resf):
            if line.strip():
                done.add(json.loads(line)["id"])
    with open(resf, "a") as f:
        for t in mine:
            if t["id"] in done:
                continue
            proj = os.path.join(a.work, "proj_" + a.mode, t["id"])
            rec = run_child(t, proj, a.mode == "bypass")
            rec["mode"] = a.mode
            if not a.keep:
                slim(proj)
            f.write(json.dumps(rec) + "\n")
            f.flush()
    return 0


def versions():
    import hls4ml
    try:
        from hls4ml import _version
        commit = getattr(_version, "__commit_id__", None)
    except Exception:  # noqa: BLE001
        commit = None
    import torch
    import numpy
    gxx = subprocess.run(["g++", "--version"], capture_output=True, text=True).stdout.splitlines()[0]
    return {"hls4ml": hls4ml.__version__, "hls4ml_commit_id": commit, "torch": torch.__version__,
            "numpy": numpy.__version__, "python": sys.version.split()[0], "gxx": gxx,
            "types": {"input": X_TYPE, "weight": W_TYPE, "bias": B_TYPE, "accum": ACC_TYPE, "result": RES_TYPE}}


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--tuples", required=True)
    ap.add_argument("--work", required=True)
    ap.add_argument("--mode", choices=["public", "bypass"], required=True)
    ap.add_argument("--jobs", type=int, default=8)
    ap.add_argument("--worker", type=int, default=-1)
    ap.add_argument("--limit", type=int, default=0, help="只跑前 N 组(试跑用)")
    ap.add_argument("--keep", action="store_true", help="保留完整工程目录(默认只留固件源码、权重、日志)")
    a = ap.parse_args()
    a.tuples = os.path.expanduser(a.tuples)
    a.work = os.path.expanduser(a.work)
    os.makedirs(a.work, exist_ok=True)
    os.environ.setdefault("OMP_NUM_THREADS", "1")
    os.environ.setdefault("MKL_NUM_THREADS", "1")
    if a.worker >= 0:
        return worker(a)
    if a.jobs > 8:
        a.jobs = 8  # 机器上还有别人的任务,最多 8 个进程
    t0 = time.time()
    meta = versions()
    meta["mode"] = a.mode
    meta["jobs"] = a.jobs
    meta["start"] = time.strftime("%Y-%m-%d %H:%M:%S")
    procs = []
    for k in range(a.jobs):
        cmd = [sys.executable, os.path.abspath(__file__), "--tuples", a.tuples, "--work", a.work, "--mode", a.mode,
               "--jobs", str(a.jobs), "--worker", str(k)]
        if a.limit:
            cmd += ["--limit", str(a.limit)]
        if a.keep:
            cmd += ["--keep"]
        lf = open(os.path.join(a.work, "worker_%s_%d.log" % (a.mode, k)), "a")
        procs.append(subprocess.Popen(cmd, stdout=lf, stderr=subprocess.STDOUT))
    rc = [p.wait() for p in procs]
    meta["wall_s"] = round(time.time() - t0, 1)
    meta["worker_rc"] = rc
    n = 0
    for k in range(a.jobs):
        p = os.path.join(a.work, "results_%s_w%d.jsonl" % (a.mode, k))
        if os.path.exists(p):
            n += sum(1 for line in open(p) if line.strip())
    meta["records"] = n
    mf = os.path.join(a.work, "meta_%s.json" % a.mode)
    hist = []
    if os.path.exists(mf):
        hist = json.load(open(mf))
    hist.append(meta)
    with open(mf, "w") as f:
        json.dump(hist, f, indent=1)
    print(json.dumps(meta))
    return 0 if all(r == 0 for r in rc) else 1


if __name__ == "__main__":
    sys.exit(main())
