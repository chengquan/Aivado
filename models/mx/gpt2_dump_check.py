#!/usr/bin/env python3
"""gpt2_dump_check.py -- where does the GPT-2 mixed-MX board run leave the host MX reference? (tracker row 89 item 3)

    python3 models/mx/gpt2_dump_check.py <uart log> [<HF gpt2 dir>]      (WSL, repo root; torch + transformers)

The board runs acc_gpt2 built with the gpt2_small_mx flags plus -DLOGITDUMP. At the first decode step (LOGITDUMP_POS 5:
input token = the first generated one, 407) it prints every op's FP16 output per block (ln1, qkv, attn, o, x_mid, ln2,
fc1 after GELU, fc2, x_in, x_out), then ln_f and the 50,257 logits; after the prefill it prints the last prompt token's
block outputs (pf_x_out), ln_f and logits. Lines "[LDUMP <name> <layer> <n>]" + hex FP16 words.

Two comparisons:
  1. propagated: board vs the mx_golden.py MX reference (MX projections bit-exact, rest FP32, parameters rounded to FP16)
     and vs the FP16 reference, op by op, on the same token sequence (prompt + 407);
  2. local: each op recomputed on the host from the BOARD's own input dump, to find which op differs from its ideal:
     MX projections (qkv, o, fc2: mx_exact bit-exact + FP16 bias add; fc1: + gelu_new rounded to FP16), LayerNorms
     (FP32 from the board input, rounded to FP16), residual adds (FP16 + FP16), lm_head (FP32 dot of FP16 weights).
  3. which rounding the board's FP16 adds follow (nearest-even / toward zero), and the first decode step's 284 / 262
     gap through an exact lm_head on the board's own ln_f output.
"""
import os
import re
import sys

import numpy as np
import torch

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import mx_golden as G                                  # noqa: E402
from mx_exact import mx_linear_bits                    # noqa: E402
from mx_pack import precision_assign                   # noqa: E402

torch.set_grad_enabled(False)
FIRST_GEN = 407                                        # board token 0 (= MX and FP16 golden token 0)
NAMES = ("x_in", "ln1", "qkv", "attn", "o", "x_mid", "ln2", "fc1", "fc2", "x_out")


def parse(path):
    d, cur = {}, None
    for line in open(path, encoding="utf-8", errors="replace"):
        m = re.match(r"\[LDUMP (\S+) (\d+) (\d+)\]", line)
        if m:
            cur = (m.group(1), int(m.group(2)))
            d[cur] = []
            continue
        if cur is not None:
            w = line.split()
            if w and all(re.fullmatch(r"[0-9a-f]{4}", x) for x in w):
                d[cur] += [int(x, 16) for x in w]
            else:
                cur = None
    return {k: np.array(v, np.uint16) for k, v in d.items()}


def f16(bits):
    return bits.view(np.float16).astype(np.float64)


def to16(x):
    return np.asarray(x, np.float64).astype(np.float16)


def model(path, mx):
    from transformers import GPT2LMHeadModel
    m = GPT2LMHeadModel.from_pretrained(path, dtype=torch.float32).eval()
    G.round_params_fp16(m)
    if mx:
        A = precision_assign("models/nets/gpt2_small.json")
        for blk in m.transformer.h:
            for owner, attr, cls in ((blk.attn, "c_attn", "qkv"), (blk.attn, "c_proj", "o"),
                                     (blk.mlp, "c_fc", "ffn_up"), (blk.mlp, "c_proj", "ffn_down")):
                c = getattr(owner, attr)
                if A[cls] != "fp16":
                    setattr(owner, attr, G.MXLinear(c.weight.t(), c.bias, A[cls]))
        assert A["head"] == "fp16"
    return m


def capture(m, ids):
    """Per block, the last token's tensors the firmware dumps; plus ln_f and logits."""
    cap, hooks = {}, []

    def out(key):
        def h(mod, inp, o):
            t = o[0] if isinstance(o, tuple) else o
            cap[key] = t[0, -1].double().numpy().copy()
        return h

    def inp(key):
        def h(mod, a, kw=None):
            t = a[0] if a else kw["hidden_states"]
            cap[key] = t[0, -1].double().numpy().copy()
        return h
    for i, b in enumerate(m.transformer.h):
        hooks += [b.register_forward_pre_hook(inp(("x_in", i)), with_kwargs=True),
                  b.register_forward_hook(out(("x_out", i))),
                  b.ln_1.register_forward_hook(out(("ln1", i))),
                  b.attn.c_attn.register_forward_hook(out(("qkv", i))),
                  b.attn.c_proj.register_forward_pre_hook(inp(("attn", i))),
                  b.attn.c_proj.register_forward_hook(out(("o", i))),
                  b.ln_2.register_forward_pre_hook(inp(("x_mid", i))),
                  b.ln_2.register_forward_hook(out(("ln2", i))),
                  b.mlp.c_proj.register_forward_pre_hook(inp(("fc1", i))),
                  b.mlp.c_proj.register_forward_hook(out(("fc2", i)))]
    hooks.append(m.transformer.ln_f.register_forward_hook(out(("lnf", 0))))
    lg = m(torch.tensor([ids])).logits[0, -1].double().numpy()
    cap[("logits", 0)] = lg
    for h in hooks:
        h.remove()
    return cap


