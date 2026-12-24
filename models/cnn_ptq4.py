#!/usr/bin/env python3
"""cnn_ptq4.py -- stronger 4-bit weight PTQ for the W4A8 gate (B6-6 follow-up to cnn_fmt_top1.py).

    python3 models/cnn_ptq4.py <resnet20|vgg16|mobilenetv2|resnet50> [--methods rtn,mse,mse_bc,gptq,gptq_bc,ada,ada_bc]
                               [--ada-iters 500] [--json out.json]

Same models, data, activation quantisation (INT8 per tensor, 99.99th percentile on 256 held-out images) and
evaluation as cnn_fmt_top1.py; only the way the INT4 weights are chosen changes. All methods are per output
channel, symmetric, integer grid [-7, 7] -- exactly what an INT4 weight store + the existing per-channel
requant (mult / bias / shift) can execute:
    rtn      round to nearest, scale = max|w| / 7                                  (the baseline)
    mse      per-channel clipping search: scale = a * max|w| / 7, a in [0.30, 1.00] minimising the weight MSE
    gptq     GPTQ (Frantar et al. 2023): column-by-column rounding with second-order error feedback from the layer's
             input Gram matrix H = sum x x^T on the calibration images; act-order, damp 1 %, MSE-clipped scales
    ada      AdaRound (Nagel et al. 2020): learn up / down per weight minimising the layer output error
             tr(dW H dW^T) (the same H) + an annealed rounding regulariser; MSE-clipped scales
    *_bc     + bias correction: subtract the expected output shift (W_q - W) E[x] per output channel (the hardware
             adds a per-channel bias anyway)
Every method is reported for "all conv / linear INT4" and "first conv + classifier INT8" (suffix _fl8).
Depthwise convs stay INT8 (dw operator). H is collected from the FP32 network with INT8 activations on the inputs.
"""
import argparse
import copy
import json
import math
import os
import sys

import torch
import torch.nn as nn
import torch.nn.functional as F

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import cnn_fmt_top1 as base   # noqa: E402

QMAX = 7


def layer_list(net):
    return [(nm, m) for nm, m in base.qlayers(net)]


def is_dw(m):
    return isinstance(m, nn.Conv2d) and m.groups > 1


def unfold_in(m, x):
    """layer input -> columns [K, P] matching weight.flatten(1)."""
    if isinstance(m, nn.Linear):
        return x.reshape(-1, x.shape[-1]).t()
    u = F.unfold(x, m.kernel_size, dilation=m.dilation, padding=m.padding, stride=m.stride)   # [B, K, L]
    return u.permute(1, 0, 2).reshape(u.shape[1], -1)


def calib_act(q, cal):
    hooks = []
    for _, m in layer_list(q):
        a = base.ActQ()
        hooks.append((a, m.register_forward_pre_hook(a)))
    with torch.no_grad():
        for i in range(0, len(cal), 32):
            q(cal[i:i + 32])
    for a, _ in hooks:
        a.freeze()
    return hooks


@torch.no_grad()
def collect_stats(net, cal):
    """per quantisable layer: H = sum x x^T (float64), n columns, column mean -- on INT8-quantised inputs."""
    q = copy.deepcopy(net)
    acts = calib_act(q, cal)                        # input fake-quant active (pre-hooks run in registration order)
    stats = {}

    def mk(nm, m):
        def hook(mod, inp):
            if is_dw(mod):
                return
            u = unfold_in(mod, inp[0]).double()
            st = stats.setdefault(nm, {"H": torch.zeros(u.shape[0], u.shape[0], dtype=torch.float64), "n": 0,
                                       "s": torch.zeros(u.shape[0], dtype=torch.float64)})
            st["H"] += u @ u.t()
            st["n"] += u.shape[1]
            st["s"] += u.sum(1)
        return hook
    hs = [m.register_forward_pre_hook(mk(nm, m)) for nm, m in layer_list(q)]
    for i in range(0, len(cal), 16):
        q(cal[i:i + 16])
    for h in hs:
        h.remove()
    for st in stats.values():
        st["mean"] = st["s"] / st["n"]
    del acts
    return stats


def scale_max(W):
    return W.abs().amax(1).clamp(min=1e-12) / QMAX


def scale_mse(W):
    best = None
    mx = W.abs().amax(1).clamp(min=1e-12)
    for a in torch.arange(0.30, 1.0001, 0.02):
        s = a * mx / QMAX
        e = ((torch.clamp(torch.round(W / s[:, None]), -QMAX, QMAX) * s[:, None] - W) ** 2).sum(1)
        if best is None:
            best, bs = e, s.clone()
        else:
            m = e < best
            best = torch.where(m, e, best)
            bs = torch.where(m, s, bs)
    return bs


def q_rtn(W, s):
    return torch.clamp(torch.round(W / s[:, None]), -QMAX, QMAX) * s[:, None]


