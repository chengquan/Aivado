"""mx_mac_ref.py -- bit-exact model of the multiply-accumulate array of the shared format
library (src/operator/common/fmt/fmt_mac_array.v).

The unit computes y[n] = sum_k W[n,k] * x[k] for one output row n.  Activations arrive already quantized to
MXINT8 (qa[k] int8, one E8M0 byte SA per 32 activations, see act_quant in models/mx/mx_gemv_ref.py); weights
are in any format of models/mx/mx_formats.py.  Every step is integer except the final rounding to FP16:

1. Block dot (fmt_block_mac, one 32-element block of one row per beat).  Each element code is read as an exact
   integer qint (value = qint * 2^-F, F per element format); FP8 elements are decoded as mantissa << exponent.
       P = sum_{i<32} qint_i * qa_i                                   (|P| < 2^44, E5M2 worst case)
   NVFP4 blocks are 16 elements, so a 32-element beat holds two: P0 (elements 0..15) and P1 (16..31).
   Special elements (E4M3 NaN; E5M2 NaN, +-Inf) count as 0 in P and raise row flags:
       nan  : a NaN element, or an Inf element times qa = 0
       pinf : an Inf element times a non-zero qa of the same sign;  ninf: opposite sign.

2. Block scale (fmt_block_mac).  Every block leaves as one exact integer P' and one exponent T:
       OCP MX   P' = P,  T = SA + SW                (SW = E8M0 byte; SW = 255 is NaN -> row nan)
       NVFP4    scale byte c (E4M3) -> sm * 2^(se - 9): sm = M or 8 + M, se = 0 or E - 1 (c = 0x7F/0xFF NaN)
                m = min(se0, se1),  P' = P0*sm0 << (se0 - m) + P1*sm1 << (se1 - m),  T = SA + m
       FP8 per channel  P' = P,  T = SA + 127
   so block value = P' * 2^(T - e2base), with e2base = 254 + 6 + F for OCP MX / FP8 per channel and
   127 + 6 + 9 + 1 for NVFP4.

3. Row accumulation (fmt_row_acc).  T_max = max over the row's blocks (the operator provides it before the first
   block),
       ACC = sum_b (P'_b << G) >>> min(T_max - T_b, 63)        (>>> = arithmetic shift, i.e. floor)
   in a 64-bit register, G = 16 (11 for E5M2 elements, so 256 blocks of |P| < 2^44 still fit),
   and the row's value is ACC * 2^e2 with e2 = T_max - e2base - G.

4. Output scale (NVFP4: per-tensor FP32 s2 from a CSR; FP8 per channel: the row's FP32 scale).  ACC is reduced
   to 26 significant bits rounding to odd (dropped bits OR-ed into the LSB), multiplied by the 24-bit
   significand of the scale, and the product rounded once to FP16.  OCP MX formats skip this step.

5. FP16: round to nearest even, overflow -> +-Inf, zero -> +0.  Special results:
       NaN (0x7E00) if nan, or both pinf and ninf, or the scale is NaN, or Inf meets a zero scale / zero ACC;
       otherwise +-Inf (0x7C00 / 0xFC00) if pinf or ninf (sign flipped by a negative scale) or the scale is Inf.

MXFP4 and MXINT8 rows give exactly what the two-format engine (GEMM MX tier src/operator/ops/mx/, reference
models/mx/mx_gemv_ref.py) gives, except that this unit follows the spec on SW = 255 (NaN) where the old engine
read 255 as a number.  The quantizers never produce 255 (X <= 127 + 127 - 1).
"""
import os
import sys

import numpy as np

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from mx_formats import ELEMS, FORMATS, code_sign, is_inf_code, is_nan_code, qint_table  # noqa: E402
from mx_gemv_ref import act_quant, int_to_fp16  # noqa: E402

FP16_NAN, FP16_PINF, FP16_NINF = 0x7E00, 0x7C00, 0xFC00
OSC_BITS = 26                          # significant bits ACC keeps before the output-scale multiply


def g_shift(fmt):
    """Pre-shift G of the row accumulator."""
    return 11 if FORMATS[fmt]['elem'] == 'e5m2' else 16


def e2base(fmt):
    """Exponent offset so that a block's value is P' * 2^(T - e2base)."""
    spec = FORMATS[fmt]
    if spec['scale'] == 'BLK16':
        return 127 + 6 + 9 + 1
    return 254 + 6 + ELEMS[spec['elem']]['F']


# ------------------------------------------------------------------ step 1: block dot
def block_dot(codes, qa, elem):
    """Exact dot of element codes with MXINT8 activations.  Returns (P, nan, pinf, ninf)."""
    codes = np.asarray(codes, dtype=np.int64)
    qa = np.asarray(qa, dtype=np.int64)
    P = int((qint_table(elem)[codes] * qa).sum())
    nan = pinf = ninf = False
    for c, a in zip(codes.tolist(), qa.tolist()):
        if is_nan_code(c, elem):
            nan = True
        elif is_inf_code(c, elem):
            if a == 0:
                nan = True
            elif code_sign(c, elem) == (1 if a < 0 else 0):
                pinf = True
            else:
                ninf = True
    return P, nan, pinf, ninf