def stats(b, r):
    d = b - r
    rel = np.linalg.norm(d) / max(np.linalg.norm(r), 1e-30)
    return np.abs(d).max(), np.abs(d).mean(), rel


def ulp16(x):
    """FP16 ulp at |x| (2^-24 for subnormals)."""
    e = np.floor(np.log2(np.maximum(np.abs(x), 2.0 ** -14)))
    return 2.0 ** (e - 10)


def local_checks(dump, path):
    """Each op from the board's own inputs (decode step)."""
    from transformers import GPT2LMHeadModel
    hf = GPT2LMHeadModel.from_pretrained(path, dtype=torch.float32).eval()
    G.round_params_fp16(hf)
    A = precision_assign("models/nets/gpt2_small.json")
    rows = []

    def mxproj(c, xbits, fmt):
        mxl = G.MXLinear(c.weight.t(), c.bias, fmt)
        y = mx_linear_bits(xbits[None, :], mxl.codes, mxl.scales, fmt).view(np.float16)
        y = (torch.from_numpy(y.copy()) + mxl.b).numpy()[0]           # FP16 + FP16 bias
        return y.view(np.uint16)

    def ln(xb, mod):
        x = f16(xb)
        mu = x.mean()
        v = ((x - mu) ** 2).mean()
        y = (x - mu) / np.sqrt(v + mod.eps) * mod.weight.double().numpy() + mod.bias.double().numpy()
        return to16(y).view(np.uint16)

    def gelu_new(x):
        return 0.5 * x * (1.0 + np.tanh(np.sqrt(2.0 / np.pi) * (x + 0.044715 * x ** 3)))

    def cmp(name, i, got, want):
        g, w = f16(got), f16(want)
        neq = int((got != want).sum())
        u = np.abs(g - w) / ulp16(w)
        rows.append((name, i, neq, len(got), float(u.max()), float(np.abs(g - w).max())))

    for i, b in enumerate(hf.transformer.h):
        D = dump
        cmp("ln1  = LN(x_in)", i, D[("ln1", i)], ln(D[("x_in", i)], b.ln_1))
        cmp("qkv  = MX(ln1)+b", i, D[("qkv", i)], mxproj(b.attn.c_attn, D[("ln1", i)], A["qkv"]))
        cmp("o    = MX(attn)+b", i, D[("o", i)], mxproj(b.attn.c_proj, D[("attn", i)], A["o"]))
        cmp("x_mid= x_in+o", i, D[("x_mid", i)], to16(f16(D[("x_in", i)]) + f16(D[("o", i)])).view(np.uint16))
        cmp("ln2  = LN(x_mid)", i, D[("ln2", i)], ln(D[("x_mid", i)], b.ln_2))
        pre = f16(mxproj(b.mlp.c_fc, D[("ln2", i)], A["ffn_up"]))
        cmp("fc1  = gelu(MX(ln2)+b)", i, D[("fc1", i)], to16(gelu_new(pre)).view(np.uint16))
        cmp("fc2  = MX(fc1)+b", i, D[("fc2", i)], mxproj(b.mlp.c_proj, D[("fc1", i)], A["ffn_down"]))
        cmp("x_out= x_mid+fc2", i, D[("x_out", i)], to16(f16(D[("x_mid", i)]) + f16(D[("fc2", i)])).view(np.uint16))
    cmp("lnf  = LN(x_out 11)", 0, dump[("lnf", 0)], ln(dump[("x_out", 11)], hf.transformer.ln_f))
    W = hf.lm_head.weight.double().numpy()                                 # FP16-rounded values
    cmp("logits = W16 . lnf (FP32 dot, FP16 out)", 0, dump[("logits", 0)], to16(W @ f16(dump[("lnf", 0)])).view(np.uint16))
    return rows


def rtz(x):
    """Round float64 to FP16 toward zero."""
    x = np.asarray(x, np.float64)
    y = x.astype(np.float16)
    over = np.abs(y.astype(np.float64)) > np.abs(x)
    return np.where(over, np.nextafter(y, np.float16(0)), y).astype(np.float64)


