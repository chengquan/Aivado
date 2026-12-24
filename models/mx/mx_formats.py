"""mx_formats.py -- element codecs and weight quantizers for the low-precision weight formats of the shared format
library src/operator/common/fmt/.

Names and numbers follow src/operator/common/fmt/acc_fmt.vh: ACC_FMT maps a format name to its hardware code
(the `fmt` input of the fmt_* modules, the bit position in a WT_FMT_SET mask), WT_SCALE maps a weight-scale kind to
its code.  models/dse.py and gui/ops_builtin.json refer to formats by these names; check_vh() compares the two
tables with the Verilog header.

Weight formats the library computes with (FORMATS; a weight spec is 'NAME' or 'NAME/SCALE'):

  name         element  block  block scale           output scale          default WT_SCALE   definition
  MXINT8       INT8      32    E8M0 (2^(X-127))      -                     BLK32              OCP MX v1.0 sec. 5
  MXFP8_E4M3   E4M3      32    E8M0                  -                     BLK32              OCP MX v1.0 sec. 5
  MXFP8_E5M2   E5M2      32    E8M0                  -                     BLK32              OCP MX v1.0 sec. 5
  MXFP6_E3M2   E3M2      32    E8M0                  -                     BLK32              OCP MX v1.0 sec. 5
  MXFP6_E2M3   E2M3      32    E8M0                  -                     BLK32              OCP MX v1.0 sec. 5
  MXFP4        E2M1      32    E8M0                  -                     BLK32              OCP MX v1.0 sec. 5
  NVFP4        E2M1      16    E4M3 (real multiply)  FP32 per tensor       BLK16              NVIDIA NVFP4
  FP8_E4M3     E4M3      -     -                     FP32 per output row   CHANNEL (or TENSOR) per-channel FP8
  FP8_E5M2     E5M2      -     -                     FP32 per output row   CHANNEL (or TENSOR) same, E5M2

  'FP8_E4M3/TENSOR' is the same hardware path with one scale for the whole tensor (every row gets the same value).

Element encodings, checked against the OCP MX v1.0 text (sec. 5.3):
  E2M1 bias 1, no Inf/NaN, max 6;     E2M3 bias 1, no Inf/NaN, max 7.5;   E3M2 bias 3, no Inf/NaN, max 28;
  E4M3 bias 7, NaN = S.1111.111, no Inf, max 448;   E5M2 bias 15, Inf = S.11111.00, NaN = S.11111.{01,10,11},
  max 57344;  INT8 two's complement times 2^-6.
  normal value = (-1)^S 2^(E-bias) (1 + M/2^m), subnormal (E = 0) = (-1)^S 2^(1-bias) (M/2^m).

Every element is also an exact integer: value = qint(code) * 2^-F, F given by ELEMS[...]['F'].  The hardware works
on these integers (models/mx/mx_mac_ref.py); the quantizers here return codes plus scales, and dequant_* turns
them back into exact float values.

Quantization rules:
  OCP MX: X = floor(log2(amax_block)) - emax_elem (sec. 6.3), elements = v / 2^X rounded to nearest even and
          clamped to the element's largest finite value (the SAT conversion for FP8).
  NVFP4:  ModelOpt's NVFP4QTensor: s2 = amax_tensor / (6 * 448) (FP32); per 16-block s_b = amax_b / (6 * s2),
          clamped to [2^-9, 448] and rounded to E4M3 (an all-zero block gets 1.0); elements x * 1/(e4m3(s_b) * s2)
          rounded to nearest even E2M1 with saturation at 6.
  FP8:    s_row = amax_row / max_elem (FP32; amax of the whole tensor for TENSOR), elements = w / s_row rounded
          to nearest even, SAT.
"""
import os
import re

import numpy as np

# ------------------------------------------------------------------ names and codes (= common/fmt/acc_fmt.vh)
ACC_FMT = {
    'INT4': 0, 'INT8': 1, 'FP16': 2, 'BF16': 3, 'FP8_E4M3': 4, 'FP8_E5M2': 5, 'FP20': 6,
    'MXINT8': 7, 'MXFP8_E4M3': 8, 'MXFP8_E5M2': 9, 'MXFP6_E3M2': 10, 'MXFP6_E2M3': 11, 'MXFP4': 12, 'NVFP4': 13,
}
WT_SCALE = {'NONE': 0, 'TENSOR': 1, 'CHANNEL': 2, 'BLK32': 3, 'BLK16': 4, 'GRP': 5}

