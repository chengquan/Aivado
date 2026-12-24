# mx_tb_gen.py -- test vectors for tb_mx_acc (MX_acc unit testbench) and the checker for its output.
#
#   gen:   python3 mx_tb_gen.py gen <dir> <seed> <K> <N> <fmt:fp4|int8|nv4|f6|f8|m8|m5> <NT> <layout:contig|feat> [err|nan|s2=<hex>]
#          writes <dir>/mem.hex, <dir>/cfg.hex, <dir>/expect.hex
#          nv4 = NVFP4 (the DUT must be built with NVFP4 in MX_WT_FMT_SET); expected values from mx_mac_ref.py.
#          nan: a few E4M3 block scales are NaN (0x7F / 0xFF);  s2=<hex>: the FP32 tensor scale (default: a random normal)
#          f6 = MXFP6 E2M3 (the DUT must be built with MXFP6; K a multiple of 128); expected values from mx_mac_ref.py.
#          inf2 (m5 only): half the rows hold two +Inf codes, so rows with both +Inf and -Inf products (-> NaN) occur.
#          f8 = FP8 E4M3 per channel (built with FP8 in MX_WT_FMT_SET; one FP32 scale per row); m8 / m5 = MXFP8 E4M3 / E5M2
#          (built with MXFP8); expected values from mx_mac_ref.py.  nan with f8 / m8 / m5: a few NaN (and for E5M2 Inf) element codes.
#          err: write K = 0 (the start check must refuse);  kerr: keep K (e.g. MXFP6 with K not a multiple of 128) and
#          expect the start check to refuse.
#   check: python3 mx_tb_gen.py check <dir>    -> compares <dir>/out.hex with expect.hex, prints PASS/FAIL
#
#   Weights are random codes + random scale bytes (not produced by a quantizer) so every code and a wide range of
#   block exponents are exercised; activations are random FP16 with mixed magnitudes, zeros, subnormals and an
#   all-zero block.  Base addresses are deliberately not 4 KB aligned.
import sys, os
import numpy as np

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from mx_gemv_ref import gemv_ref, pack_weights
import mx_mac_ref

ACT_BASE = 0x00020FA0
OUT_BASE = 0x00080000
WT_BASE = 0x001001A0
MEMW = 1 << 20


