# mx_quant.py -- reference MX (OCP Microscaling v1.0) block quantizers used by the MX operator work.
#
#   A block is 32 consecutive elements along the reduction dimension K (one weight row = one output channel).
#   Each block shares one E8M0 scale byte X (value 2^(X-127)); each element is
#     MXFP4  : FP4 E2M1, values {0, 0.5, 1, 1.5, 2, 3, 4, 6} with a sign bit
#     MXINT8 : 8-bit two's complement with an implicit 2^-6, values q * 2^-6, q in [-128, 127]
#   Shared exponent follows the spec: X = floor(log2(amax)) - emax_elem (emax_elem = 2 for E2M1, 0 for INT8),
#   elements = v / 2^X rounded to nearest-even and saturated to the element range.
#
#   quant_*  returns (codes, scale_bytes) in the packed integer form the hardware reads;
#   dequant_* turns them back into exact float values.  Everything is numpy, no torch needed.
import numpy as np

BLOCK = 32

# FP4 E2M1: code = s<<3 | e<<1 | m ; value table indexed by the low 3 bits
FP4_MAG = np.array([0.0, 0.5, 1.0, 1.5, 2.0, 3.0, 4.0, 6.0], dtype=np.float64)


def _shared_exp(blocks, emax_elem):
    amax = np.abs(blocks).max(axis=-1)
    with np.errstate(divide='ignore'):
        e = np.floor(np.log2(np.where(amax > 0, amax, 1.0))).astype(np.int64)
    e = np.where(amax > 0, e, -127)          # all-zero block: smallest scale (elements are all 0 anyway)
    x = np.clip(e - emax_elem, -127, 127)
    return x


