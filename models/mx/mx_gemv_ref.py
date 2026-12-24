# mx_gemv_ref.py -- bit-exact reference of the MX matrix-vector operator ("MXV"), version 1.
#
#   y[n] = sum_k W[n,k] * x[k]
#     W: N x K weights stored in DRAM as MXFP4 or MXINT8 (blocks of 32 along K, one E8M0 scale per block)
#     x: K activations stored in DRAM as FP16; the operator quantizes them to MXINT8 while loading
#     y: N outputs written to DRAM as FP16
#
#   The hardware computes exactly what this file computes; every truncation and rounding is spelled out.
#
#   1. Activation quantization (OCP MX v1.0 MXINT8, from FP16), per block b of 32 activations:
#        sig_i = (e_i != 0 ? 1024 + f_i : f_i),  ee_i = max(e_i, 1)          (e_i: biased exponent, 31 not special)
#        L_i   = floor(log2 |x_i|) = (e_i != 0 ? e_i - 15 : msb(f_i) - 24);   zero elements have no L
#        Xa_b  = max_i L_i  (shared exponent; all-zero block: Xa_b = -127)
#        r_i   = Xa_b + 19 - ee_i;   m_i = r_i <= 0 ? sig_i << -r_i : RNE(sig_i / 2^r_i)
#        qa_i  = sign_i ? -min(m_i, 128) : min(m_i, 127)        so x_i ~= qa_i * 2^(Xa_b - 6)
#   2. Weight elements as integers qw_i:  MXFP4  qw = +/-{0,1,2,3,4,6,8,12}, w = qw * 2^-1  (FW = 1)
#                                         MXINT8 qw = int8,                  w = qw * 2^-6  (FW = 6)
#      weight block scale byte SW_b (E8M0): 2^(SW_b - 127); 255 is NOT treated as NaN.
#   3. Block product (exact integer): P_b = sum_{i in b} qw_i * qa_i            |P_b| < 2^20
#   4. Row accumulation in one 48-bit fixed-point accumulator:
#        T_b = SA_b + SW_b   (SA_b = Xa_b + 127, the activation scale as an E8M0 byte)
#        T_max = max over the row's blocks,  d_b = T_max - T_b
#        ACC = sum_b ( (P_b << G) >>> min(d_b, 63) )    G = 16, >>> = arithmetic shift right (floor)
#      so y ~= ACC * 2^(T_max - 254 - 6 - FW - G).    |ACC| < 2^44 for K <= 8192.
#   5. ACC -> FP16, round to nearest even, overflow -> +/-Inf, ACC == 0 -> +0.
#
#   Weight stream layout in DRAM (rows contiguous, row stride = (SB + DB) * 32 bytes):
#      SB = ceil(K / 1024) scale beats: byte j of scale beat s = SW of block 32*s + j (unused bytes = 0)
#      DB data beats: MXFP4 K/64 beats, element i of a beat in bits [4i+3:4i] (code = s<<3 | e<<1 | m)
#                     MXINT8 K/32 beats, element i in bits [8i+7:8i]
#   NVFP4 (B6; the GEMM MX tier built with NVFP4 in WT_FMT_SET; arithmetic in models/mx/mx_mac_ref.py, not here):
#      SB = ceil(K / 512) scale beats: byte j of scale beat s = E4M3 scale of 16-element block 32*s + j (unused bytes = 0),
#      DB = K/64 data beats laid out like MXFP4; the FP32 tensor scale is a CSR (OUT_SCALE), not in the stream.
#   MXFP6 E2M3 (B6-3; built with MXFP6 in WT_FMT_SET; arithmetic in models/mx/mx_mac_ref.py): scale beats as MXFP4,
#      DB = 3K/128 data beats: element j of the row's data in bits [6j+5:6j] of the data bytes taken as one little-endian
#      bit string (code = s<<5 | e<<3 | m), so 128 elements = 4 blocks fill 3 beats exactly; K must be a multiple of 128.
#   FP8 E4M3 per channel ('fp8'; built with FP8 in WT_FMT_SET; arithmetic in mx_mac_ref.py): one scale beat whose bytes 0..3
#      are the row's FP32 scale (little-endian, other bytes 0), then K/32 data beats of one byte per element (code s.eeee.mmm).
#   MXFP8 E4M3 / E5M2 ('mxfp8_e4m3' / 'mxfp8_e5m2'; arithmetic in mx_mac_ref.py): scale beats as MXINT8, data beats one byte
#      per element as MXINT8.
#   A beat is 256 bits = 32 bytes, little-endian (bit 0 = bit 0 of byte 0).  K must be a multiple of 64.
import numpy as np