def q_gptq(W, H, s, blocksize=128, damp=0.01):
    W = W.clone().double()
    H = H.clone()
    dead = torch.diag(H) == 0
    H[dead, dead] = 1
    W[:, dead] = 0
    perm = torch.argsort(torch.diag(H), descending=True)
    W, H = W[:, perm], H[perm][:, perm]
    H += damp * torch.mean(torch.diag(H)) * torch.eye(H.shape[0], dtype=H.dtype)
    Hinv = torch.linalg.cholesky(torch.cholesky_inverse(torch.linalg.cholesky(H)), upper=True)
    s = s.double()
    Q = torch.zeros_like(W)
    K = W.shape[1]
    for i1 in range(0, K, blocksize):
        i2 = min(i1 + blocksize, K)
        W1 = W[:, i1:i2].clone()
        Q1 = torch.zeros_like(W1)
        Err1 = torch.zeros_like(W1)
        Hinv1 = Hinv[i1:i2, i1:i2]
        for i in range(i2 - i1):
            w = W1[:, i]
            d = Hinv1[i, i]
            qv = torch.clamp(torch.round(w / s), -QMAX, QMAX) * s
            Q1[:, i] = qv
            err = (w - qv) / d
            W1[:, i:] -= err[:, None] * Hinv1[i, i:][None, :]
            Err1[:, i] = err
        Q[:, i1:i2] = Q1
        W[:, i2:] -= Err1 @ Hinv[i1:i2, i2:]
    inv = torch.argsort(perm)
    return Q[:, inv].float()


def q_ada(W, H, n, s, iters=500, lam=0.1, zeta=1.1, gamma=-0.1):
    W = W.float()
    Hf = (H / n).float()
    s = s[:, None]
    base_i = torch.floor(W / s)
    rest = W / s - base_i
    V = (-torch.log((zeta - gamma) / (rest - gamma).clamp(1e-6) - 1)).clone().requires_grad_(True)  # h(V) = rest
    opt = torch.optim.Adam([V], lr=1e-2)

    def h(v):
        return torch.clamp(torch.sigmoid(v) * (zeta - gamma) + gamma, 0, 1)

    def rec(Wq):
        d = Wq - W
        return ((d @ Hf) * d).sum()
    with torch.no_grad():
        r0 = rec(torch.clamp(base_i + (rest >= 0.5).float(), -QMAX, QMAX) * s).clamp(min=1e-12)
    warm = int(0.2 * iters)
    for t in range(iters):
        hv = h(V)
        Wq = torch.clamp(base_i + hv, -QMAX, QMAX) * s
        loss = rec(Wq) / r0
        if t >= warm:
            beta = 20 - (20 - 2) * (t - warm) / max(1, iters - warm)
            loss = loss + lam * (1 - (2 * hv - 1).abs().pow(beta)).mean()
        opt.zero_grad()
        loss.backward()
        opt.step()
    with torch.no_grad():
        return torch.clamp(base_i + (h(V) >= 0.5).float(), -QMAX, QMAX) * s


def build(net, stats, method, fl8, ada_iters, cache):
    """cache: (kind, layer name) -> INT4-grid weights, shared by the _bc / _fl8 variants of one method."""
    q = copy.deepcopy(net)
    layers = layer_list(q)
    first, last = layers[0][0], layers[-1][0]
    for nm, m in layers:
        W = m.weight.data
        if is_dw(m) or (fl8 and nm in (first, last)):
            m.weight.data = base.quant_w(W, 8)
            continue
        W2 = W.flatten(1)
        kind = method.split("_")[0]
        st = stats[nm]
        if (kind, nm) not in cache:
            s = scale_max(W2) if kind == "rtn" else scale_mse(W2)
            if kind in ("rtn", "mse"):
                Q = q_rtn(W2, s)
            elif kind == "gptq":
                Q = q_gptq(W2, st["H"], s)
            elif kind == "ada":
                Q = q_ada(W2, st["H"], st["n"], s, iters=ada_iters)
            else:
                sys.exit("unknown method " + method)
            cache[(kind, nm)] = Q
        Q = cache[(kind, nm)]
        if method.endswith("_bc"):
            shift = ((Q.double() - W2.double()) @ st["mean"]).float()
            if m.bias is None:
                m.bias = nn.Parameter(torch.zeros(W.shape[0]))
            m.bias.data -= shift
        m.weight.data = Q.view_as(W).to(W.dtype)
    return q


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("model")
    ap.add_argument("--n", type=int, default=10000)
    ap.add_argument("--calib", type=int, default=256)
    ap.add_argument("--methods", default="rtn,mse,mse_bc,gptq,gptq_bc,ada,ada_bc")
    ap.add_argument("--ada-iters", type=int, default=500)
    ap.add_argument("--json")
    A = ap.parse_args()
    torch.set_num_threads(int(os.environ.get("TOP1_THREADS", "4")))   # see cnn_fmt_top1.py
    torch.manual_seed(0)
    net = base.load_model(A.model)
    cal, idx, ds = base.load_data(A.model, A.n, A.calib)
    X, Y = base.preload(idx, ds)
    res = {"model": A.model, "n_eval": len(X), "n_calib": A.calib}
    q8, hooks8 = base.make(net, "w8a8")
    with torch.no_grad():
        for i in range(0, len(cal), 32):
            q8(cal[i:i + 32])
    for a, _ in hooks8:
        a.freeze()
    res["w8a8"] = round(base.evaluate(q8, X, Y), 2)
    print("%-12s %-14s top-1 %.2f%%" % (A.model, "w8a8", res["w8a8"]), flush=True)
    stats = collect_stats(net, cal)
    cache = {}
    for meth in A.methods.split(","):
        for fl8 in (False, True):
            key = meth + ("_fl8" if fl8 else "")
            torch.manual_seed(0)
            q = build(net, stats, meth, fl8, A.ada_iters, cache)
            calib_act(q, cal)
            res[key] = round(base.evaluate(q, X, Y), 2)
            res["drop_" + key] = round(res["w8a8"] - res[key], 2)
            print("%-12s %-14s top-1 %.2f%%  drop %.2f" % (A.model, key, res[key], res["drop_" + key]), flush=True)
            if A.json:
                json.dump(res, open(A.json, "w"), indent=1)
    print(json.dumps(res))


if __name__ == "__main__":
    main()