# ------------------------------------------------------------------ element formats
ELEMS = {
    'e2m1': dict(ebits=2, mbits=1, bias=1, F=1, emax=2, nan=None, inf=None, bits=4),
    'e2m3': dict(ebits=2, mbits=3, bias=1, F=3, emax=2, nan=None, inf=None, bits=6),
    'e3m2': dict(ebits=3, mbits=2, bias=3, F=4, emax=4, nan=None, inf=None, bits=6),
    'e4m3': dict(ebits=4, mbits=3, bias=7, F=9, emax=8, nan='e4m3', inf=None, bits=8),
    'e5m2': dict(ebits=5, mbits=2, bias=15, F=16, emax=15, nan='e5m2', inf='e5m2', bits=8),
    'int8': dict(ebits=0, mbits=7, bias=0, F=6, emax=0, nan=None, inf=None, bits=8),
}


def _fmt(name, elem, block, scale):
    """One FORMATS entry: hardware code, element format, block size, default WT_SCALE."""
    return dict(code=ACC_FMT[name], elem=elem, block=block, scale=scale)


FORMATS = {
    'MXINT8':     _fmt('MXINT8', 'int8', 32, 'BLK32'),
    'MXFP8_E4M3': _fmt('MXFP8_E4M3', 'e4m3', 32, 'BLK32'),
    'MXFP8_E5M2': _fmt('MXFP8_E5M2', 'e5m2', 32, 'BLK32'),
    'MXFP6_E3M2': _fmt('MXFP6_E3M2', 'e3m2', 32, 'BLK32'),
    'MXFP6_E2M3': _fmt('MXFP6_E2M3', 'e2m3', 32, 'BLK32'),
    'MXFP4':      _fmt('MXFP4', 'e2m1', 32, 'BLK32'),
    'NVFP4':      _fmt('NVFP4', 'e2m1', 16, 'BLK16'),
    'FP8_E4M3':   _fmt('FP8_E4M3', 'e4m3', None, 'CHANNEL'),
    'FP8_E5M2':   _fmt('FP8_E5M2', 'e5m2', None, 'CHANNEL'),
}


def split_spec(spec):
    """'NAME' or 'NAME/SCALE' -> (format name, WT_SCALE name); the scale defaults to the format's own."""
    name, _, scale = spec.partition('/')
    scale = scale or FORMATS[name]['scale']
    allowed = ('CHANNEL', 'TENSOR') if FORMATS[name]['scale'] == 'CHANNEL' else (FORMATS[name]['scale'],)
    assert scale in allowed, (spec, 'scale must be one of', allowed)
    return name, scale


def fmt_set_mask(names):
    """WT_FMT_SET bit mask of a list of format names (bit ACC_FMT[name])."""
    return sum(1 << ACC_FMT[n] for n in set(names))


def check_vh(path=None):
    """Compare ACC_FMT / WT_SCALE with the localparams of acc_fmt.vh; raises AssertionError on a mismatch."""
    path = path or os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', '..', 'src', 'operator',
                                'common', 'fmt', 'acc_fmt.vh')
    text = open(path, encoding='utf-8').read()
    found = {m.group(1): int(m.group(2)) for m in re.finditer(r'\bACC_FMT_(\w+)\s*=\s*\d+\'d(\d+)', text)}
    assert found == ACC_FMT, (found, ACC_FMT)
    found = {m.group(1): int(m.group(2)) for m in re.finditer(r'\bWT_SCALE_(\w+)\s*=\s*\d+\'d(\d+)', text)}
    assert found == WT_SCALE, (found, WT_SCALE)


E4M3_MAX = 448.0
E2M1_MAX = 6.0


def elem_bits(fmt):
    """Bits per stored element of a weight format."""
    return ELEMS[FORMATS[fmt]['elem']]['bits']


def _float_code_fields(code, e):
    """(S, E, M) fields of a float element code."""
    s = (code >> (e['ebits'] + e['mbits'])) & 1
    E = (code >> e['mbits']) & ((1 << e['ebits']) - 1)
    M = code & ((1 << e['mbits']) - 1)
    return s, E, M


def is_nan_code(code, elem):
    """True for the NaN encodings of E4M3 / E5M2 (the other elements have none)."""
    e = ELEMS[elem]
    if e['nan'] is None:
        return False
    s, E, M = _float_code_fields(code, e)
    full = (1 << e['ebits']) - 1
    if elem == 'e4m3':
        return E == full and M == (1 << e['mbits']) - 1
    return E == full and M != 0


def is_inf_code(code, elem):
    """True for the Inf encodings (E5M2 only)."""
    e = ELEMS[elem]
    if e['inf'] is None:
        return False
    s, E, M = _float_code_fields(code, e)
    return E == (1 << e['ebits']) - 1 and M == 0


def code_sign(code, elem):
    """Sign bit of an element code (INT8: bit 7)."""
    return (code >> (ELEMS[elem]['bits'] - 1)) & 1