# ------------------------------------------------------------------ step 2: block scale
def e4m3_scale(c):
    """E4M3 scale byte -> (signed sm, se, is_nan); value = sm * 2^(se - 9)."""
    s, E, M = (c >> 7) & 1, (c >> 3) & 15, c & 7
    if E == 15 and M == 7:
        return 0, 0, True
    sm, se = (M, 0) if E == 0 else (8 + M, E - 1)
    return (-sm if s else sm), se, False


def block_scale(fmt, P, SA, sbytes):
    """(P', T, nan) of one 32-element block.  P is an int (or (P0, P1) for NVFP4); sbytes the block's scale
    byte(s): one E8M0 byte for OCP MX, two E4M3 bytes for NVFP4, unused for FP8 per channel."""
    wscale = FORMATS[fmt]['scale']
    if wscale == 'BLK32':
        return P, SA + sbytes[0], sbytes[0] == 255
    if wscale == 'CHANNEL':
        return P, SA + 127, False
    (sm0, se0, n0), (sm1, se1, n1) = e4m3_scale(sbytes[0]), e4m3_scale(sbytes[1])
    m = min(se0, se1)
    return (P[0] * sm0 << (se0 - m)) + (P[1] * sm1 << (se1 - m)), SA + m, n0 or n1


# ------------------------------------------------------------------ steps 3-5: row
def accumulate(blocks, fmt):
    """blocks: list of (P', T).  Returns (ACC, T_max) with the 64-bit range checked."""
    tmax = max(t for _, t in blocks)
    G = g_shift(fmt)
    acc = sum((p << G) >> min(tmax - t, 63) for p, t in blocks)
    assert -(1 << 63) <= acc < (1 << 63)
    return acc, tmax


def scale_fields(sbits):
    """FP32 bits -> (sign, 24-bit significand, exponent of its LSB, is_nan, is_inf)."""
    s, e, f = (sbits >> 31) & 1, (sbits >> 23) & 255, sbits & 0x7FFFFF
    if e == 255:
        return s, 0, 0, f != 0, f == 0
    return s, (f | (1 << 23)) if e else f, (e if e else 1) - 127 - 23, False, False


def round_to_odd(m, nbits):
    """Keep the top nbits of a non-negative int, OR-ing every dropped bit into the LSB.  Returns (m', shift)."""
    sh = max(m.bit_length() - nbits, 0)
    if sh == 0:
        return m, 0
    return (m >> sh) | (1 if m & ((1 << sh) - 1) else 0), sh


def row_output(acc, e2, flags, sbits=None):
    """FP16 bits of one row from ACC * 2^e2, the row flags (nan, pinf, ninf) and an optional FP32 scale."""
    nan, pinf, ninf = flags
    if sbits is None:
        if nan or (pinf and ninf):
            return FP16_NAN
        if pinf or ninf:
            return FP16_PINF if pinf else FP16_NINF
        return int_to_fp16(acc, e2)
    ss, ms, es, snan, sinf = scale_fields(sbits)
    if nan or (pinf and ninf) or snan:
        return FP16_NAN
    if pinf or ninf:
        if ms == 0 and not sinf:
            return FP16_NAN
        return FP16_PINF if (pinf ^ bool(ss)) else FP16_NINF
    if sinf:
        if acc == 0:
            return FP16_NAN
        return FP16_PINF if ((acc > 0) ^ bool(ss)) else FP16_NINF
    m, sh = round_to_odd(abs(acc), OSC_BITS)
    prod = m * ms
    neg = (acc < 0) ^ bool(ss)
    return int_to_fp16(-prod if neg else prod, e2 + sh + es)


def row_ref(qa, SA, codes, sbytes, fmt, sbits=None):
    """One output row: qa (K int), SA (K/32 bytes), codes (K), sbytes per 32-block list (see block_scale)."""
    elem = FORMATS[fmt]['elem']
    wscale = FORMATS[fmt]['scale']
    nb = len(qa) // 32
    blocks, flags = [], [False, False, False]
    for b in range(nb):
        sl = slice(32 * b, 32 * b + 32)
        if wscale == 'BLK16':
            r0 = block_dot(codes[32 * b:32 * b + 16], qa[32 * b:32 * b + 16], elem)
            r1 = block_dot(codes[32 * b + 16:32 * b + 32], qa[32 * b + 16:32 * b + 32], elem)
            P = (r0[0], r1[0])
            f = (r0[1] or r1[1], r0[2] or r1[2], r0[3] or r1[3])
        else:
            P, *f = block_dot(codes[sl], qa[sl], elem)
        p2, t, snan = block_scale(fmt, P, int(SA[b]), sbytes[b])
        blocks.append((p2, t))
        flags = [flags[0] or f[0] or snan, flags[1] or f[1], flags[2] or f[2]]
    acc, tmax = accumulate(blocks, fmt)
    return row_output(acc, tmax - e2base(fmt) - g_shift(fmt), flags, sbits), acc, tmax