G = 16
FP4_Q = np.array([0, 1, 2, 3, 4, 6, 8, 12], dtype=np.int64)
FW = {'mxfp4': 1, 'mxint8': 6}


def _rne_shift(v, r):
    """round-to-nearest-even of v / 2^r for non-negative int arrays v and r >= 1 (elementwise)."""
    q = v >> r
    rem = v - (q << r)
    half = np.left_shift(np.int64(1), r - 1)
    up = (rem > half) | ((rem == half) & ((q & 1) == 1))
    return q + up


def act_quant(xbits):
    """xbits: FP16 bit patterns, length K (multiple of 32) -> (qa int64[K], SA int64[K/32] E8M0 bytes)."""
    x = np.asarray(xbits, dtype=np.int64)
    s = (x >> 15) & 1
    e = (x >> 10) & 31
    f = x & 1023
    sig = np.where(e != 0, 1024 + f, f)
    ee = np.maximum(e, 1)
    msb = np.where(f > 0, np.floor(np.log2(np.maximum(f, 1))).astype(np.int64), 0)
    L = np.where(e != 0, e - 15, np.where(f != 0, msb - 24, -1000))
    Xa = L.reshape(-1, 32).max(axis=1)
    Xa = np.where(Xa == -1000, -127, Xa)
    r = np.repeat(Xa, 32) + 19 - ee
    rr = np.clip(r, 1, 62)
    m = np.where(r <= 0, sig << np.clip(-r, 0, 62), _rne_shift(sig, rr))
    m = np.where(r > 40, 0, m)
    qa = np.where(s == 1, -np.minimum(m, 128), np.minimum(m, 127))
    return qa, Xa + 127


def weight_q(codes, fmt):
    c = np.asarray(codes).astype(np.int64)
    if fmt == 'mxfp4':
        q = FP4_Q[c & 7]
        return np.where(c & 8, -q, q)
    if fmt == 'mxint8':
        return np.asarray(codes).astype(np.int8).astype(np.int64)
    raise ValueError(fmt)


def int_to_fp16(acc, e2):
    """Round acc * 2^e2 (acc: python int, e2: int) to FP16 bits, nearest-even, overflow -> Inf."""
    if acc == 0:
        return 0
    sign = 0x8000 if acc < 0 else 0
    m = -acc if acc < 0 else acc
    nb = m.bit_length()
    u = nb - 1 + e2                       # unbiased exponent of the leading bit
    drop = nb - 11 if u >= -14 else -24 - e2   # bits to drop: keep 11 significant bits, or units of 2^-24
    if drop > 0:
        q, rem = m >> drop, m & ((1 << drop) - 1)
        half = 1 << (drop - 1)
        if rem > half or (rem == half and (q & 1)):
            q += 1
    else:
        q = m << (-drop)
    lsb_exp = e2 + drop                   # value = q * 2^lsb_exp
    if q >= 2048:                         # rounding carried out of 11 bits
        q >>= 1
        lsb_exp += 1
    if q < 1024:                          # subnormal (lsb_exp is -24)
        return sign | q
    be = lsb_exp + 10 + 15                # biased exponent of the leading bit
    if be >= 31:
        return sign | 0x7C00
    return sign | (be << 10) | (q - 1024)


def gemv_ref(xbits, codes, scales, fmt, return_acc=False):
    """codes: N x K element codes (nibble codes for mxfp4, int8 for mxint8); scales: N x K/32 E8M0 bytes."""
    qa, SA = act_quant(xbits)
    qw = weight_q(codes, fmt)
    n, k = qw.shape
    nb = k // 32
    P = (qw.reshape(n, nb, 32) * qa.reshape(1, nb, 32)).sum(axis=2)
    T = SA[None, :] + np.asarray(scales, dtype=np.int64)
    Tmax = T.max(axis=1)
    out = np.zeros(n, dtype=np.uint16)
    accs = []
    for r in range(n):
        acc = 0
        for b in range(nb):
            acc += (int(P[r, b]) << G) >> min(int(Tmax[r] - T[r, b]), 63)
        assert -(1 << 47) <= acc < (1 << 47)
        accs.append((acc, int(Tmax[r])))
        out[r] = int_to_fp16(acc, int(Tmax[r]) - 254 - 6 - FW[fmt] - G)
    return (out, accs) if return_acc else out


