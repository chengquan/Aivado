#!/usr/bin/env python3
# ==============================================================================
# pack_pc_params.py -- per-channel requant PARAM table for the RTL per-channel path
#                      (opt-in pc_mode, convi8pc_top). Reusable across models.
#
#   Hardware requant (convi8pc_requantize mode1, VERIFIED bit-exact in tb_convint8_pc):
#       out[c] = clamp_i8( relu ? ( ((acc[c]*mult[c] + round) >>> shift[c]) + bias[c] ) )
#       round  = (shift==0) ? 0 : (1 << (shift-1)),   >>> = arithmetic shift
#   i.e. a per-channel fixed-point affine  out ≈ round(acc*scale[c]) + bias[c],
#   with scale[c] = mult[c] / 2^shift[c].  This is what per-tensor-only shift cannot do,
#   and is why VGG / downloaded per-channel models can now run.
#
#   DRAM layout (matches convi8pc_paramdma / convi8pc_parambuf / tb load_params EXACTLY):
#     one GROUP-ROW per output group (TOUT channels), 320 bits padded (40 bytes), groups back-to-back.
#     within the 312-bit row, lane l (co = g*TOUT + l):
#         mult  = row[168 + 18*l +: 18]   (signed 18b)
#         bias  = row[ 40 + 16*l +: 16]   (signed 16b)
#         shift = row[      5*l +:  5]    (unsigned 5b)
#     DRAM byte(param_base + g*40 + bi) = row[8*bi +: 8]  (little-endian), bi=0..39.
#   CSR to enable: reg16 bit7 = 1 (pc_mode);  reg26 = param_base (byte addr of the table).
# ==============================================================================
import numpy as np

TOUT       = 8
MULT_DW    = 18
BIAS_DW    = 16
SHFT_DW    = 5
ROW_BITS   = TOUT * (MULT_DW + BIAS_DW + SHFT_DW)   # 312
ROW_PAD_B  = 40                                     # 5 * 64b AXI beats = 320b
MULT_MAX   =  (1 << (MULT_DW - 1)) - 1              #  131071
MULT_MIN   = -(1 << (MULT_DW - 1))                  # -131072
BIAS_MAX   =  (1 << (BIAS_DW - 1)) - 1              #  32767
BIAS_MIN   = -(1 << (BIAS_DW - 1))                  # -32768
SHIFT_MAX  = (1 << SHFT_DW) - 1                     #  31


def quantize_scale(scale, shift_cap=SHIFT_MAX):
    """Per-channel float scale -> (mult, shift) fixed-point with maximal precision.
       Picks the largest shift (<=shift_cap) that keeps |mult| within MULT_DW bits."""
    scale = np.asarray(scale, dtype=np.float64)
    mult  = np.zeros(scale.shape, dtype=np.int64)
    shift = np.zeros(scale.shape, dtype=np.int64)
    for i, s in np.ndenumerate(scale):
        if s == 0.0:
            mult[i], shift[i] = 0, 0
            continue
        a = abs(s)
        # largest sh with round(a * 2^sh) <= MULT_MAX
        sh = 0
        while sh < shift_cap and round(a * (1 << (sh + 1))) <= MULT_MAX:
            sh += 1
        m = int(round(s * (1 << sh)))
        m = max(MULT_MIN, min(MULT_MAX, m))
        mult[i], shift[i] = m, sh
    return mult, shift


def requant_hw(acc, mult, shift, bias, relu=False):
    """Bit-exact reference of convi8pc_requantize mode1 (Python ints match Verilog >>>)."""
    acc = int(acc); mult = int(mult); shift = int(shift); bias = int(bias)
    rnd = 0 if shift == 0 else (1 << (shift - 1))
    sh = ((acc * mult + rnd) >> shift) + bias        # Python >> on ints == arithmetic (floor) shift
    if relu and sh < 0:
        sh = 0
    return max(-128, min(127, sh))


def _put(row, val, lo, width):
    val &= (1 << width) - 1
    for b in range(width):
        if (val >> b) & 1:
            row[0] |= (1 << (lo + b))


