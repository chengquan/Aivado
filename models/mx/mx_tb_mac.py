"""mx_tb_mac.py -- test vectors for the multiply-accumulate array of the shared format library
(src/operator/common/fmt/fmt_mac_array.v, bench tb/run_fmt_mac.sh) and the checker for its output.
Expected values come from models/mx/mx_mac_ref.py (bit-exact model).

  gen:   python3 mx_tb_mac.py gen <dir> <seed> <fmt> <tout> <nrows> <maxblk> [rand|edge|sparse] [gap]
         writes <dir>/{ctl,act,wt,sw,tm,osc}.hex (one line per beat), <dir>/cfg.hex and <dir>/expect.hex;
         fmt is a format name of mx_formats.FORMATS (MXFP4, NVFP4, FP8_E4M3, ...)
  check: python3 mx_tb_mac.py check <dir>      compares <dir>/out.hex with expect.hex
  mask:  python3 mx_tb_mac.py mask NAME,NAME   prints the WT_FMT_SET mask of those formats (4 hex digits)

A "row" is one (token, group of TOUT output channels) pair: K/32 beats, one 32-element block per beat, every
column a different output channel.  Weight codes are uniformly random over all codes of the format (so every
special encoding occurs), scale bytes are random with a bias towards realistic exponents; 'edge' mode adds
saturated activations, all-zero blocks, scale bytes 0 / 0xFF, special output scales and extreme T spreads.
'sparse' mode keeps 2-3 non-zero weights per row, so ACC has few significant bits and FP16 rounding ties,
round-to-odd decisions before the output-scale multiply and Inf rows without NaN occur often (see sparsify, rand_osc).
gap = probability of an idle cycle before a beat (the array has no back-pressure; idle cycles must not matter).
"""
import os
import sys

import numpy as np

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from mx_formats import ELEMS, FORMATS, fmt_set_mask, is_nan_code  # noqa: E402
from mx_gemv_ref import act_quant  # noqa: E402
from mx_mac_ref import block_scale, f32_bits, row_ref  # noqa: E402


