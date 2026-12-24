# mx_exact.py -- MX 矩阵 × 向量算子(GEMM 的 MX 档)的逐位参考,向量化版:一次算 T 个 token × N 行。
#   算法和 mx_gemv_ref.gemv_ref 逐位相同(那边是逐行 Python 大整数,这里是 numpy int64),只支持交付 bit 里编进的两种权重格式
#   MXINT8 / MXFP4;激活从 FP16 量化成 MXINT8(OCP MX v1.0)。用途:整网的 golden(把模型里走 MX 的投影换成这里)、
#   整层仿真里每一次 MX 调用的逐位核对(models/mx/layer_sim_check.py)。
#   自检:python3 models/mx/mx_exact.py   (随机用例和 gemv_ref 逐位比)
#
#   y[t, n] = FP16( Σ_b ((P[t,n,b] << G) >>> min(Tmax − T_b, 63)) · 2^(Tmax − 254 − 6 − FW − G) )
#     P[t,n,b] = Σ_{i∈b} qw[n,i]·qa[t,i](整数,|P| < 2^20),T_b = SA[t,b] + SW[n,b],Tmax = max_b T_b,>>> = 算术右移(向下取整)。
#   |ACC| < 2^47(K ≤ 8192),int64 装得下;P << G < 2^36。
import numpy as np

G = 16
FW = {'mxfp4': 1, 'mxint8': 6}
FP4_Q = np.array([0, 1, 2, 3, 4, 6, 8, 12], dtype=np.int64)