def pack_group_rows(mult, shift, bias, chout, tout=TOUT):
    """Pack per-channel (mult, shift, bias) into the per-group DRAM byte stream.
       ★参数化于 tout(阵列 Tout 档):一组 = tout 个通道,行内 lane offset 随 tout:
         shift[l]=5*l, bias[l]=tout*5+16*l, mult[l]=tout*21+18*l;
         行宽 = tout*39 bit,padded to BEATS(=ceil(39/8)=5)*8*tout = 40*tout bit = 5*tout 字节。
         tout=8: 40B/组,offset 168/40(与 Tout8 的固定布局逐位一致);tout=16: 80B/组,offset 336/80。
       Returns a bytes object of length ceil(chout/tout)*(5*tout)."""
    mult  = np.asarray(mult,  dtype=np.int64).reshape(-1)
    shift = np.asarray(shift, dtype=np.int64).reshape(-1)
    bias  = np.asarray(bias,  dtype=np.int64).reshape(-1)
    row_pad_b = 5 * tout                       # BEATS(5)*8*tout/8
    off_shift = 0
    off_bias  = tout * SHFT_DW                  # tout*5
    off_mult  = tout * (SHFT_DW + BIAS_DW)      # tout*21
    ngroups = (chout + tout - 1) // tout
    out = bytearray()
    for g in range(ngroups):
        row = [0]  # mutable (tout*39)+pad-bit int in a 1-elem list
        for l in range(tout):
            co = g * tout + l
            if co >= chout:
                continue
            m = int(max(MULT_MIN, min(MULT_MAX, mult[co])))
            b = int(max(BIAS_MIN, min(BIAS_MAX, bias[co])))
            s = int(max(0, min(SHIFT_MAX, shift[co])))
            _put(row, m, off_mult  + MULT_DW * l, MULT_DW)
            _put(row, b, off_bias  + BIAS_DW * l, BIAS_DW)
            _put(row, s, off_shift + SHFT_DW * l, SHFT_DW)
        r = row[0]
        for bi in range(row_pad_b):
            out.append((r >> (8 * bi)) & 0xFF)
    return bytes(out)


def unpack_group_rows(blob, chout, tout=TOUT):
    """Inverse of pack_group_rows (for self-test): -> (mult, shift, bias) arrays."""
    row_pad_b = 5 * tout
    off_bias  = tout * SHFT_DW
    off_mult  = tout * (SHFT_DW + BIAS_DW)
    ngroups = (chout + tout - 1) // tout
    mult  = np.zeros(chout, np.int64); shift = np.zeros(chout, np.int64); bias = np.zeros(chout, np.int64)
    def sx(v, w):
        v &= (1 << w) - 1
        return v - (1 << w) if (v >> (w - 1)) & 1 else v
    for g in range(ngroups):
        r = int.from_bytes(blob[g * row_pad_b:(g + 1) * row_pad_b], "little")
        for l in range(tout):
            co = g * tout + l
            if co >= chout:
                continue
            mult[co]  = sx((r >> (off_mult + MULT_DW * l)) & ((1 << MULT_DW) - 1), MULT_DW)
            bias[co]  = sx((r >> (off_bias + BIAS_DW * l)) & ((1 << BIAS_DW) - 1), BIAS_DW)
            shift[co] = (r >> (SHFT_DW * l)) & ((1 << SHFT_DW) - 1)
    return mult, shift, bias


# ------------------------------------------------------------------ self-test
if __name__ == "__main__":
    rng = np.random.default_rng(0)
    CH = 37                                   # deliberately not a multiple of TOUT
    scale = rng.uniform(1e-4, 4.0, CH) * rng.choice([1, -1], CH)
    bias  = rng.integers(-2000, 2000, CH)

    mult, shift = quantize_scale(scale)
    blob = pack_group_rows(mult, shift, bias, CH)
    assert len(blob) == ((CH + TOUT - 1) // TOUT) * ROW_PAD_B

    # (1) pack -> unpack round-trips bit-exact
    m2, s2, b2 = unpack_group_rows(blob, CH)
    assert np.array_equal(m2, np.clip(mult, MULT_MIN, MULT_MAX))
    assert np.array_equal(s2, np.clip(shift, 0, SHIFT_MAX))
    assert np.array_equal(b2, np.clip(bias, BIAS_MIN, BIAS_MAX))

    # (2) fixed-point requant approximates the intended affine round(acc*scale)+bias
    worst = 0.0; maxerr = 0
    for co in range(CH):
        for acc in rng.integers(-40000, 40000, 200):
            hw   = requant_hw(acc, mult[co], shift[co], bias[co])
            want = max(-128, min(127, int(round(acc * scale[co])) + int(bias[co])))
            maxerr = max(maxerr, abs(hw - want))
            worst  = max(worst, abs(mult[co] / (1 << shift[co]) - scale[co]) / (abs(scale[co]) + 1e-9))
    print(f"[selftest] CH={CH} groups={(CH+TOUT-1)//TOUT} blob={len(blob)}B")
    print(f"[selftest] pack/unpack bit-exact: OK")
    print(f"[selftest] max |scale rel err| = {worst:.2e}   max |requant - ideal affine| = {maxerr} LSB")
    assert maxerr <= 1, "fixed-point requant should match the ideal affine within 1 LSB"
    print("RESULT: PASS")