def rand_act(rng, K):
    mag = rng.standard_normal(K) * np.exp2(rng.integers(-20, 12, K).astype(float))
    x = np.clip(mag, -60000, 60000).astype(np.float16)
    x[rng.random(K) < 0.05] = 0
    sub = rng.random(K) < 0.03
    x[sub] = (rng.integers(-1023, 1024, sub.sum()) * 2.0 ** -24).astype(np.float16)
    if K >= 64:
        b = int(rng.integers(0, K // 32))
        x[32 * b:32 * b + 32] = 0                     # one all-zero block
    if rng.random() < 0.3:                             # a block whose max is subnormal
        b = int(rng.integers(0, K // 32))
        x[32 * b:32 * b + 32] = (rng.integers(-60, 61, 32) * 2.0 ** -24).astype(np.float16)
    return x.view(np.uint16)


def rand_e4m3(rng, shape, nan=False):
    """Random NVFP4 block scales (E4M3 codes): mostly positive normals over the whole exponent range, some
    subnormals / zeros / negatives; with nan=True a few NaN codes (0x7F / 0xFF)."""
    e = rng.integers(1, 16, shape)
    e[rng.random(shape) < 0.08] = 0                                    # subnormal (and zero when M = 0)
    m = rng.integers(0, 8, shape)
    m[(e == 15) & (m == 7)] = 6                                        # 0x7F is NaN: not here
    c = (e << 3) | m
    c[rng.random(shape) < 0.05] |= 0x80                                 # negative scales (legal, rare in practice)
    if nan:
        c[rng.random(shape) < 0.01] = rng.choice([0x7F, 0xFF])
    return c.astype(np.uint8)


def fit_s2(rng, codes, scales, acts):
    """A random FP32 tensor scale (bits) that puts the largest output near 2^8: most outputs are normal FP16 numbers
    (random E4M3 scales up to 448 with large activations would otherwise overflow every row to Inf)."""
    import mx_formats
    from mx_gemv_ref import act_quant
    w = np.nan_to_num(mx_formats.dequant_nvfp4(codes.astype(np.int64), scales.astype(np.int64), 1.0))  # NaN 缩放的块当 0
    ymax = 0.0
    for x in acts:
        qa, sa = act_quant(x)
        ymax = max(ymax, float(np.abs(w @ (qa * np.exp2(np.repeat(sa, 32) - 133.0))).max()))
    e = 8 - int(np.ceil(np.log2(ymax))) if ymax > 0 else 0
    v = np.float32(rng.uniform(1.0, 2.0) * 2.0 ** e * rng.choice([1, 1, 1, -1]))
    return int(v.view(np.uint32))


MX_ELEM = {'mxfp4': 'e2m1', 'mxint8': 'int8', 'mxfp6': 'e2m3', 'mxfp8_e4m3': 'e4m3', 'mxfp8_e5m2': 'e5m2'}   # OCP MX formats of the tb -> element type
REF_NAME = {'nvfp4': 'NVFP4', 'mxfp6': 'MXFP6_E2M3', 'fp8': 'FP8_E4M3', 'mxfp8_e4m3': 'MXFP8_E4M3', 'mxfp8_e5m2': 'MXFP8_E5M2'}
CFG_FMT = {'mxfp4': 0, 'mxint8': 1, 'nvfp4': 2, 'mxfp6': 3, 'fp8': 4, 'mxfp8_e4m3': 5, 'mxfp8_e5m2': 6}


def rand_fp8_codes(rng, shape, elem, special=False):
    """Random FP8 element codes; without special the NaN (E4M3 0x7F / 0xFF) and Inf / NaN (E5M2 exponent 31) codes are
    replaced; with special about one row in three holds exactly one of them (E5M2: mostly +-Inf), so +Inf, -Inf, NaN and
    Inf x 0 rows all occur."""
    c = rng.integers(0, 256, shape)
    bad = ((c & 0x7F) == 0x7F) if elem == 'e4m3' else ((c & 0x7C) == 0x7C)
    c[bad] &= 0xF7 if elem == 'e4m3' else 0xBF
    if special:                                        # about one row in three gets exactly one special code
        for r in np.nonzero(rng.random(shape[0]) < 0.35)[0]:
            c[r, rng.integers(0, shape[1])] = rng.choice([0x7F, 0xFF] if elem == 'e4m3' else [0x7C, 0xFC, 0x7C, 0xFC, 0x7D, 0xFE])
    return c.astype(np.uint8)


def fit_rscale(rng, codes, acts):
    """FP32 row scales (bits) for FP8 per channel: per row so that the row's largest output is near 2^8 (+-4 octaves,
    random sign), one row in ten with an extreme scale (may underflow to 0 or overflow to Inf)."""
    import mx_formats
    from mx_gemv_ref import act_quant
    q = mx_formats.qint_table('e4m3')[codes.astype(np.int64) & 0xFF].astype(np.float64)
    w = np.nan_to_num(q * 2.0 ** -9)
    ymax = np.zeros(codes.shape[0])
    for x in acts:
        qa, sa = act_quant(x)
        ymax = np.maximum(ymax, np.abs(w @ (qa * np.exp2(np.repeat(sa, 32) - 133.0))))
    e = np.where(ymax > 0, 8 - np.ceil(np.log2(np.maximum(ymax, 1e-300))), 0) + rng.integers(-4, 5, len(ymax))
    v = (rng.uniform(1.0, 2.0, len(ymax)) * np.exp2(e) * rng.choice([1, 1, 1, -1], len(ymax))).astype(np.float32)
    for r in np.nonzero(rng.random(len(v)) < 0.1)[0]:
        v[r] = np.float32(2.0 ** int(rng.integers(-140, 120)))
    return v.view(np.uint32).astype(np.int64)


def fit_e8m0(rng, codes, fmt, acts, spread=6):
    """E8M0 block scales (N x K/32) for an OCP MX format: one base chosen from the data so the largest output lands
    near 2^8, plus a random spread of +-spread per block, plus one extreme byte (0..254) in about one row in ten
    (that row may underflow to 0 or overflow to Inf).  Random bytes in 100..150 (the generator before 2026-12-07) overflowed nearly every output to
    +-Inf, so the OCP cases compared only Inf against Inf."""
    import mx_formats
    from mx_gemv_ref import act_quant
    n, k = codes.shape
    nb = k // 32
    e = mx_formats.ELEMS[MX_ELEM[fmt]]
    mask = (1 << e['bits']) - 1
    qw = mx_formats.qint_table(MX_ELEM[fmt])[codes.astype(np.int64) & mask].astype(np.float64)
    qw = np.nan_to_num(qw, nan=0.0, posinf=0.0, neginf=0.0)   # FP8 的 NaN / Inf 码不参与定缩放
    off = rng.integers(-spread, spread + 1, (n, nb))
    w = (qw.reshape(n, nb, 32) * np.exp2(off - e['F'])[..., None]).reshape(n, k)
    ymax = 0.0
    for x in acts:
        qa, sa = act_quant(x)
        ymax = max(ymax, float(np.abs(w @ (qa * np.exp2(np.repeat(sa, 32) - 133.0))).max()))
    base = 127 + (8 - int(np.ceil(np.log2(ymax))) if ymax > 0 else 0)
    scales = np.clip(base + off, 1, 254)
    for r in np.nonzero(rng.random(n) < 0.1)[0]:                    # about 1 row in 10: one extreme block
        scales[r, rng.integers(0, nb)] = rng.integers(0, 255)
    return scales.astype(np.uint8)


def gen(d, seed, K, N, fmt, NT, layout, opt=''):
    os.makedirs(d, exist_ok=True)
    rng = np.random.default_rng(seed)
    want_err = opt in ('err', 'kerr', 'nerr')          # err: K = 0;kerr: K 照给(MXFP6 时不是 128 的倍数);nerr: N = 0;都要起跑报错
                                                       # nt0: 寄存器里 NT 写 0(硬件当 1),期望值按 1 个 token 算
    dw = int(os.environ.get('MX_DW', '256'))         # MX 读口宽(RD_DW):512 时权重流用 512 位的布局(pack_weights dw=512)
    wtb = WT_BASE & ~63 if dw == 512 else WT_BASE    # 512 时权重流 64 字节对齐(激活首地址故意不对齐,考半拍的选取)
    # 对齐的起跑检查:ua 激活首地址、ugs 激活组距、uot 输出 token 距、uob 输出首地址不 32 字节对齐 —— 都要报错;
    #   uwt 权重流首地址 32 字节对齐、不 64 字节对齐:512 位时要报错,256 位时合法(权重就放在那里,照常比)
    if opt in ('ua', 'ugs', 'uot', 'uob') or (opt == 'uwt' and dw == 512):
        want_err = True
    if opt == 'uwt':
        wtb = (WT_BASE & ~63) + 32
    f = {'fp4': 'mxfp4', 'int8': 'mxint8', 'nv4': 'nvfp4', 'f6': 'mxfp6', 'f8': 'fp8', 'm8': 'mxfp8_e4m3', 'm5': 'mxfp8_e5m2'}[fmt]
    if dw == 512 and f in ('mxfp4', 'nvfp4') and K % 128:   # 512 位时 4 位格式的 K 要是 128 的倍数:起跑检查拒绝
        want_err = True
    if f in ('fp8', 'mxfp8_e4m3', 'mxfp8_e5m2'):
        codes = rand_fp8_codes(rng, (N, K), 'e5m2' if f == 'mxfp8_e5m2' else 'e4m3', special=(opt == 'nan'))
    elif f in ('mxfp4', 'nvfp4'):
        codes = rng.integers(0, 16, (N, K)).astype(np.uint8)
    elif f == 'mxfp6':
        codes = rng.integers(0, 64, (N, K)).astype(np.uint8)
    else:
        codes = rng.integers(-128, 128, (N, K)).astype(np.int8)
    acts = [rand_act(rng, K) for _ in range(NT)]
    if opt == 'inf2' and f == 'mxfp8_e5m2':          # half the rows: one +Inf code where token 0's quantized activation is > 0
        from mx_gemv_ref import act_quant                # and one where it is < 0, so that row (for token 0) sees +Inf and -Inf
        qa0, _ = act_quant(acts[0])                       # products at once (-> NaN); quantized activations are often exactly 0,
        pos, neg = np.nonzero(qa0 > 0)[0], np.nonzero(qa0 < 0)[0]   # so random positions almost always gave Inf x 0 instead
        for r in np.nonzero(rng.random(N) < 0.5)[0]:
            codes[r, rng.choice(pos)] = 0x7C
            codes[r, rng.choice(neg)] = 0x7C
    if f == 'nvfp4':
        scales = rand_e4m3(rng, (N, K // 16), nan=(opt == 'nan'))
    elif f == 'fp8':
        scales = fit_rscale(rng, codes, acts)
    else:
        scales = fit_e8m0(rng, codes, f, acts)
    s2 = 0
    if f == 'nvfp4':
        s2 = int(opt[3:], 16) if opt.startswith('s2=') else fit_s2(rng, codes, scales, acts)

    mem = {}

    def put(addr, data):
        assert addr % 4 == 0 and len(data) % 4 == 0
        w = np.frombuffer(data, dtype='<u4')
        for i, v in enumerate(w):
            mem[addr // 4 + i] = int(v)

    if layout == 'contig':
        ag, at, og, ot = 32, K * 2, 32, N * 2
    else:                                              # feature layout [C/16][T][16]
        ag, at, og, ot = NT * 32, 32, NT * 32, 32
    for t, x in enumerate(acts):
        for g in range(K // 16):
            put(ACT_BASE + t * at + g * ag, x[16 * g:16 * g + 16].astype('<u2').tobytes())
    put(wtb, pack_weights(codes, scales, f, 256 if want_err else dw))
    out_bytes = NT * N * 2
    assert wtb + len(pack_weights(codes[:1], scales[:1], f, 256 if want_err else dw)) * N < 4 * MEMW
    expect = np.full(out_bytes // 2, 0, dtype=np.uint16)
    for t, x in enumerate(acts):
        if f == 'nvfp4':
            y = mx_mac_ref.gemv_ref(x, dict(codes=codes, scales=scales, s2_bits=s2), 'NVFP4')
        elif f == 'fp8':
            y = mx_mac_ref.gemv_ref(x, dict(codes=codes.astype(np.int64), rscale_bits=scales), 'FP8_E4M3')
        elif f in REF_NAME:
            y = mx_mac_ref.gemv_ref(x, dict(codes=codes.astype(np.int64), scales=scales), REF_NAME[f])
        else:
            y = gemv_ref(x, codes, scales, f)
        for g in range(N // 16):
            off = (t * ot + g * og) // 2
            expect[off:off + 16] = y[16 * g:16 * g + 16]
    Kc = 0 if opt == 'err' else K
    cfg = [ACT_BASE + (16 if opt == 'ua' else 0), wtb, OUT_BASE + (16 if opt == 'uob' else 0), Kc, 0 if opt == 'nerr' else N,
           CFG_FMT[f], 0 if opt == 'nt0' else NT, ag + (16 if opt == 'ugs' else 0), at, og, ot + (8 if opt == 'uot' else 0),
           OUT_BASE, out_bytes // 4, 1 if want_err else 0, s2]
    with open(os.path.join(d, 'cfg.hex'), 'w') as fh:
        fh.write('\n'.join('%08x' % v for v in cfg) + '\n')
    with open(os.path.join(d, 'mem.hex'), 'w') as fh:
        last = -2
        for a in sorted(mem):
            if a != last + 1:
                fh.write('@%x\n' % a)
            fh.write('%08x\n' % mem[a])
            last = a
    np.savetxt(os.path.join(d, 'expect.hex'), expect.view('<u4'), fmt='%08x')
    print('gen %s: K=%d N=%d %s NT=%d %s  weight bytes %d' % (d, K, N, f, NT, layout,
                                                             len(pack_weights(codes, scales, f))))


def check(d):
    exp = np.loadtxt(os.path.join(d, 'expect.hex'), dtype=str, ndmin=1)
    out = np.loadtxt(os.path.join(d, 'out.hex'), dtype=str, ndmin=1)
    e = np.array([int(v, 16) for v in exp], dtype='<u4').view(np.uint16)
    o = np.array([int(v, 16) for v in out], dtype='<u4').view(np.uint16)
    bad = np.nonzero(e != o)[0]
    if len(bad) == 0:
        print('MXCHK PASS %d outputs bit-exact' % len(e))
        return 0
    print('MXCHK FAIL %d / %d differ; first:' % (len(bad), len(e)))
    for i in bad[:8]:
        print('   [%d] got %04x expect %04x' % (i, o[i], e[i]))
    return 1


if __name__ == '__main__':
    if sys.argv[1] == 'gen':
        a = sys.argv[2:]
        gen(a[0], int(a[1]), int(a[2]), int(a[3]), a[4], int(a[5]), a[6], a[7] if len(a) > 7 else '')
    else:
        sys.exit(check(sys.argv[2]))
