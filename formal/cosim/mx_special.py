#!/usr/bin/env python3
"""mx_special.py <用例名> <目录> —— MX 算子对拍的几组手工用例(formal/README.md §5.21),文件格式同 models/mx/mx_tb_gen.py 的 gen
(cfg.hex / mem.hex / expect.hex;期望值由 models/mx/mx_gemv_ref.py 算)。随机用例碰不到或者很少碰到的角落:

  sat      量化时正数舍入到 128 被夹成 127、负数取到 −128;平局取偶的各种余数;一块里最大的数是 2 的幂(量化值正好 64)
  cancel   定理 mx_cancel_example 的那一行:三块的点积 1、−1、−131071,后两块的缩放小 2^17 —— 精确值是 0,累加器里是 −1;
           另外几行是同一个结构换了符号和缩放差
  extreme  指数域 31 的位型(0x7C00、0x7FFF、0xFC00,算子当普通的数)、缩放字节 0 和 255、权重全是 127 / −128:累加器最大、输出上溢成 Inf
  zero     激活全 0(每块的缩放字节是 0);另一个 token 只有次正规数(量化时走左移那一支)
  tiny     结果落在 FP16 的次正规数和 0 附近:缩放字节很小,输出舍入到最小的几个次正规数
"""
import os
import sys

import numpy as np

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "..", "models", "mx"))
from mx_gemv_ref import gemv_ref, pack_weights  # noqa: E402

ACT_BASE = 0x00020FA0
OUT_BASE = 0x00080000
WT_BASE = 0x001001A0