def qint(code, elem):
    """Exact integer value of one element: value = qint * 2^-F.  NaN / Inf codes return 0 (handled as flags)."""
    e = ELEMS[elem]
    if elem == 'int8':
        return code - 256 if code >= 128 else code
    if is_nan_code(code, elem) or is_inf_code(code, elem):
        return 0
    s, E, M = _float_code_fields(code, e)
    mag = M if E == 0 else ((1 << e['mbits']) + M) << (E - 1)
    return -mag if s else mag


def qint_table(elem):
    """qint for every code of an element format, as an int64 array indexed by code."""
    return np.array([qint(c, elem) for c in range(1 << ELEMS[elem]['bits'])], dtype=np.int64)


def value_table(elem):
    """Float value of every code (NaN / +-Inf where the format has them)."""
    e = ELEMS[elem]
    v = qint_table(elem).astype(np.float64) * 2.0 ** -e['F']
    for c in range(1 << e['bits']):
        if is_nan_code(c, elem):
            v[c] = np.nan
        elif is_inf_code(c, elem):
            v[c] = -np.inf if code_sign(c, elem) else np.inf
    return v


def max_finite(elem):
    """Largest finite positive value of an element format (INT8: 127/64, not the |-128| = 2 code)."""
    v = value_table(elem)
    return float(np.nanmax(np.where(np.isinf(v), np.nan, v)))


# ------------------------------------------------------------------ round to nearest even, saturating
def _positive_codes(elem):
    """Non-negative finite codes sorted by value, and their values (sign bit clear)."""
    e = ELEMS[elem]
    v = value_table(elem)
    half = 1 << (e['bits'] - 1)
    codes = [c for c in range(half) if np.isfinite(v[c])]
    codes.sort(key=lambda c: v[c])
    return np.array(codes, dtype=np.int64), v[codes]


def encode_rne(x, elem):
    """Round float array x to the nearest code of a float element format, ties to the even code (even mantissa
    LSB), saturating to the largest finite value (OCP SAT conversion).  Returns int64 codes."""
    if elem == 'int8':
        q = np.clip(np.round(np.asarray(x, dtype=np.float64) * 64.0), -128, 127).astype(np.int64)
        return q & 0xFF
    e = ELEMS[elem]
    codes, vals = _positive_codes(elem)
    mag = np.abs(np.asarray(x, dtype=np.float64))
    hi = np.clip(np.searchsorted(vals, mag), 0, len(vals) - 1)
    lo = np.clip(hi - 1, 0, len(vals) - 1)
    d_hi, d_lo = vals[hi] - mag, mag - vals[lo]
    tie_even_lo = (d_lo == d_hi) & ((codes[lo] & 1) == 0)
    idx = np.where((d_lo < d_hi) | tie_even_lo, lo, hi)
    idx = np.where(mag >= vals[-1], len(vals) - 1, idx)
    c = codes[idx]
    neg = (np.asarray(x) < 0) & (c != 0)
    return c | (neg.astype(np.int64) << (e['bits'] - 1))


def decode(codes, elem):
    """Element codes -> float values."""
    return value_table(elem)[np.asarray(codes, dtype=np.int64)]


