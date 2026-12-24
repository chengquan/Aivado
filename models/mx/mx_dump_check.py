#!/usr/bin/env python3
"""mx_dump_check.py -- settle "MXFP4 on the board disagrees with golden: quantization or hardware?" (tracker §22 item 15).

    python models/mx/mx_dump_check.py <uart log> <blob> [--layout sdk/baremetal/examples/qwen_layout_mx4.h]
    python models/mx/mx_dump_check.py --selftest <blob> [--layout ...]

The board runs acc_qwen built with -DMXW -DMX4W -DMXDUMP (acc_qwen_mx4_dump.bin). At decode position MXDUMP_POS it prints,
for every layer, the gate_proj input (D FP16) and output (FFN FP16, before SiLU), and the lm_head input and logits, as
"[MXDUMP <name> <layer> <n>]" followed by hex words. This script recomputes every dumped output from the dumped input and the
SAME packed weights (rows sliced out of the blob at OFF_GATE[l] / OFF_LM_HEAD from the layout header) with the bit-exact
reference models/mx/mx_gemv_ref.py, and compares bit for bit:
    all equal   -> the MX operator computed exactly what the reference says; the November divergence comes from elsewhere
                   (FP16 RMSNorm / softmax / element-wise rounding on the board flipping a 0.08-logit near-tie);
    differences -> listed by layer / output index, so the block and lane can be located.
--selftest fabricates a dump from the reference itself (random inputs) and checks that parsing and row slicing round-trip.
"""
import argparse
import os
import re
import sys

import numpy as np

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import mx_gemv_ref as ref  # noqa: E402

FMT_OF = {0: "mxfp4", 1: "mxint8"}


def read_layout(path):
    """D, FFN, VOCAB, NBLK, the per-matrix formats and the gate / lm_head offsets from qwen_layout_mx*.h."""
    t = open(path, encoding="utf-8").read()
    def num(name):
        m = re.search(r"#define\s+%s\s+(\d+)" % name, t)
        return int(m.group(1)) if m else None
    gate = [int(x) for x in re.findall(r"(\d+)u", re.search(r"OFF_GATE\[NBLK\]\s*=\s*\{([^}]*)\}", t).group(1))]
    head = int(re.search(r"#define\s+OFF_LM_HEAD\s+(\d+)u", t).group(1))
    gu = num("MX_FMT_GU")
    return {"D": num("D"), "FFN": num("FFN"), "VOCAB": num("VOCAB"), "OFF_GATE": gate, "OFF_LM_HEAD": head,
            "fmt_gate": FMT_OF[gu if gu is not None else num("MX_FMT_FFN")], "fmt_head": FMT_OF[num("MX_FMT_HEAD")]}