def rand_act_bits(rng, k, edge):
    """FP16 activation bit patterns: mixed magnitudes, zeros, subnormals, and in edge mode saturating blocks."""
    x = rng.standard_normal(k) * np.exp2(rng.integers(-20, 12, k).astype(float))
    x = np.clip(x, -60000, 60000).astype(np.float16)
    x[rng.random(k) < 0.05] = 0
    if edge:
        b = int(rng.integers(0, k // 32))
        x[32 * b:32 * b + 32] = 0
        b = int(rng.integers(0, k // 32))
        x[32 * b:32 * b + 32] = np.float16(-65504.0)
    return x.view(np.uint16)


def rand_scales(rng, fmt, nblk, edge):
    """Per-32-block scale byte lists of one output channel (see mx_mac_ref.block_scale)."""
    wscale = FORMATS[fmt]['scale']
    if wscale == 'CHANNEL':
        return [[] for _ in range(nblk)]
    if wscale == 'BLK32':
        s = rng.integers(100, 150, nblk)
        if edge:
            s[rng.random(nblk) < 0.15] = rng.choice([0, 1, 254, 255])
        return [[int(v)] for v in s]
    s = rng.integers(0, 256, (nblk, 2))
    if not edge:
        s = np.where((s & 0x7F) == 0x7F, s ^ 1, s)
    return [[int(a), int(b)] for a, b in s]


def rand_osc(rng, fmt, edge, sparse=False):
    """Output scale (FP32 bits) of one output channel, or None for formats without one.  Sparse mode uses
    significands 1 + j * 2^-11 (j odd): with a 2- or 3-term ACC the product then often sits exactly on an FP16
    rounding tie, which is what tells round-to-odd and round-half-even apart."""
    if FORMATS[fmt]['scale'] == 'BLK32':
        return None
    if sparse:
        m = 1.0 + int(rng.choice([1, 3, 5])) * 2.0 ** -11
        return f32_bits(m * 2.0 ** int(rng.integers(-8, 5)) * rng.choice([1, -1]))
    if edge and rng.random() < 0.2:
        return int(rng.choice([0x00000000, 0x80000000, 0x7F800000, 0xFF800000, 0x7FC00000, 0x00000001]))
    return f32_bits(np.exp2(rng.uniform(-12, 4)) * rng.choice([1, -1]))


def rand_codes(rng, fmt, k):
    """k uniformly random element codes of a format (every special encoding occurs)."""
    return rng.integers(0, 1 << ELEMS[FORMATS[fmt]['elem']]['bits'], k)


def sparsify(rng, codes, fmt, qa):
    """Keep 2 or 3 random elements of a row (at non-zero activations qa where possible) and zero the rest (code 0 is +0 in every format); NaN codes among the
    kept ones become the smallest positive code.  For E5M2 rows, one kept element becomes +-Inf with probability
    0.4, so rows with an Inf and no NaN occur (the Inf sign rules of the output scale need them)."""
    elem = FORMATS[fmt]['elem']
    out = np.zeros_like(codes)
    live = np.flatnonzero(np.asarray(qa) != 0)
    pool = live if len(live) >= 3 else np.arange(len(codes))
    idx = rng.choice(pool, int(rng.integers(2, 4)), replace=False)
    out[idx] = [1 if is_nan_code(int(c), elem) else int(c) for c in codes[idx]]
    if elem == 'e5m2' and rng.random() < 0.4:
        out[idx[0]] = int(rng.choice([0x7C, 0xFC]))
    return out


def column_tmax(SA, sb, fmt):
    """Largest block exponent T of one (token, output channel) row: what the operator's pre-scan provides."""
    zero = (0, 0) if FORMATS[fmt]['scale'] == 'BLK16' else 0
    return max(block_scale(fmt, zero, int(SA[b]), sb[b])[1] for b in range(len(SA)))


def pack_codes(codes, fmt):
    """32 element codes -> 256-bit int, element i at bits [b*i, b*i+b)."""
    b = ELEMS[FORMATS[fmt]['elem']]['bits']
    v = 0
    for i, c in enumerate(codes):
        v |= int(c) << (b * i)
    return v


class Beats:
    """Per-beat stimulus lines of one test case (one list per .hex file)."""

    NAMES = ('ctl', 'act', 'wt', 'sw', 'tm', 'osc')

    def __init__(self, tout):
        self.tout = tout
        self.lines = {n: [] for n in self.NAMES}

    def add(self, vld=0, first=0, last=0, act=0, sa=0, wt=0, sw=0, tm=0, osc=0):
        """Append one beat; all-zero arguments give an idle beat."""
        t = self.tout
        self.lines['ctl'].append('%x' % (vld | first << 1 | last << 2))
        self.lines['act'].append('%066x' % (act | sa << 256))
        self.lines['wt'].append('%0*x' % (t * 64, wt))
        self.lines['sw'].append('%0*x' % (t * 4, sw))
        self.lines['tm'].append('%0*x' % ((t * 10 + 3) // 4, tm))
        self.lines['osc'].append('%0*x' % (t * 8, osc))

    def write(self, d):
        """Write <d>/<name>.hex for every stream."""
        for n, ls in self.lines.items():
            with open(os.path.join(d, n + '.hex'), 'w') as fh:
                fh.write('\n'.join(ls) + '\n')


def gen_row(rng, beats, fmt, tout, maxblk, mode, gap):
    """Random operands of one row (one token x TOUT output channels), its beats, and its expected FP16 results.
    mode: 'rand', 'edge' (extreme operands, see the module docstring) or 'sparse' (2-3 non-zero weights per row)."""
    edge, sparse = mode == 'edge', mode == 'sparse'
    nblk = int(rng.integers(1, maxblk + 1))
    k = 32 * nblk
    qa, SA = act_quant(rand_act_bits(rng, k, edge))
    cols = []
    for _c in range(tout):
        codes = rand_codes(rng, fmt, k)
        if sparse:
            codes = sparsify(rng, codes, fmt, qa)
        sb = rand_scales(rng, fmt, nblk, edge)
        osc = rand_osc(rng, fmt, edge, sparse)
        cols.append((codes, sb, osc, column_tmax(SA, sb, fmt)))
    expect = [row_ref(qa, SA, c[0], c[1], fmt, c[2])[0] for c in cols]
    tm = sum(c[3] << (10 * j) for j, c in enumerate(cols))
    osc = sum((c[2] or 0) << (32 * j) for j, c in enumerate(cols))
    for b in range(nblk):
        while rng.random() < gap:
            beats.add()
        act = sum((int(qa[32 * b + i]) & 0xFF) << (8 * i) for i in range(32))
        wt = sum(pack_codes(c[0][32 * b:32 * b + 32], fmt) << (256 * j) for j, c in enumerate(cols))
        sw = sum(sum(v << (8 * i) for i, v in enumerate(c[1][b])) << (16 * j) for j, c in enumerate(cols))
        beats.add(1, int(b == 0), int(b == nblk - 1), act, int(SA[b]), wt, sw, tm, osc)
    return expect


def gen(d, seed, fmt, tout, nrows, maxblk, mode='rand', gap=0.0):
    """Write one test case (see the module docstring) to directory d."""
    os.makedirs(d, exist_ok=True)
    rng = np.random.default_rng(seed)
    beats = Beats(tout)
    expect = [gen_row(rng, beats, fmt, tout, maxblk, mode, gap) for _ in range(nrows)]
    for _ in range(40):
        beats.add()
    beats.write(d)
    nbeats = len(beats.lines['ctl'])
    with open(os.path.join(d, 'cfg.hex'), 'w') as fh:
        fh.write('%08x\n%08x\n%08x\n' % (FORMATS[fmt]['code'], nbeats, nrows))
    with open(os.path.join(d, 'expect.hex'), 'w') as fh:
        for row in expect:
            fh.write(''.join('%04x' % v for v in reversed(row)) + '\n')
    print('gen %s: %s TOUT=%d rows=%d beats=%d' % (d, fmt, tout, nrows, nbeats))


def check(d):
    """Compare out.hex with expect.hex; prints MACCHK PASS / FAIL and returns the exit code."""
    exp = open(os.path.join(d, 'expect.hex')).read().split()
    out = open(os.path.join(d, 'out.hex')).read().split() if os.path.exists(os.path.join(d, 'out.hex')) else []
    if len(out) != len(exp):
        print('MACCHK FAIL %d rows out, %d expected' % (len(out), len(exp)))
        return 1
    bad = [i for i, (o, e) in enumerate(zip(out, exp)) if int(o, 16) != int(e, 16)]
    if not bad:
        print('MACCHK PASS %d rows bit-exact' % len(exp))
        return 0
    print('MACCHK FAIL %d / %d rows differ; first: row %d got %s expect %s'
          % (len(bad), len(exp), bad[0], out[bad[0]], exp[bad[0]]))
    return 1


if __name__ == '__main__':
    a = sys.argv
    if a[1] == 'gen':
        gen(a[2], int(a[3]), a[4], int(a[5]), int(a[6]), int(a[7]),
            a[8] if len(a) > 8 else 'rand', float(a[9]) if len(a) > 9 else 0.0)
    elif a[1] == 'mask':
        print('%04X' % fmt_set_mask(a[2].split(',')))
    else:
        sys.exit(check(a[2]))