def _blocks(w):
    w = np.asarray(w, dtype=np.float64)
    n, k = w.shape
    assert k % BLOCK == 0, "K must be a multiple of 32"
    return w.reshape(n, k // BLOCK, BLOCK)


def quant_mxfp4(w, rule='floor'):
    """rule='floor': the OCP v1.0 example rule X = floor(log2 amax) - 2 (block max may saturate to 6);
       rule='ceil' : X = ceil(log2(amax / 6)), the smallest scale with no saturation.  Both produce valid
       MXFP4 data (the format only fixes how codes are read, not how the scale is chosen)."""
    b = _blocks(w)
    if rule == 'ceil':
        amax = np.abs(b).max(axis=-1)
        with np.errstate(divide='ignore'):
            x = np.ceil(np.log2(np.where(amax > 0, amax, 6.0) / 6.0)).astype(np.int64)
        x = np.where(amax > 0, x, -127)
        x = np.clip(x, -127, 127)
    else:
        x = _shared_exp(b, 2)
    v = b / np.exp2(x)[..., None]
    mag = np.abs(v)
    # round to nearest representable E2M1 magnitude, ties to even code (even mantissa bit)
    idx = np.searchsorted(FP4_MAG, mag)                     # first table entry >= mag
    idx = np.clip(idx, 0, 7)
    lo = np.clip(idx - 1, 0, 7)
    d_hi = FP4_MAG[idx] - mag
    d_lo = mag - FP4_MAG[lo]
    pick_lo = (d_lo < d_hi) | ((d_lo == d_hi) & (lo % 2 == 0))
    code = np.where(pick_lo, lo, idx)
    code = np.where(mag >= 6.0, 7, code)                    # saturate
    sign = (v < 0) & (code != 0)
    codes = (sign.astype(np.int64) << 3) | code
    return codes.reshape(w.shape[0], -1).astype(np.uint8), (x + 127).astype(np.uint8)


def dequant_mxfp4(codes, scales):
    n, k = codes.shape
    c = codes.reshape(n, k // BLOCK, BLOCK).astype(np.int64)
    mag = FP4_MAG[c & 7]
    val = np.where(c & 8, -mag, mag)
    return (val * np.exp2(scales.astype(np.int64) - 127)[..., None]).reshape(n, k)


def quant_mxint8(w):
    b = _blocks(w)
    x = _shared_exp(b, 0)
    v = b / np.exp2(x)[..., None] * 64.0
    q = np.clip(np.round(v), -128, 127).astype(np.int64)    # np.round = round half to even
    return q.reshape(w.shape[0], -1).astype(np.int8), (x + 127).astype(np.uint8)


def dequant_mxint8(q, scales):
    n, k = q.shape
    c = q.reshape(n, k // BLOCK, BLOCK).astype(np.float64)
    return (c / 64.0 * np.exp2(scales.astype(np.int64) - 127)[..., None]).reshape(n, k)


def quant_int4_g128(w):
    """The existing board INT4 format (per output channel, groups of 128 along K, FP16 scale = amax/7)."""
    w = np.asarray(w, dtype=np.float64)
    n, k = w.shape
    g = w.reshape(n, k // 128, 128)
    s = (np.abs(g).max(axis=-1) / 7.0).astype(np.float16).astype(np.float64)
    s = np.where(s == 0, 1.0, s)
    q = np.clip(np.round(g / s[..., None]), -8, 7)
    return (q * s[..., None]).reshape(n, k)


def _round_float_elem(v, mbits, emin, maxval):
    """Round |v| to a float with `mbits` mantissa bits, min normal exponent `emin` (subnormals below),
    nearest-even, saturating at maxval.  v: float64 array of magnitudes."""
    with np.errstate(divide='ignore'):
        e = np.floor(np.log2(np.where(v > 0, v, 1.0)))
    e = np.maximum(e, emin)
    step = np.exp2(e - mbits)
    r = np.round(v / step) * step                           # np.round: half to even on the scaled value
    return np.minimum(r, maxval)


def quant_mxfp8(w):
    """MXFP8 E4M3 elements (max 448, min normal 2^-6, subnormal step 2^-9) -> exact dequantized values."""
    b = _blocks(w)
    x = _shared_exp(b, 8)
    v = b / np.exp2(x)[..., None]
    r = _round_float_elem(np.abs(v), 3, -6, 448.0)
    return (np.sign(v) * r * np.exp2(x)[..., None]).reshape(np.asarray(w).shape)


def quant_int8_rowwise(w):
    """Plain symmetric INT8, one FP32 scale per row (per output channel for weights, per token for
    activations): scale = amax / 127, round half to even.  The non-MX baseline."""
    w = np.asarray(w, dtype=np.float64)
    s = np.abs(w).max(axis=-1, keepdims=True) / 127.0
    s = np.where(s == 0, 1.0, s)
    return np.clip(np.round(w / s), -127, 127) * s


def fake_quant(w, fmt):
    if fmt == 'int8':
        return quant_int8_rowwise(w)
    if fmt == 'mxfp8':
        return quant_mxfp8(w)
    if fmt == 'mxfp4':
        return dequant_mxfp4(*quant_mxfp4(w))
    if fmt == 'mxfp4c':
        return dequant_mxfp4(*quant_mxfp4(w, 'ceil'))
    if fmt == 'mxint8':
        return dequant_mxint8(*quant_mxint8(w))
    if fmt == 'int4g128':
        return quant_int4_g128(w)
    if fmt == 'fp16':
        return np.asarray(w, dtype=np.float16).astype(np.float64)
    raise ValueError(fmt)


if __name__ == '__main__':
    rng = np.random.default_rng(0)
    w = rng.standard_normal((8, 256))
    for f in ('fp16', 'mxint8', 'mxfp4', 'int4g128'):
        e = fake_quant(w, f) - w
        print(f, 'rel rms err %.5f' % (np.sqrt((e ** 2).mean() / (w ** 2).mean())))
    # spot checks of the code tables
    c, s = quant_mxfp4(np.array([[6.0, -6.0, 0.25, 0.75, 1.25, 5.0, 7.0, -0.2] + [0.0] * 24]))
    print('fp4 codes', c[0, :8], 'scale byte', s)
