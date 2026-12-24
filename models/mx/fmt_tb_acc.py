"""fmt_tb_acc.py -- test vectors for the row accumulator of the shared format library on its own
(src/operator/common/fmt/fmt_row_acc.v, bench tb/tb_fmt_row_acc.v, run by tb/run_fmt_mac.sh).

The array bench (mx_tb_mac.py) reaches fmt_row_acc only through real weight / activation products, which almost
never produce the bit patterns the rounding logic has to get right.  Here the block results are chosen directly:
  rows come in four shapes (row_blocks):
    tie_odd   one block, P = +-(2^a + 2^(a-10) + 2^(a-11)): exactly half an FP16 ulp above an odd significand,
              so round-half-even must round away from zero
    tie_even  one block, P = +-(2^a + 2^(a-11)): exactly half an ulp above an even significand
    sticky    P = 2^a at T_max plus a small block far below it: ACC is one top bit plus bits that round-to-odd
              drops; with an output scale 1 + 2^-11 the product sits on a tie unless the sticky bit is kept
    sparse    1 .. 3 blocks of 2 or 3 random set bits, T 0 .. 70 below T_max
  osc   FP32 scales with significand 1 + j * 2^-11 (j odd) most of the time -> the scaled product often lands
        exactly on an FP16 rounding tie; otherwise random, and now and then zero / Inf / NaN / subnormal
  flg   usually clear, sometimes random {nan, pinf, ninf}
Expected values: models/mx/mx_mac_ref.py accumulate + row_output (the same functions the array bench uses).

  gen:   python3 fmt_tb_acc.py gen <dir> <seed> <fmt> <nrows>
         writes <dir>/{ctl,blk,row}.hex (one line per beat), cfg.hex = {fmt, beats, rows}, expect.hex
  check: python3 mx_tb_mac.py check <dir>        (same checker as the array bench)
"""
import os
import sys

import numpy as np

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from mx_formats import FORMATS  # noqa: E402
from mx_mac_ref import accumulate, e2base, f32_bits, g_shift, row_output  # noqa: E402

P_BITS = 45                     # width of the P port of fmt_row_acc
SPECIAL_OSC = [0x00000000, 0x80000000, 0x7F800000, 0xFF800000, 0x7FC00000, 0x00000001, 0x00400000]


def sparse_p(rng):
    """A block result with 2 or 3 set bits below 2^40 and a random sign."""
    bits = rng.choice(40, int(rng.integers(2, 4)), replace=False)
    p = sum(1 << int(b) for b in bits)
    return -p if rng.random() < 0.5 else p


def row_blocks(rng):
    """(P, T) of one row and its T_max (the first block carries T_max); the shape is drawn at random."""
    tmax = int(rng.integers(200, 600))
    sign = -1 if rng.random() < 0.5 else 1
    a = int(rng.integers(12, 40))
    r = rng.random()
    if r < 0.25:
        return [(sign * ((1 << a) + (1 << (a - 10)) + (1 << (a - 11))), tmax)], tmax
    if r < 0.4:
        return [(sign * ((1 << a) + (1 << (a - 11))), tmax)], tmax
    if r < 0.6:
        a = int(rng.integers(26, 40))
        dd = int(rng.integers(17, 40))
        b = int(rng.integers(0, 8))
        return [(sign * (1 << a), tmax), (sign * (1 << b), tmax - dd)], tmax
    blocks = [(sparse_p(rng), tmax)]
    for _ in range(int(rng.integers(0, 3))):
        blocks.append((sparse_p(rng), tmax - int(rng.integers(0, 71))))
    return blocks, tmax


def row_osc(rng, fmt):
    """FP32 output scale bits of a row, or None for formats without an output scale."""
    if FORMATS[fmt]['scale'] == 'BLK32':
        return None
    r = rng.random()
    if r < 0.1:
        return int(rng.choice(SPECIAL_OSC))
    sign = rng.choice([1.0, -1.0])
    if r < 0.5:
        return f32_bits(sign * (1.0 + 2.0 ** -11) * 2.0 ** int(rng.integers(-30, 10)))
    if r < 0.8:
        m = 1.0 + int(rng.choice([1, 3, 5, 7])) * 2.0 ** -11
        return f32_bits(sign * m * 2.0 ** int(rng.integers(-30, 10)))
    return f32_bits(sign * np.exp2(rng.uniform(-30, 10)))


def row_flags(rng):
    """Row flags (nan, pinf, ninf) split over the blocks: mostly clear."""
    if rng.random() < 0.85:
        return (False, False, False)
    return tuple(bool(rng.random() < 0.5) for _ in range(3))


def gen(d, seed, fmt, nrows):
    """Write one component test case to directory d."""
    os.makedirs(d, exist_ok=True)
    rng = np.random.default_rng(seed)
    ctl, blk, row, expect = [], [], [], []
    for _ in range(nrows):
        blocks, tmax = row_blocks(rng)
        osc = row_osc(rng, fmt)
        flags = row_flags(rng)
        acc, _ = accumulate(blocks, fmt)
        expect.append(row_output(acc, tmax - e2base(fmt) - g_shift(fmt), flags, osc))
        for i, (p, t) in enumerate(blocks):
            flg = (flags[0] << 2 | flags[1] << 1 | flags[2]) if i == 0 else 0
            ctl.append('%x' % (1 | (i == 0) << 1 | (i == len(blocks) - 1) << 2))
            blk.append('%015x' % ((p & ((1 << P_BITS) - 1)) | t << P_BITS | flg << (P_BITS + 10)))
            row.append('%011x' % (tmax | (osc or 0) << 10))
        for _ in range(int(rng.integers(0, 3))):
            ctl.append('0')
            blk.append('0')
            row.append('0')
    for _ in range(30):
        ctl.append('0')
        blk.append('0')
        row.append('0')
    for name, lines in (('ctl', ctl), ('blk', blk), ('row', row)):
        with open(os.path.join(d, name + '.hex'), 'w') as fh:
            fh.write('\n'.join(lines) + '\n')
    with open(os.path.join(d, 'cfg.hex'), 'w') as fh:
        fh.write('%08x\n%08x\n%08x\n' % (FORMATS[fmt]['code'], len(ctl), nrows))
    with open(os.path.join(d, 'expect.hex'), 'w') as fh:
        fh.write(''.join('%04x\n' % v for v in expect))
    print('gen %s: %s rows=%d beats=%d' % (d, fmt, nrows, len(ctl)))


if __name__ == '__main__':
    gen(sys.argv[2], int(sys.argv[3]), sys.argv[4], int(sys.argv[5]))