def write_case(d, acts, codes, scales, fmt, ag=None, at=None):
    """acts: NT x K uint16;codes: N x K;scales: N x K/32 uint8;fmt: 'mxfp4' | 'mxint8'。
    ag / at:激活的组距 / token 距(字节);缺省 32 / K·2 = 连续布局(除 multitok 外的用例都用它)。"""
    os.makedirs(d, exist_ok=True)
    acts = np.asarray(acts, dtype=np.uint16)
    NT, K = acts.shape
    N = codes.shape[0]
    assert K % 64 == 0 and N % 16 == 0
    mem = {}

    def put(addr, data):
        assert addr % 4 == 0 and len(data) % 4 == 0
        for i, v in enumerate(np.frombuffer(data, dtype="<u4")):
            mem[addr // 4 + i] = int(v)

    ag = 32 if ag is None else ag
    at = K * 2 if at is None else at
    og, ot = 32, N * 2
    for t in range(NT):
        for g in range(K // 16):                       # 一组 16 个通道 = 一拍 32 字节,在 t·at + g·ag
            put(ACT_BASE + t * at + g * ag, acts[t, g * 16:(g + 1) * 16].astype("<u2").tobytes())
    put(WT_BASE, pack_weights(codes, scales, fmt))
    expect = np.zeros(NT * N, dtype=np.uint16)
    for t in range(NT):
        expect[t * N:(t + 1) * N] = gemv_ref(acts[t], codes, scales, fmt)
    cfg = [ACT_BASE, WT_BASE, OUT_BASE, K, N, 1 if fmt == "mxint8" else 0, NT, ag, at, og, ot, OUT_BASE, NT * N * 2 // 4, 0]
    with open(os.path.join(d, "cfg.hex"), "w") as fh:
        fh.write("\n".join("%08x" % v for v in cfg) + "\n")
    with open(os.path.join(d, "mem.hex"), "w") as fh:
        last = -2
        for a in sorted(mem):
            if a != last + 1:
                fh.write("@%x\n" % a)
            fh.write("%08x\n" % mem[a])
            last = a
    np.savetxt(os.path.join(d, "expect.hex"), expect.view("<u4"), fmt="%08x")
    return expect


def fp16(sign, e, f):
    return (sign << 15) | (e << 10) | f


def case_sat(d):
    K, N = 128, 16
    rng = np.random.default_rng(1)
    x = np.zeros((2, K), dtype=np.uint16)
    # token 0,块 0:最大的数 sig = 2047(e = 14),量化要右移 4 位 → 127.94 → 128:正数夹成 127,负数是 −128
    for i in range(32):
        x[0, i] = fp16(i % 2, 14, 1023 - (i // 2))
    # 块 1:最大的数是 2 的幂(量化值 64);其余的数让右移的余数正好一半(平局)、一半多 1、一半少 1
    x[0, 32] = fp16(0, 20, 0)
    for i in range(1, 32):
        e = 20 - 1 - (i % 5)                 # 右移 5 + … 位
        r = 20 + 10 - 6 - e                   # = M − 6 − ee
        half = 1 << (r - 1)
        q = 3 + i                             # 商,奇偶都有
        for_rem = [half, half + 1, half - 1][i % 3]
        sig = (q << r) + for_rem
        while sig >= 2048:
            sig >>= 1
        x[0, 32 + i] = fp16(i % 2, e, sig - 1024 if sig >= 1024 else 0)
    # 块 2、3:随机
    x[0, 64:] = rng.integers(0, 0x7C00, 64).astype(np.uint16) | (rng.integers(0, 2, 64).astype(np.uint16) << 15)
    # token 1:每块最大的数都是 sig = 2047,别的数是它的 k/128
    for b in range(4):
        x[1, 32 * b] = fp16(b % 2, 10 + b, 1023)
        for i in range(1, 32):
            x[1, 32 * b + i] = fp16((i + b) % 2, 10 + b - (i % 7), (i * 37) % 1024)
    codes = rng.integers(-128, 128, (N, K)).astype(np.int8)
    codes[0, :] = 127
    codes[1, :] = -128
    scales = rng.integers(120, 135, (N, K // 32)).astype(np.uint8)
    return write_case(d, x, codes, scales, "mxint8")


def case_cancel(d):
    K, N = 128, 16
    x = np.zeros((1, K), dtype=np.uint16)
    # 每块:x[0] 量化成 127(sig = 2032,e = 15),x[1] 量化成 1,x[2] 成 7,x[3] 成 64,x[4..11] 成 127,x[12] 成 127
    def blk(b):
        o = 32 * b
        x[0, o + 0] = fp16(0, 15, 2032 - 1024)      # 127
        x[0, o + 1] = fp16(0, 9, 0)                 # 1(= 2^-6 × 64 → 1024 >> 10)
        x[0, o + 2] = fp16(0, 11, 768)              # 7(sig = 1792,右移 8 位)
        x[0, o + 3] = fp16(0, 15, 0)                # 64
        for i in range(4, 13):
            x[0, o + i] = fp16(0, 15, 2032 - 1024)  # 127
    for b in range(4):
        blk(b)
    codes = np.zeros((N, K), dtype=np.int8)
    scales = np.full((N, K // 32), 130, dtype=np.uint8)

    def row(r, sA, sB, d17):
        # 块 0:P = sA·1;块 1:P = sB·1,缩放小 d17;块 2:P = sB·131071,缩放小 d17;块 3:0
        codes[r, 1] = sA
        codes[r, 32 + 1] = sB
        for i in range(4, 12):
            codes[r, 64 + i] = 127 * sB if sB > 0 else -127
        codes[r, 64 + 12] = 16 * sB
        codes[r, 64 + 2] = sB
        scales[r, 1] = 130 - d17
        scales[r, 2] = 130 - d17
    row(0, 1, -1, 17)        # 定理里的那一行:精确值 0,累加器 −1
    row(1, -1, 1, 17)        # 反过来:−65536 + 0 + 65535 = −1,精确值也是 0
    row(2, 1, -1, 16)        # 缩放差 16:不丢位
    row(3, 1, -1, 18)
    row(4, 1, -1, 30)
    row(5, 1, -1, 63)
    row(6, 1, -1, 100)       # 右移位数超过 63(按 63 算)
    codes[7, :] = 1          # 普通的一行
    return write_case(d, x, codes, scales, "mxint8")


def case_extreme(d):
    K, N = 8192, 16
    rng = np.random.default_rng(3)
    x = np.zeros((2, K), dtype=np.uint16)
    x[0, :] = 0x7BFF                               # 最大的有限数
    x[0, 0:64:3] = 0x7C00                          # Inf 的位型
    x[0, 64:128:5] = 0x7FFF                        # NaN 的位型
    x[0, 128:192:2] = 0xFC00
    x[1, :] = rng.integers(0, 65536, K).astype(np.uint16)
    codes = rng.integers(-128, 128, (N, K)).astype(np.int8)
    codes[0, :] = 127
    codes[1, :] = -128
    codes[2, 0::2] = 127
    codes[2, 1::2] = -128
    scales = rng.integers(110, 140, (N, K // 32)).astype(np.uint8)
    scales[0, :] = 255
    scales[1, :] = 255
    scales[3, :] = 0
    scales[4, 0::2] = 255
    scales[4, 1::2] = 0
    return write_case(d, x, codes, scales, "mxint8")


def case_zero(d):
    K, N = 256, 16
    rng = np.random.default_rng(4)
    x = np.zeros((3, K), dtype=np.uint16)          # token 0:全 0
    x[1, :] = rng.integers(0, 64, K).astype(np.uint16) | (rng.integers(0, 2, K).astype(np.uint16) << 15)   # 只有很小的次正规数
    x[2, :] = 0x8000                               # 全是 −0
    x[2, 5] = 1                                    # 加一个最小的次正规数
    codes = rng.integers(0, 16, (N, K)).astype(np.uint8)
    scales = rng.integers(100, 150, (N, K // 32)).astype(np.uint8)
    return write_case(d, x, codes, scales, "mxfp4")


def case_tiny(d):
    K, N = 64, 32
    rng = np.random.default_rng(5)
    x = (rng.integers(0, 0x0800, (2, K)).astype(np.uint16)) | (rng.integers(0, 2, (2, K)).astype(np.uint16) << 15)
    x[1, :] = rng.integers(0x0400, 0x3000, K).astype(np.uint16)
    codes = rng.integers(-128, 128, (N, K)).astype(np.int8)
    scales = np.zeros((N, K // 32), dtype=np.uint8)
    for r in range(N):
        scales[r, :] = 96 + r                      # 输出从 0 / 次正规数一路扫到规格化数
    return write_case(d, x, codes, scales, "mxint8")


def case_shift(d):
    """行内右移的位数:块 0 的缩放最大,其余各块比它小 d;d 取 63 两侧和 64 的倍数附近(RTL 把位数夹到 63)。
    其余各块的点积取大的负数,右移之后应当是 −1(或 0);位数如果回绕成小的数,结果会差很多。"""
    K, N = 256, 16
    rng = np.random.default_rng(6)
    x = np.zeros((1, K), dtype=np.uint16)
    for b in range(K // 32):
        x[0, 32 * b] = fp16(0, 15, 2032 - 1024)                     # 127
        for i in range(1, 32):
            x[0, 32 * b + i] = fp16(i % 2, 15 - (i % 4), (i * 61) % 1024)
    codes = rng.integers(-128, 128, (N, K)).astype(np.int8)
    codes[:, 0:32] = 1                                              # 块 0:小的正数
    codes[:, 32:] = np.where(x[0, 32:] >> 15, 127, -128).astype(np.int8)[None, :]   # 其余:每一项都是负的,点积是大的负数
    scales = np.zeros((N, K // 32), dtype=np.uint8)
    dl = [[1, 2, 8, 15, 16, 17, 20], [30, 34, 35, 36, 37, 38, 40], [60, 61, 62, 63, 64, 65, 66], [67, 70, 72, 80, 96, 100, 120],
          [126, 127, 128, 129, 130, 140, 160], [190, 191, 192, 193, 194, 200, 220], [64, 64, 64, 128, 128, 192, 192], [63, 63, 63, 63, 63, 63, 63]]
    for r in range(N):
        scales[r, 0] = 230
        for j in range(1, 8):
            scales[r, j] = 230 - dl[r % 8][j - 1]
        if r >= 8:
            codes[r, 32:] = -codes[r, 32:]                          # 后 8 行:其余各块是大的正数(右移之后是 0)
    return write_case(d, x, codes, scales, "mxint8")


def case_ties(d):
    """出口舍入的平局和上溢的边界。累加器 = P0·2^16 + P1(块 1 的缩放比块 0 小 2^16,右移 16 位正好不丢位):
    P0 取 1024 … 2047(11 位,就是留下的有效数字),P1 取 2^15(正好一半:平局,看 P0 的奇偶)、2^15 ± 1(一半多 / 少一点点,
    只有最低位不同:sticky 位要看到最低位才分得开)等。缩放字节再分三档:普通的、最大的有限数那一档(进位就上溢)、正好上溢的那一档。"""
    K, N = 64, 64
    x = np.zeros((1, K), dtype=np.uint16)
    for b in range(2):                                   # 每块的量化值:下标 0、4..12 是 127,1 是 1,2 是 7,3 是 64
        o = 32 * b
        x[0, o + 0] = fp16(0, 15, 2032 - 1024)
        x[0, o + 1] = fp16(0, 9, 0)
        x[0, o + 2] = fp16(0, 11, 768)
        x[0, o + 3] = fp16(0, 15, 0)
        for i in range(4, 13):
            x[0, o + i] = fp16(0, 15, 2032 - 1024)
    codes = np.zeros((N, K), dtype=np.int8)
    scales = np.zeros((N, K // 32), dtype=np.uint8)

    def set_p(r, b, p):                                  # 让第 r 行第 b 块的点积正好是 p:p = 127·A + rem,A 摊到 10 个量化值是 127 的元素上
        a = int(round(p / 127.0))
        rem = p - 127 * a
        assert -128 <= rem <= 127
        idx = [0] + list(range(4, 13))
        for i in idx:
            q = max(-128, min(127, a))
            codes[r, 32 * b + i] = q
            a -= q
        assert a == 0
        codes[r, 32 * b + 1] = rem

    p0s = [1024, 1025, 1026, 1535, 2046, 2047, -1024, -1025, -2046, -2047]
    edge = [(p0, p1) for p0 in (1024, 1025, 2046, 2047, -2046, -2047) for p1 in (32768, 32769, 32767)]
    edge += [(2047, 65535), (-2047, -32769), (1535, 0), (1026, 32768)]
    plan = [(130, [(p0, p1) for p0 in p0s for p1 in (32768, 32769)]),     # 普通档:20 行,平局和「一半多一点点」
            (144, edge),                                                   # 最大的有限数那一档:22 行(进位就上溢)
            (145, edge)]                                                   # 正好上溢的那一档:22 行
    r = 0
    for tier, combos in plan:
        for p0, p1 in combos:
            set_p(r, 0, p0)
            set_p(r, 1, p1)
            scales[r, 0] = tier
            scales[r, 1] = tier - 16
            r += 1
    assert r == N
    return write_case(d, x, codes, scales, "mxint8")


def _toks(K, N, seed, nt=11):
    rng = np.random.default_rng(seed)
    x = (rng.integers(0x3000, 0x3c00, (nt, K)) | (rng.integers(0, 2, (nt, K)) << 15)).astype(np.uint16)
    codes = rng.integers(0, 256, (N, K)).astype(np.uint8)
    scales = rng.integers(110, 135, (N, K // 32)).astype(np.uint8)
    return x, codes, scales


def case_multitok(d):
    """读 DMA 的分组(formal/README.md §2.26 / §5.25):11 个 token,连续布局。ROWS = 8 时一组 8 个 + 一组 3 个,ROWS = 3 时 3 + 3 + 3 + 2。"""
    x, codes, scales = _toks(128, 32, 41)
    return write_case(d, x, codes, scales, "mxint8")


def case_fmaptok(d):
    """11 个 token,特征图布局 [C/16][T][16]:token 距 32、组距 11·32,一拍一笔请求(MxRd.bursts_beats_strided)。"""
    x, codes, scales = _toks(128, 32, 42)
    return write_case(d, x, codes, scales, "mxint8", ag=11 * 32, at=32)


def case_pagetok(d):
    """11 个 token,连续布局但 token 距 = 2048 + 96 字节:token 首地址在 4 KB 页里漂移,一个 token 的 64 拍要在页边界切成两笔(MxRd.bursts_no_cross)。"""
    x, codes, scales = _toks(1024, 16, 43)
    for r in range(codes.shape[0]):                  # MXFP4 的码只取 4 位
        codes[r] &= 0xF
    return write_case(d, x, codes, scales, "mxfp4", at=2048 + 96)


def case_unaltok(d):
    """查问题用,不在 quick 里:token 距 = 3184 字节(不是 32 的倍数)。ACT_BASE 在页内偏移 4000,所以 token 1 落在页内偏移 3088
    (= 96·32 + 16):RTL 的 to4k 只看 a[11:5],算出还剩 32 拍,这一笔 1024 字节从 3088 读到 4111,跨了 4 KB 页
    (MxRd.cross_unaligned;监视器 X1)。修法是起跑检查要求地址和步长按 32 字节对齐。"""
    x, codes, scales = _toks(1024, 16, 44)
    for r in range(codes.shape[0]):
        codes[r] &= 0xF
    return write_case(d, x, codes, scales, "mxfp4", at=3184)


CASES = {"sat": case_sat, "cancel": case_cancel, "extreme": case_extreme, "zero": case_zero, "tiny": case_tiny,
         "shift": case_shift, "ties": case_ties, "multitok": case_multitok, "fmaptok": case_fmaptok, "pagetok": case_pagetok, "unaltok": case_unaltok}

if __name__ == "__main__":
    name, d = sys.argv[1], sys.argv[2]
    e = CASES[name](d)
    print("special %s: %d outputs, %d distinct values" % (name, len(e), len(set(e.tolist()))))