def rounding_and_head(dump, path):
    """3. how the board rounds its FP16 adds, and how the first decode step's top-2 gap shrinks."""
    print("\n== 3. FP16 adds on the board (residual adds; same path as the projection bias adds) ==")
    for name, a, b in (("x_mid", "x_in", "o"), ("x_out", "x_mid", "fc2")):
        tot = rne = rz = 0
        for i in range(12):
            s = f16(dump[(a, i)]) + f16(dump[(b, i)])              # exact in float64
            g = f16(dump[(name, i)])
            tot += len(g)
            rne += int((g == s.astype(np.float16).astype(np.float64)).sum())
            rz += int((g == rtz(s)).sum())
        print("  %-5s = %-5s + %-3s: %d elements, equal to round-to-nearest-even %d, to round-toward-zero %d"
              % (name, a, b, tot, rne, rz))
    from transformers import GPT2LMHeadModel
    hf = GPT2LMHeadModel.from_pretrained(path, dtype=torch.float32).eval()
    G.round_params_fp16(hf)
    W = hf.lm_head.weight.double().numpy()
    ex = W @ f16(dump[("lnf", 0)])
    bl = f16(dump[("logits", 0)])
    print("\n== 4. the first decode step, 284 vs 262 ==")
    print("  exact lm_head (float64) on the board's ln_f output: 284 %.4f, 262 %.4f, gap %+.4f"
          % (ex[284], ex[262], ex[284] - ex[262]))
    print("  board lm_head (FP16 out): 284 %.4f, 262 %.4f; board - exact over the vocabulary: mean %+.4f, max |d| %.4f"
          % (bl[284], bl[262], (bl - ex).mean(), np.abs(bl - ex).max()))
    print("  board logits equal to RNE(exact) %d / %d, to RTZ(exact) %d"
          % (int((bl == ex.astype(np.float16).astype(np.float64)).sum()), len(bl), int((bl == rtz(ex)).sum())))


def main():
    log = sys.argv[1]
    path = sys.argv[2] if len(sys.argv) > 2 else os.path.join(G.MODELS, "gpt2")
    dump = parse(log)
    print("dump: %d tensors from %s" % (len(dump), os.path.basename(log)))
    prompt = list(G.spec("acc_gpt2.json")["prompt_ids"])
    refs = {}
    for tag, mx in (("MX", True), ("FP16", False)):
        m = model(path, mx)
        refs[tag] = (capture(m, prompt), capture(m, prompt + [FIRST_GEN]))
    # ---- 1. propagated ----
    print("\n== 1. board vs reference, same tokens (prompt + %d); last token; per op: max|d|, mean|d|, rel L2 ==" % FIRST_GEN)
    print("%-10s %3s  %-34s %-34s %-12s" % ("op", "blk", "board - MX ref", "board - FP16 ref", "MX - FP16 rel"))
    for i in range(12):
        for n in NAMES:
            b = f16(dump[(n, i)])
            s1 = stats(b, refs["MX"][1][(n, i)])
            s2 = stats(b, refs["FP16"][1][(n, i)])
            s3 = stats(refs["MX"][1][(n, i)], refs["FP16"][1][(n, i)])
            print("%-10s %3d  %9.4f %9.5f %9.2e      %9.4f %9.5f %9.2e      %9.2e" % ((n, i) + s1 + s2 + (s3[2],)))
    for n in ("lnf", "logits"):
        b = f16(dump[(n, 0)])
        s1, s2 = stats(b, refs["MX"][1][(n, 0)]), stats(b, refs["FP16"][1][(n, 0)])
        s3 = stats(refs["MX"][1][(n, 0)], refs["FP16"][1][(n, 0)])
        print("%-10s %3s  %9.4f %9.5f %9.2e      %9.4f %9.5f %9.2e      %9.2e" % ((n, "-") + s1 + s2 + (s3[2],)))
    print("\nprefill (last prompt token):")
    for i in range(12):
        b = f16(dump[("pf_x_out", i)])
        s1, s2 = stats(b, refs["MX"][0][("x_out", i)]), stats(b, refs["FP16"][0][("x_out", i)])
        print("%-10s %3d  %9.4f %9.5f %9.2e      %9.4f %9.5f %9.2e" % (("pf_x_out", i) + s1 + s2))
    for n, rn in (("pf_lnf", "lnf"), ("pf_logits", "logits")):
        b = f16(dump[(n, 0)])
        s1, s2 = stats(b, refs["MX"][0][(rn, 0)]), stats(b, refs["FP16"][0][(rn, 0)])
        print("%-10s %3s  %9.4f %9.5f %9.2e      %9.4f %9.5f %9.2e" % ((n, "-") + s1 + s2))

    print("\n== logits of the first decode step (token after 407) ==")
    bl = f16(dump[("logits", 0)])
    for tag, lg in (("board", bl), ("MX ref", refs["MX"][1][("logits", 0)]), ("FP16 ref", refs["FP16"][1][("logits", 0)])):
        o = np.argsort(-lg)[:5]
        print("  %-8s top-5 %s   logit[284] = %.4f  logit[262] = %.4f  284-262 = %+.4f"
              % (tag, ", ".join("%d:%.3f" % (k, lg[k]) for k in o), lg[284], lg[262], lg[284] - lg[262]))
    pl = f16(dump[("pf_logits", 0)])
    print("  prefill: board top-1 %d (%.3f), MX ref top-1 %d, FP16 ref top-1 %d"
          % (int(pl.argmax()), pl.max(), int(refs["MX"][0][("logits", 0)].argmax()), int(refs["FP16"][0][("logits", 0)].argmax())))

    # ---- 2. local ----
    print("\n== 2. each op from the board's own inputs (decode step): elements differing / n, max error in FP16 ulp, max |d| ==")
    for name, i, neq, n, u, d in local_checks(dump, path):
        print("  %-40s blk %2d  %5d / %5d   %8.2f ulp   %.3g" % (name, i, neq, n, u, d))
    rounding_and_head(dump, path)


if __name__ == "__main__":
    main()
