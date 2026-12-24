#!/usr/bin/env python3
# pc_unit_gen.py -- ON-SILICON per-channel requant unit test blob ("PCU1").
#   One 32->32 3x3 pad1 conv with DISTINCT per-output-channel {mult,shift,bias} (the exact params
#   that pass 288/288 in tb_convint8_pc). golden = per-channel requant. C runs it with pc_mode=1 and
#   compares byte-for-byte. Reuses tiling_unit_gen's plane/weight packers + pack_pc_params layout.
import sys, os, struct
import numpy as np
import pack_pc_params as P

TOUT, TIN = 8, 16
CIN, COUT, H, W = 32, 32, 8, 8
KX = KY = 3; PX = PY = 1; SX = SY = 1
RELU = 1; SEED = 7
HERE = os.path.dirname(os.path.abspath(__file__))
OUT = sys.argv[1] if len(sys.argv) > 1 else os.path.join(HERE, "pc_unit.bin")
rng = np.random.default_rng(SEED)

x  = rng.integers(0, 17, size=(CIN, H, W)).astype(np.int64)
Wt = rng.integers(-4, 5, size=(COUT, CIN, KY, KX)).astype(np.int64)

# distinct per-output-channel params (same as tb_convint8_pc; proven bit-exact in sim)
mult  = np.array([180 + 5 * (c % 16) for c in range(COUT)], np.int64)
shift = np.array([16 + (c % 3)       for c in range(COUT)], np.int64)
bias  = np.array([(c % 7) - 3        for c in range(COUT)], np.int64)


def conv_acc(feat, Wt):
    CI, Hh, Ww = feat.shape; CO = Wt.shape[0]
    fp = np.zeros((CI, Hh + 2 * PY, Ww + 2 * PX), np.int64)
    fp[:, PY:PY + Hh, PX:PX + Ww] = feat
    HOUT = (Hh + 2 * PY - KY) // SY + 1; WOUT = (Ww + 2 * PX - KX) // SX + 1
    cols = np.empty((CI, KY, KX, HOUT, WOUT), np.int64)
    for ky in range(KY):
        for kx in range(KX):
            cols[:, ky, kx] = fp[:, ky:ky + HOUT * SY:SY, kx:kx + WOUT * SX:SX]
    acc = (Wt.reshape(CO, CI * KY * KX) @ cols.reshape(CI * KY * KX, HOUT * WOUT)).reshape(CO, HOUT, WOUT)
    return acc, HOUT, WOUT


acc, HOUT, WOUT = conv_acc(x, Wt)
out = np.zeros((COUT, HOUT, WOUT), np.int64)
for c in range(COUT):
    for i in range(HOUT):
        for j in range(WOUT):
            out[c, i, j] = P.requant_hw(int(acc[c, i, j]), int(mult[c]), int(shift[c]), int(bias[c]), relu=bool(RELU))
print(f"PCU1: {CIN}->{COUT} {H}x{W} k{KX} -> {HOUT}x{WOUT}  out range [{out.min()},{out.max()}] nonzero={int((out!=0).sum())}/{out.size}")


def pack_conv(Wt, CHIN, Ky, Kx):
    CO = Wt.shape[0]; CI = Wt.shape[1]; CO_PAD = ((CO + TOUT - 1) // TOUT) * TOUT
    CI_DT = (CHIN + TIN - 1) // TIN; TIN_DT = (TIN + TOUT - 1) // TOUT; CO_DT = (CO_PAD + TOUT - 1) // TOUT
    o = []
    for cog in range(CO_DT):
      for cig in range(CI_DT):
       for y in range(Ky):
        for xx in range(Kx):
         for t in range(TOUT):
          for tio in range(TIN_DT):
           for lane in range(TOUT):
            tin = tio * TOUT + lane; chin = cig * TIN + tin; gco = cog * TOUT + t
            o.append(int(Wt[gco, chin, y, xx]) if (gco < CO and chin < CI) else 0)
    return np.array(o, np.int8)


def pack_planes(t):
    Cc, Hh, Ww = t.shape; cpad = ((Cc + TOUT - 1) // TOUT) * TOUT
    o = np.zeros((cpad // TOUT) * Hh * Ww * TOUT, np.int8)
    for c in range(Cc):
        for y in range(Hh):
            for w in range(Ww):
                o[((c // TOUT) * Hh * Ww + y * Ww + w) * TOUT + (c % TOUT)] = int(t[c, y, w])
    return o


param_blob = P.pack_group_rows(mult, shift, bias, COUT)      # per-group 40B rows (matches RTL DMA)
segs = [pack_planes(x).tobytes(), pack_conv(Wt, CIN, KY, KX).tobytes(),
        param_blob, pack_planes(out).tobytes()]

def pad16(n): return (n + 15) & ~15
NHDR = 8   # magic + CIN,COUT,H,W,Kx,Ky,relu
hdr_len = 4 * NHDR + len(segs) * 8
off = pad16(hdr_len); offl = []
for s in segs: offl.append((off, len(s))); off = pad16(off + len(s))
blob  = struct.pack("<I", 0x50435531)                        # "PCU1"
blob += struct.pack("<7I", CIN, COUT, H, W, KX, KY, RELU)
for o, l in offl: blob += struct.pack("<II", o, l)
blob += b"\x00" * (offl[0][0] - len(blob))
for s, (o, l) in zip(segs, offl): blob += s + b"\x00" * (pad16(o + l) - (o + l))
open(OUT, "wb").write(blob)
print(f"{OUT}: {len(blob)} B  segs: x@{offl[0][0]} wt@{offl[1][0]} param@{offl[2][0]}({len(param_blob)}B) gold@{offl[3][0]}")