# ------------------------------------------------------------------ weights of a whole matrix
def block_scale_bytes(w, fmt):
    """Per-32-block scale bytes of a quantized weight dict (see quantize): list of lists."""
    wscale = FORMATS[fmt]['scale']
    n, k = w['codes'].shape
    if wscale == 'BLK32':
        return [[[int(w['scales'][r, b])] for b in range(k // 32)] for r in range(n)]
    if wscale == 'BLK16':
        return [[[int(w['scales'][r, 2 * b]), int(w['scales'][r, 2 * b + 1])] for b in range(k // 32)]
                for r in range(n)]
    return [[[] for _ in range(k // 32)] for _ in range(n)]


def gemv_ref(xbits, w, fmt):
    """y = W x for FP16 activation bits xbits and a weight dict w with keys
    codes (N x K), scales (OCP MX: N x K/32 E8M0; NVFP4: N x K/16 E4M3), s2_bits (NVFP4 FP32 bits),
    rscale_bits (FP8 per channel: N FP32 bits).  Returns FP16 bits (uint16, N)."""
    qa, SA = act_quant(xbits)
    sb = block_scale_bytes(w, fmt)
    wscale = FORMATS[fmt]['scale']
    out = np.zeros(w['codes'].shape[0], dtype=np.uint16)
    for r in range(len(out)):
        sbits = w['s2_bits'] if wscale == 'BLK16' else int(w['rscale_bits'][r]) if wscale == 'CHANNEL' else None
        out[r] = row_ref(qa, SA, w['codes'][r], sb[r], fmt, sbits)[0]
    return out


def f32_bits(v):
    """float -> FP32 bit pattern (int)."""
    return int(np.asarray(v, dtype=np.float32).view(np.uint32))


def quantize(W, fmt, scale='CHANNEL'):
    """Quantize a float weight matrix into the weight dict gemv_ref takes (scale: CHANNEL or TENSOR, FP8 only)."""
    import mx_formats as mf
    wscale = FORMATS[fmt]['scale']
    if wscale == 'BLK32':
        codes, scales = mf.quant_mx(W, fmt)
        return dict(codes=codes, scales=scales)
    if wscale == 'BLK16':
        codes, scodes, s2 = mf.quant_nvfp4(W)
        return dict(codes=codes, scales=scodes, s2_bits=f32_bits(s2))
    codes, rs = mf.quant_fp8(W, fmt, scale)
    return dict(codes=codes, rscale_bits=np.array([f32_bits(v) for v in rs], dtype=np.int64))


def dequantize(w, fmt):
    """Exact float weights of a weight dict."""
    import mx_formats as mf
    wscale = FORMATS[fmt]['scale']
    if wscale == 'BLK32':
        return mf.dequant_mx(w['codes'], w['scales'], fmt)
    if wscale == 'BLK16':
        s2 = float(np.uint32(w['s2_bits']).view(np.float32))
        return mf.dequant_nvfp4(w['codes'], w['scales'], s2)
    rs = np.array(w['rscale_bits'], dtype=np.uint32).view(np.float32).astype(np.float64)
    return mf.dequant_fp8(w['codes'], rs, fmt)


# ------------------------------------------------------------------ self check
def _check_legacy(rng):
    """MXFP4 / MXINT8 rows equal the two-format reference bit for bit."""
    from mx_gemv_ref import gemv_ref as gemv_old
    for fmt in ('MXFP4', 'MXINT8'):
        for K in (64, 896):
            codes = rng.integers(0, 16 if fmt == 'MXFP4' else 256, (16, K))
            scales = rng.integers(90, 160, (16, K // 32)).astype(np.uint8)
            x = (rng.standard_normal(K) * rng.choice([0.01, 1, 30], K)).astype(np.float16).view(np.uint16)
            old = gemv_old(x, codes if fmt == 'MXFP4' else codes.astype(np.uint8).view(np.int8), scales, fmt.lower())
            new = gemv_ref(x, dict(codes=codes, scales=scales), fmt)
            assert np.array_equal(old, new), (fmt, K)
    print('mxfp4 / mxint8: identical to mx_gemv_ref.gemv_ref')


def _check_accuracy(rng):
    """Every format: |y - exact(quantized operands)| within FP16 rounding plus the alignment truncation."""
    for fmt in FORMATS:
        K, N = 896, 32
        W = rng.standard_normal((N, K)) * 0.05
        x = (rng.standard_normal(K) * rng.choice([0.01, 1, 30], K)).astype(np.float16)
        w = quantize(W, fmt)
        y = gemv_ref(x.view(np.uint16), w, fmt).view(np.float16).astype(np.float64)
        qa, SA = act_quant(x.view(np.uint16))
        xq = qa * np.exp2(np.repeat(SA, 32) - 127.0 - 6)
        exact = dequantize(w, fmt) @ xq
        rel = np.abs(y - exact) / (np.abs(exact) + 1e-3 * np.abs(exact).max())
        print('%-10s max rel err vs exact %.2e' % (fmt, rel.max()))
        assert rel.max() < 2e-3, fmt


if __name__ == '__main__':
    r = np.random.default_rng(1)
    _check_legacy(r)
    _check_accuracy(r)
    print('mx_mac_ref self check passed')