def rows_from_blob(blob, off, n, k, fmt):
    """n weight rows of length k starting at byte off: (codes n x k, scales n x k/32), per the stream layout in mx_gemv_ref."""
    sb, db = ref.scale_beats(k, fmt), ref.row_beats(k, fmt) - ref.scale_beats(k, fmt)
    stride = (sb + db) * 32
    raw = np.frombuffer(blob, dtype=np.uint8, count=n * stride, offset=off).reshape(n, stride)
    scales = raw[:, :k // 32].astype(np.int64)
    data = raw[:, sb * 32:]
    if fmt == "mxfp4":
        codes = np.empty((n, k), dtype=np.int64)
        codes[:, 0::2] = data[:, :k // 2] & 15
        codes[:, 1::2] = data[:, :k // 2] >> 4
    else:
        codes = data[:, :k].astype(np.int8).astype(np.int64)
    return codes, scales


def gemv_fast(xbits, codes, scales, fmt):
    """Same arithmetic as ref.gemv_ref, vectorised over rows (accumulator fits int64: |P << 16| < 2^36)."""
    qa, SA = ref.act_quant(xbits)
    qw = ref.weight_q(codes, fmt)
    n, k = qw.shape
    nb = k // 32
    P = (qw.reshape(n, nb, 32) * qa.reshape(1, nb, 32)).sum(axis=2).astype(np.int64)
    T = SA[None, :] + scales
    Tmax = T.max(axis=1)
    d = np.minimum(Tmax[:, None] - T, 63)
    acc = ((P << ref.G) >> d).sum(axis=1)
    out = np.zeros(n, dtype=np.uint16)
    for r in range(n):
        out[r] = ref.int_to_fp16(int(acc[r]), int(Tmax[r]) - 254 - 6 - ref.FW[fmt] - ref.G)
    return out


def parse_dump(text):
    """{(name, layer): np.uint16 array} from the UART log."""
    out, cur, vals = {}, None, []
    for line in text.splitlines():
        m = re.match(r"\[MXDUMP (\w+) (\d+) (\d+)\]", line.strip())
        if m:
            if cur:
                out[cur[0]] = np.array(vals[:cur[1]], dtype=np.uint16)
            cur, vals = ((m.group(1), int(m.group(2))), int(m.group(3))), []
        elif cur and re.fullmatch(r"[0-9a-f]{4}( [0-9a-f]{4})*", line.strip()):
            vals += [int(w, 16) for w in line.split()]
    if cur:
        out[cur[0]] = np.array(vals[:cur[1]], dtype=np.uint16)
    return out


def check(dump, blob, L):
    bad = 0
    for (name, layer), arr in sorted(dump.items()):
        if name == "gate_out":
            x = dump.get(("gate_in", layer))
            k, n, off, fmt = L["D"], L["FFN"], L["OFF_GATE"][layer], L["fmt_gate"]
        elif name == "head_out":
            x = dump.get(("head_in", layer))
            k, n, off, fmt = L["D"], L["VOCAB"], L["OFF_LM_HEAD"], L["fmt_head"]
        else:
            continue
        if x is None or len(x) != k or len(arr) != n:
            print("%-8s layer %2d: incomplete dump (input %s, output %d of %d)" % (name, layer, None if x is None else len(x), len(arr), n))
            bad += 1
            continue
        codes, scales = rows_from_blob(blob, off, n, k, fmt)
        want = gemv_fast(x, codes, scales, fmt)
        diff = np.nonzero(want != arr)[0]
        print("%-8s layer %2d (%s, K=%d N=%d): %d / %d bit-exact%s" % (
            name, layer, fmt, k, n, n - len(diff), n,
            "" if len(diff) == 0 else "; first differences " + ", ".join(
                "#%d board %04x ref %04x" % (i, arr[i], want[i]) for i in diff[:5])))
        bad += len(diff) > 0
    return bad


def selftest(blob, L, layers=(0, 23), head_rows=2048):
    """Fabricate a dump from the reference (random FP16 inputs), then parse it back and check: must be all bit-exact.
    Also cross-checks gemv_fast against the scalar ref.gemv_ref on a few rows."""
    rng = np.random.default_rng(7)
    def rand_x(k):
        return (rng.standard_normal(k).astype(np.float16)).view(np.uint16)
    lines = []
    def emit(name, layer, arr):
        lines.append("[MXDUMP %s %d %d]" % (name, layer, len(arr)))
        for i in range(0, len(arr), 16):
            lines.append(" ".join("%04x" % v for v in arr[i:i + 16]))
    for l in layers:
        x = rand_x(L["D"])
        codes, scales = rows_from_blob(blob, L["OFF_GATE"][l], L["FFN"], L["D"], L["fmt_gate"])
        y = gemv_fast(x, codes, scales, L["fmt_gate"])
        y_ref = ref.gemv_ref(x, codes[:8], scales[:8], L["fmt_gate"])
        assert np.array_equal(y[:8], y_ref), "gemv_fast != gemv_ref (gate)"
        emit("gate_in", l, x); emit("gate_out", l, y)
    x = rand_x(L["D"])
    L2 = dict(L, VOCAB=head_rows)          # a prefix of lm_head keeps the selftest quick
    codes, scales = rows_from_blob(blob, L["OFF_LM_HEAD"], head_rows, L["D"], L["fmt_head"])
    y = gemv_fast(x, codes, scales, L["fmt_head"])
    assert np.array_equal(y[:8], ref.gemv_ref(x, codes[:8], scales[:8], L["fmt_head"])), "gemv_fast != gemv_ref (head)"
    emit("head_in", 0, x); emit("head_out", 0, y)
    bad = check(parse_dump("\n".join(lines)), blob, L2)
    print("selftest:", "PASS" if bad == 0 else "FAIL")
    return bad


def main():
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("log", nargs="?")
    ap.add_argument("blob")
    ap.add_argument("--layout", default=os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..",
                                                     "sdk", "baremetal", "examples", "qwen_layout_mx4.h"))
    ap.add_argument("--selftest", action="store_true")
    a = ap.parse_args()
    L = read_layout(a.layout)
    blob = np.memmap(a.blob, dtype=np.uint8, mode="r")
    if a.selftest:
        return 1 if selftest(blob, L) else 0
    dump = parse_dump(open(a.log, encoding="utf-8", errors="replace").read())
    if not dump:
        print("no [MXDUMP ...] sections in the log"); return 2
    bad = check(dump, blob, L)
    print("RESULT:", "all dumped outputs bit-exact against mx_gemv_ref" if bad == 0 else "%d section(s) differ" % bad)
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