def act_quant_rows(xbits):
    """xbits: [T, K] FP16 位型 → (qa [T, K] int64, SA [T, K/32] int64 E8M0 字节)。和 mx_gemv_ref.act_quant 逐位相同。"""
    x = np.asarray(xbits, dtype=np.int64)
    T, K = x.shape
    s = (x >> 15) & 1
    e = (x >> 10) & 31
    f = x & 1023
    sig = np.where(e != 0, 1024 + f, f)
    ee = np.maximum(e, 1)
    msb = np.where(f > 0, np.frexp(np.maximum(f, 1).astype(np.float64))[1] - 1, 0).astype(np.int64)
    L = np.where(e != 0, e - 15, np.where(f != 0, msb - 24, -1000))
    Xa = L.reshape(T, K // 32, 32).max(axis=2)
    Xa = np.where(Xa == -1000, -127, Xa)
    r = np.repeat(Xa, 32, axis=1) + 19 - ee
    rr = np.clip(r, 1, 62)
    q = sig >> rr
    rem = sig - (q << rr)
    half = np.left_shift(np.int64(1), rr - 1)
    rnd = q + ((rem > half) | ((rem == half) & ((q & 1) == 1)))
    m = np.where(r <= 0, sig << np.clip(-r, 0, 62), rnd)
    m = np.where(r > 40, 0, m)
    qa = np.where(s == 1, -np.minimum(m, 128), np.minimum(m, 127))
    return qa, Xa + 127


def weight_q(codes, fmt):
    c = np.asarray(codes)
    if fmt == 'mxfp4':
        c = c.astype(np.int64)
        q = FP4_Q[c & 7]
        return np.where(c & 8, -q, q)
    if fmt == 'mxint8':
        return c.astype(np.int8).astype(np.int64)
    raise ValueError('mx_exact: only mxint8 / mxfp4, got %r' % fmt)


def int_to_fp16_vec(acc, e2):
    """acc · 2^e2 → FP16 位型(就近舍入到偶数,溢出 → ±Inf,acc = 0 → +0);acc、e2 同形的 int64 数组。= mx_gemv_ref.int_to_fp16。"""
    acc = np.asarray(acc, dtype=np.int64)
    e2 = np.asarray(e2, dtype=np.int64)
    sign = np.where(acc < 0, 0x8000, 0).astype(np.int64)
    m = np.abs(acc)
    nb = np.where(m > 0, np.frexp(m.astype(np.float64))[1], 0).astype(np.int64)   # m < 2^53:换成 float64 是精确的
    u = nb - 1 + e2
    drop = np.where(u >= -14, nb - 11, -24 - e2)
    dpos = np.clip(drop, 1, 60)
    q = m >> dpos
    rem = m - (q << dpos)
    half = np.left_shift(np.int64(1), dpos - 1)
    up = (rem > half) | ((rem == half) & ((q & 1) == 1))
    q = np.where(drop > 0, q + up, m << np.clip(-drop, 0, 40))
    lsb = e2 + drop
    carry = q >= 2048
    q = np.where(carry, q >> 1, q)
    lsb = np.where(carry, lsb + 1, lsb)
    be = lsb + 10 + 15
    out = np.where(q < 1024, sign | q, np.where(be >= 31, sign | 0x7C00, sign | (be << 10) | (q - 1024)))
    return np.where(m == 0, 0, out).astype(np.uint16)


def mx_linear_bits(xbits, codes, scales, fmt, chunk=4096):
    """xbits [T, K](或 [K])FP16 位型;codes [N, K](MXFP4 是 4 位码、MXINT8 是 int8);scales [N, K/32] E8M0。
    → y [T, N] FP16 位型(和硬件逐位相同)。"""
    x = np.asarray(xbits)
    one = x.ndim == 1
    if one:
        x = x[None, :]
    qa, SA = act_quant_rows(x)
    T, K = qa.shape
    nb = K // 32
    qa3 = qa.reshape(T, nb, 32).astype(np.float64)              # |qa| ≤ 128、|qw| ≤ 127:块内和 < 2^20,float64 精确
    out = np.zeros((T, codes.shape[0]), dtype=np.uint16)
    for n0 in range(0, codes.shape[0], chunk):
        qw = weight_q(codes[n0:n0 + chunk], fmt)
        N = qw.shape[0]
        qw3 = qw.reshape(N, nb, 32).astype(np.float64)
        P = np.einsum('tbi,nbi->tnb', qa3, qw3, optimize=True).astype(np.int64)      # [T, N, nb]
        Tb = SA[:, None, :] + np.asarray(scales[n0:n0 + chunk], dtype=np.int64)[None, :, :]
        Tmax = Tb.max(axis=2)
        d = np.minimum(Tmax[:, :, None] - Tb, 63)
        acc = ((P << G) >> d).sum(axis=2)
        out[:, n0:n0 + N] = int_to_fp16_vec(acc, Tmax - 254 - 6 - FW[fmt] - G)
    return out[0] if one else out


def quantize(w, fmt):
    """[N, K] 实数权重(打包器给的是 FP16 再转 float64)→ (codes, scales),和 pack_qwen_mx 用的同一个量化器。"""
    import os
    import sys
    sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
    from mx_quant import quant_mxfp4, quant_mxint8
    return (quant_mxint8 if fmt == 'mxint8' else quant_mxfp4)(np.asarray(w, dtype=np.float64))


def _selftest():
    import os
    import sys
    sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
    from mx_gemv_ref import gemv_ref, int_to_fp16
    from mx_tb_gen import rand_act, fit_e8m0
    rng = np.random.default_rng(7)
    # int_to_fp16 的边界:随机 acc / e2,含次正规、溢出、进位
    accs = np.concatenate([rng.integers(-(1 << 47), 1 << 47, 4000), rng.integers(-5000, 5000, 4000),
                           np.array([0, 1, -1, 2047, 2048, 4095, 4096, (1 << 46) + 1])])
    e2s = rng.integers(-80, 30, accs.size)
    got = int_to_fp16_vec(accs, e2s)
    exp = np.array([int_to_fp16(int(a), int(e)) for a, e in zip(accs, e2s)], dtype=np.uint16)
    assert np.array_equal(got, exp), 'int_to_fp16_vec: %d mismatches' % int((got != exp).sum())
    n_ok = 0
    for case in range(40):
        fmt = 'mxint8' if case % 2 else 'mxfp4'
        K = int(rng.choice([64, 128, 384, 768, 1088, 2048]))
        N = int(rng.integers(1, 40))
        T = int(rng.integers(1, 5))
        codes = (rng.integers(-128, 128, (N, K)).astype(np.int8) if fmt == 'mxint8'
                 else rng.integers(0, 16, (N, K)).astype(np.uint8))
        acts = [rand_act(rng, K) for _ in range(T)]
        scales = fit_e8m0(rng, codes, fmt, acts)
        y = mx_linear_bits(np.stack(acts), codes, scales, fmt)
        for t in range(T):
            ref = gemv_ref(acts[t], codes, scales, fmt)
            assert np.array_equal(y[t], ref), 'case %d fmt %s K %d N %d token %d: %d mismatches' % (
                case, fmt, K, N, t, int((y[t] != ref).sum()))
            n_ok += N
    print('mx_exact selftest PASS: int_to_fp16 %d values, %d outputs bit-exact vs mx_gemv_ref.gemv_ref' % (accs.size, n_ok))


if __name__ == '__main__':
    _selftest()