def scale_beats(k, fmt):
    """Scale beats at the start of a row: one byte per 32-block (OCP MX) or per 16-block (NVFP4), 32 bytes a beat."""
    if fmt == 'fp8':                                   # FP8 per channel: one beat, FP32 row scale in bytes 0..3
        return 1
    return (k + 511) // 512 if fmt == 'nvfp4' else (k + 1023) // 1024


def pack6(codes):
    """N x K 6-bit codes (K a multiple of 4) -> N x 3K/4 bytes, element j in bits [6j+5:6j] of each row."""
    c = np.asarray(codes).astype(np.uint32) & 63
    n, k = c.shape
    q = c.reshape(n, k // 4, 4)
    v = q[..., 0] | (q[..., 1] << 6) | (q[..., 2] << 12) | (q[..., 3] << 18)        # 24 bits = 3 bytes
    return np.stack([v & 255, (v >> 8) & 255, v >> 16], -1).reshape(n, 3 * k // 4).astype(np.uint8)


def data_bytes(k, fmt):
    """Data bytes of one row."""
    return {'mxint8': k, 'mxfp6': 3 * k // 4, 'fp8': k, 'mxfp8_e4m3': k, 'mxfp8_e5m2': k}.get(fmt, k // 2)


def pack_weights(codes, scales, fmt, dw=256):
    """-> bytes of the whole weight stream (N rows, layout above).  scales: N x K/32 E8M0 (OCP MX, MXFP8 too),
    N x K/16 E4M3 (NVFP4), or N FP32 bit patterns (FP8 per channel 'fp8': the row scale in bytes 0..3 of the scale beat).
    dw = 512 (MX read port RD_DW = 512): every 32-byte scale beat is followed by 32 zero bytes (the hardware reads it as the
    low half of a 64-byte beat) and the data bytes of a row must be a multiple of 64 (two 256-bit data beats per 512-bit beat;
    4-bit formats need K % 128 == 0).  MXFP6 at 512: its 4-block groups (96 bytes = three 32-byte beats) go to the two MAC copies
    in pairs -- 64-byte beat t of pair q = 32-byte beat t of group 2q (low half) + beat t of group 2q+1 (high half); an odd group
    count gets one all-zero group (zero codes add nothing; the hardware gives blocks beyond K the exponent 0)."""
    codes = np.asarray(codes)
    n, k = codes.shape
    assert k % 64 == 0
    sb = scale_beats(k, fmt)
    nsc = k // 16 if fmt == 'nvfp4' else k // 32
    out = bytearray()
    for r in range(n):
        sc = np.zeros(sb * 32, dtype=np.uint8)
        if fmt == 'fp8':
            sc[:4] = np.frombuffer(np.uint32(int(scales[r])).tobytes(), dtype=np.uint8)
        else:
            sc[:nsc] = scales[r]
        if fmt in ('mxfp4', 'nvfp4'):
            c = codes[r].astype(np.uint8) & 15
            data = (c[0::2] | (c[1::2] << 4)).astype(np.uint8)
        elif fmt == 'mxfp6':
            data = pack6(codes[r:r + 1])[0]
        else:                                          # MXINT8, FP8 per channel, MXFP8: one byte per element
            data = codes[r].astype(np.int64).astype(np.uint8)
        if dw == 512 and fmt == 'mxfp6':
            g = np.frombuffer(bytes(data), dtype=np.uint8).reshape(-1, 3, 32)       # groups x 3 beats x 32 bytes
            if len(g) % 2:
                g = np.concatenate([g, np.zeros((1, 3, 32), dtype=np.uint8)])
            data = np.concatenate([g[0::2], g[1::2]], axis=2).reshape(-1)            # pair q, beat t: {group 2q | group 2q+1}
        if dw == 512:
            assert len(data) % 64 == 0, 'dw=512: data bytes must be a multiple of 64'
            sc = np.concatenate([sc.reshape(sb, 32), np.zeros((sb, 32), dtype=np.uint8)], axis=1).reshape(-1)
        out += sc.tobytes() + data.tobytes()
    return bytes(out)


def pack_weights_fast(codes, scales, fmt, dw=256):
    """Vectorized pack_weights (same bytes); used for whole models.  dw = 512: same layout as pack_weights(dw=512)
    (each 32-byte scale beat followed by 32 zero bytes); MXFP6 at 512 falls back to pack_weights (its pairs of 4-block groups)."""
    codes = np.asarray(codes)
    n, k = codes.shape
    assert k % 64 == 0
    if dw == 512:
        if fmt == 'mxfp6':
            return pack_weights(codes, scales, fmt, dw=512)
        assert data_bytes(k, fmt) % 64 == 0, 'dw=512: data bytes must be a multiple of 64 (4-bit formats need K % 128 == 0)'
        flat = np.frombuffer(pack_weights_fast(codes, scales, fmt), dtype=np.uint8)
        sb = scale_beats(k, fmt)
        rows = flat.reshape(n, -1)
        sc = rows[:, :sb * 32].reshape(n, sb, 32)
        out = np.concatenate([np.concatenate([sc, np.zeros_like(sc)], axis=2).reshape(n, sb * 64), rows[:, sb * 32:]], axis=1)
        return np.ascontiguousarray(out).tobytes()
    sb = scale_beats(k, fmt)
    db = data_bytes(k, fmt)
    out = np.zeros((n, sb * 32 + db), dtype=np.uint8)
    out[:, :k // 16 if fmt == 'nvfp4' else k // 32] = scales
    if fmt in ('mxfp4', 'nvfp4'):
        c = codes.astype(np.uint8) & 15
        out[:, sb * 32:] = c[:, 0::2] | (c[:, 1::2] << 4)
    elif fmt == 'mxfp6':
        out[:, sb * 32:] = pack6(codes)
    else:
        out[:, sb * 32:] = codes.astype(np.int8).view(np.uint8)
    return out.tobytes()


def row_beats(k, fmt):
    return scale_beats(k, fmt) + data_bytes(k, fmt) // 32


# ---------------------------------------------------------------- self check
if __name__ == '__main__':
    import sys, os
    sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
    from mx_quant import quant_mxfp4, quant_mxint8, dequant_mxfp4, dequant_mxint8
    rng = np.random.default_rng(1)
    for trial in range(20000):
        acc = int(rng.integers(-(1 << 40), 1 << 40))
        e2 = int(rng.integers(-70, 0))
        with np.errstate(over='ignore'):
            want = np.float16(float(acc) * 2.0 ** e2)
        if int(want.view(np.uint16)) != int_to_fp16(acc, e2):
            print('fp16 mismatch', acc, e2); sys.exit(1)
    print('int_to_fp16: 20000 random cases match numpy')
    # integer activation quantizer == float MXINT8 quantizer on the same FP16 values
    for trial in range(200):
        K = 1024
        x = np.clip(rng.standard_normal(K) * np.exp2(rng.integers(-26, 16, K)), -65504, 65504).astype(np.float16)
        x[rng.integers(0, K, 50)] = 0
        x[:32] = 0                                   # one all-zero block
        qa, SA = act_quant(x.view(np.uint16))
        q2, s2 = quant_mxint8(x.astype(np.float64).reshape(1, -1))
        if not (np.array_equal(qa, q2[0].astype(np.int64)) and np.array_equal(SA, s2[0].astype(np.int64))):
            bad = np.nonzero(qa != q2[0])[0][:5]
            print('act_quant mismatch at', bad, x[bad], qa[bad], q2[0][bad]); sys.exit(1)
    print('act_quant: 200 x 1024 FP16 activations == float MXINT8 quantizer (codes and scales)')
    for fmt, qf, dq in (('mxfp4', quant_mxfp4, dequant_mxfp4), ('mxint8', quant_mxint8, dequant_mxint8)):
        for K in (64, 896, 1024, 4864):
            N = 16
            W = rng.standard_normal((N, K)) * 0.05
            x = (rng.standard_normal(K) * rng.choice([0.01, 1, 30], K)).astype(np.float16)
            codes, sc = qf(W)
            y = gemv_ref(x.view(np.uint16), codes, sc, fmt).view(np.float16).astype(np.float64)
            qa, SA = act_quant(x.view(np.uint16))
            xq = (qa * np.exp2(np.repeat(SA, 32) - 127 - 6)).astype(np.float64)
            exact = dq(codes, sc) @ xq
            rel = np.abs(y - exact) / (np.abs(exact) + 1e-30)
            print('%-6s K=%4d  max rel err vs exact(quantized operands) %.2e  (fp16 half-ulp 4.9e-4)  bytes/row %d'
                  % (fmt, K, rel.max(), len(pack_weights(codes, sc, fmt)) // N))
