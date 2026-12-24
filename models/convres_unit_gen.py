#!/usr/bin/env python3
# convres_unit_gen.py -- deterministic convint8 + INT8 residual-add UNIT TEST blob.
#   Isolates the convint8 res_add datapath (reg27=RES_BASE, reg33=0x51F bit10) for
#   an on-board bit-exact check, before wrapping it in a trained residual net.
#
#   Math (matches tb_convint8 / host_check_int8 fixed-point, requant bias = 2^(shift-1)):
#     conv_acc[co,h,w] = sum_{ci,ky,kx} feat[ci, h+ky-1, w+kx-1] * W[co,ci,ky,kx]   (3x3, pad1, s1)
#     conv_out         = clamp_i8( relu?( (conv_acc + 2^(shift-1)) >> shift ) )       # Conv_relu
#     out              = clamp_i8( relu?( conv_out + res[co,h,w] ) )                   # ResAdd_relu
#
#   Blob "CRU1": header + segments feat / wt(MAC stream order) / res / golden, all
#   in the exact layouts run_convint8_batch uses (zero-copy, same as validated MNIST path).
#
#   usage: python3 convres_unit_gen.py [out=convres_unit.bin]
import sys, os, struct
import numpy as np

TOUT, TIN = 8, 16
CHIN, CHOUT, H, W = 16, 16, 8, 8
SHIFT = 8
CONV_RELU = 0      # reg16[0]: residual sees raw requantized conv (ResNet: relu is after the add)
RESADD_RELU = 0    # reg28[0]: pure add first (cleanest test of signed add + INT8 saturate)
SEED = 1234

HERE = os.path.dirname(os.path.abspath(__file__))
OUT = sys.argv[1] if len(sys.argv) > 1 else os.path.join(HERE, "convres_unit.bin")

rng = np.random.default_rng(SEED)
# feat: INT8 activations (nonneg like real convint8 inputs), weights small signed, res full-range
feat = rng.integers(0, 33, size=(CHIN, H, W)).astype(np.int8)          # 0..32
wt   = rng.integers(-8, 9, size=(CHOUT, CHIN, 3, 3)).astype(np.int8)   # -8..8
res  = rng.integers(-128, 128, size=(CHOUT, H, W)).astype(np.int8)     # full INT8 range (stress saturate)

def clamp_i8(v): return int(max(-128, min(127, v)))
def requant(acc, shift, relu):
    bias = (1 << (shift-1)) if shift > 0 else 0
    sh = (int(acc) + bias) >> shift    # python >> on int is arithmetic (floor), matches Verilog >>>
    if relu and sh < 0: sh = 0
    return clamp_i8(sh)

# golden
golden = np.zeros((CHOUT, H, W), np.int8)
n_conv_sat = n_res_sat = 0
for co in range(CHOUT):
    for h in range(H):
        for w in range(W):
            acc = 0
            for ci in range(CHIN):
                for ky in range(3):
                    hi = h + ky - 1
                    if hi < 0 or hi >= H: continue
                    for kx in range(3):
                        wi = w + kx - 1
                        if wi < 0 or wi >= W: continue
                        acc += int(feat[ci, hi, wi]) * int(wt[co, ci, ky, kx])
            cout = requant(acc, SHIFT, CONV_RELU)
            if cout in (-128, 127): n_conv_sat += 1
            s = cout + int(res[co, h, w])
            if RESADD_RELU and s < 0: s = 0
            o = clamp_i8(s)
            if s != o: n_res_sat += 1
            golden[co, h, w] = o

# ---- packing (byte-identical to run_convint8_batch layouts) ----
def pack_conv(Wt, ky, kx):     # -> MAC stream order (from pack_hw_blob.py)
    CO, CI = Wt.shape[0], Wt.shape[1]
    CO_PAD = ((CO+TOUT-1)//TOUT)*TOUT
    CI_DT=(CI+TIN-1)//TIN; TIN_DT=(TIN+TOUT-1)//TOUT; CO_DT=(CO_PAD+TOUT-1)//TOUT
    out=[]
    for cog in range(CO_DT):
     for cig in range(CI_DT):
      for y in range(ky):
       for x in range(kx):
        for t in range(TOUT):
         for tio in range(TIN_DT):
          for lane in range(TOUT):
            tin=tio*TOUT+lane; chin=cig*TIN+tin; gco=cog*TOUT+t
            out.append(int(Wt[gco,chin,y,x]) if (gco<CO and chin<CI) else 0)
    return np.array(out, np.int8)

def pack_planes(t):            # feat/res/out layout: (c/Tout)*H*W*Tout + (h*Wd+w)*Tout + c%Tout
    C, Hd, Wd = t.shape
    C_PAD = ((C+TOUT-1)//TOUT)*TOUT
    out = np.zeros((C_PAD//TOUT)*Hd*Wd*TOUT, np.int8)
    for c in range(C):
        for h in range(Hd):
            for w in range(Wd):
                out[((c//TOUT)*Hd*Wd + h*Wd + w)*TOUT + (c%TOUT)] = t[c,h,w]
    return out

seg_feat = pack_planes(feat).tobytes()
seg_wt   = pack_conv(wt,3,3).tobytes()
seg_res  = pack_planes(res).tobytes()
seg_gold = pack_planes(golden).tobytes()
segs = [seg_feat, seg_wt, seg_res, seg_gold]

def pad16(n): return (n+15) & ~15
# header: magic, chin,chout,H,W, shift, conv_relu, resadd_relu, then 4*(off,len)
hdr_len = 4 + 8*4 + 4*8
off = pad16(hdr_len); offlens=[]
for s in segs:
    offlens.append((off, len(s))); off = pad16(off+len(s))
blob  = struct.pack("<I", 0x43525531)   # "CRU1"
blob += struct.pack("<8I", CHIN, CHOUT, H, W, SHIFT, CONV_RELU, RESADD_RELU, 0)
for o,l in offlens: blob += struct.pack("<II", o, l)
blob += b"\x00"*(offlens[0][0]-len(blob))
for s,(o,l) in zip(segs, offlens):
    blob += s + b"\x00"*(pad16(o+l)-(o+l))
open(OUT,"wb").write(blob)

names=["feat","wt","res","golden"]
print(f"{OUT}: {len(blob)} B (CRU1)  CHIN={CHIN} CHOUT={CHOUT} {H}x{W} shift={SHIFT} conv_relu={CONV_RELU} resadd_relu={RESADD_RELU}")
for nm,(o,l) in zip(names, offlens): print(f"  {nm:6s} off=0x{o:04X} len={l}")
print(f"stress: conv-saturated outputs={n_conv_sat}/{CHOUT*H*W}, res-add-saturated={n_res_sat}/{CHOUT*H*W}")
print(f"golden range [{int(golden.min())},{int(golden.max())}]  nonzero={int((golden!=0).sum())}")