# ------------------------------------------------------------------ quantizers
def _blocks(w, bs):
    """View an N x K matrix as N x K/bs x bs blocks along K."""
    w = np.asarray(w, dtype=np.float64)
    n, k = w.shape
    assert k % bs == 0, 'K must be a multiple of the block size %d' % bs
    return w.reshape(n, k // bs, bs)


def quant_mx(w, fmt):
    """OCP MX quantization of a weight matrix (rows = output channels, blocks of 32 along K).
    Returns (codes int64 N x K, scale bytes uint8 N x K/32)."""
    elem = FORMATS[fmt]['elem']
    b = _blocks(w, 32)
    amax = np.abs(b).max(axis=-1)
    with np.errstate(divide='ignore'):
        e = np.floor(np.log2(np.where(amax > 0, amax, 1.0))).astype(np.int64)
    x = np.clip(np.where(amax > 0, e - ELEMS[elem]['emax'], -127), -127, 127)
    codes = encode_rne(b / np.exp2(x)[..., None], elem)
    return codes.reshape(np.asarray(w).shape), (x + 127).astype(np.uint8)


def dequant_mx(codes, scales, fmt):
    """Exact float values of MX-coded weights."""
    elem = FORMATS[fmt]['elem']
    n, k = codes.shape
    v = decode(codes, elem).reshape(n, k // 32, 32)
    return (v * np.exp2(scales.astype(np.int64) - 127)[..., None]).reshape(n, k)


def f32(x):
    """Round to IEEE single precision (the precision ModelOpt computes NVFP4 scales in)."""
    return np.asarray(x, dtype=np.float32).astype(np.float64)


def quant_nvfp4(w):
    """NVFP4 quantization (ModelOpt NVFP4QTensor.quantize, dynamic path).
    Returns (codes int64 N x K, block scale codes int64 N x K/16 (E4M3), per-tensor scale s2 as FP32 float)."""
    w = np.asarray(w, dtype=np.float64)
    s2 = float(f32(f32(np.abs(w).max()) / f32(E2M1_MAX * E4M3_MAX)))
    if s2 == 0.0:
        s2 = 1.0
    b = _blocks(w, 16)
    sb = f32(f32(np.abs(b).max(axis=-1)) / f32(E2M1_MAX * s2))
    sb = np.where(sb == 0, 1.0, sb)
    scode = encode_rne(np.clip(sb, 2.0 ** -9, E4M3_MAX), 'e4m3')
    inv = f32(1.0 / f32(decode(scode, 'e4m3') * s2))
    codes = encode_rne(f32(b * inv[..., None]), 'e2m1')
    return codes.reshape(w.shape), scode, s2


def dequant_nvfp4(codes, scodes, s2):
    """Exact float values of NVFP4-coded weights: e2m1 * e4m3(block scale) * s2."""
    n, k = codes.shape
    v = decode(codes, 'e2m1').reshape(n, k // 16, 16)
    return (v * decode(scodes, 'e4m3')[..., None] * s2).reshape(n, k)


def quant_fp8(w, fmt, scale='CHANNEL'):
    """FP8 with one FP32 scale per output row (scale='CHANNEL') or one for the whole tensor ('TENSOR').
    Returns (codes int64 N x K, row scales float64 N, each exactly an FP32 value)."""
    elem = FORMATS[fmt]['elem']
    w = np.asarray(w, dtype=np.float64)
    amax = np.abs(w).max(axis=1) if scale == 'CHANNEL' else np.full(w.shape[0], np.abs(w).max())
    s = f32(amax / max_finite(elem))
    s = np.where(s == 0, 1.0, s)
    return encode_rne(w / s[:, None], elem), s


def dequant_fp8(codes, rscale, fmt):
    """Exact float values of FP8 row-scaled weights."""
    return decode(codes, FORMATS[fmt]['elem']) * np.asarray(rscale)[:, None]


def fake_quant(w, spec):
    """Quantize then dequantize (float64), for accuracy studies; spec is 'NAME' or 'NAME/SCALE'."""
    fmt, scale = split_spec(spec)
    if scale == 'BLK32':
        return dequant_mx(*quant_mx(w, fmt), fmt)
    if scale == 'BLK16':
        return dequant_nvfp4(*quant_nvfp4(w))
    return dequant_fp8(*quant_fp8(w, fmt, scale), fmt)


# ------------------------------------------------------------------ self check
def _self_check():
    """Spot values against the OCP tables, RNE tie behaviour, quantization error per format, acc_fmt.vh match."""
    tab = {elem: max_finite(elem) for elem in ELEMS}
    want = {'e2m1': 6.0, 'e2m3': 7.5, 'e3m2': 28.0, 'e4m3': 448.0, 'e5m2': 57344.0, 'int8': 127 / 64}
    assert tab == want, tab
    assert value_table('e4m3')[0x01] == 2.0 ** -9 and value_table('e4m3')[0x08] == 2.0 ** -6
    assert value_table('e5m2')[0x01] == 2.0 ** -16 and value_table('e5m2')[0x04] == 2.0 ** -14
    assert value_table('e3m2')[0x01] == 2.0 ** -4 and value_table('e2m3')[0x01] == 2.0 ** -3
    assert np.isnan(value_table('e4m3')[0x7F]) and np.isinf(value_table('e5m2')[0x7C])
    assert [is_nan_code(c, 'e5m2') for c in (0x7D, 0x7E, 0x7F)] == [True] * 3
    for elem in ('e2m1', 'e2m3', 'e3m2', 'e4m3', 'e5m2'):
        codes, vals = _positive_codes(elem)
        assert np.array_equal(encode_rne(vals, elem), codes)
        mid = (vals[1:] + vals[:-1]) / 2
        r = encode_rne(mid, elem)
        assert np.all((r & 1) == 0), elem                      # ties go to the even code
    rng = np.random.default_rng(0)
    w = rng.standard_normal((16, 256)) * 0.05
    for spec in list(FORMATS) + ['FP8_E4M3/TENSOR', 'FP8_E5M2/TENSOR']:
        e = fake_quant(w, spec) - w
        print('%-16s rel rms err %.4f' % (spec, np.sqrt((e ** 2).mean() / (w ** 2).mean())))
    if os.path.exists(os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', '..', 'src', 'operator',
                                   'common', 'fmt', 'acc_fmt.vh')):
        check_vh()
        print('ACC_FMT / WT_SCALE match acc_fmt.vh')
    print('mx_formats self check passed')


if __name__ == '__main__':
    _self_check()
