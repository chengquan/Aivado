#!/usr/bin/env python3
# -----------------------------------------------------------------
# pack_miniresnet.py -- read miniresnet_int8.npz, compute the host golden (pure INT8 sim
#   == hardware fixed-point incl. convint8 res_add), and pack the "MRN1" hardware blob.
#
#   Layouts byte-identical to run_convint8_batch / acc_convres_unit.c:
#     weights  -> MAC stream order (pack_conv)          feat/res/out -> (c/8)*H*W*8+(h*W+w)*8+c%8
#   Stem is padded to CHIN=16 (RGB in ch0..2, zeros in 3..15) so EVERY conv is the
#   validated CHIN=16 shape -- no special single-channel path.
#
#   usage: python3 pack_miniresnet.py [npz=miniresnet_int8.npz] [out=miniresnet.bin]
# -----------------------------------------------------------------
import sys, os, struct
import numpy as np

TOUT, TIN = 8, 16
HERE = os.path.dirname(os.path.abspath(__file__))
NPZ = sys.argv[1] if len(sys.argv) > 1 else os.path.join(HERE, "miniresnet_int8.npz")
OUT = sys.argv[2] if len(sys.argv) > 2 else os.path.join(HERE, "miniresnet.bin")
GAP_SHIFT = 10   # 32x32 -> mean = sum>>10
RESADD_RELU = 1

d = np.load(NPZ)
Ws, W1, W2, Wfc = d["Ws"], d["W1"], d["W2"], d["Wfc"]      # [C,3,3,3] [C,C,3,3] [C,C,3,3] [100,C]
Xq, Y = d["Xq"], d["Y"]                                     # [N,3,32,32] int8, [N] int32
C = int(d["C"]); s_stem, s1, s2 = int(d["s_stem"]), int(d["s1"]), int(d["s2"])
N, H, W = Xq.shape[0], Xq.shape[2], Xq.shape[3]
NCLS = Wfc.shape[0]
print(f"npz: C={C} N={N} {H}x{W} shifts={s_stem},{s1},{s2} train_acc={float(d['acc']):.2f}%")

def clamp_i8(v): return int(max(-128, min(127, int(v))))
def requant(acc, shift, relu):
    bias = (1 << (shift-1)) if shift > 0 else 0
    sh = (int(acc) + bias) >> shift
    if relu and sh < 0: sh = 0
    return clamp_i8(sh)
def conv_i8(feat, Wt, shift, relu, res=None, res_relu=False):   # feat[CI,H,W], Wt[CO,CI,3,3], pad1 s1
    CI, Hh, Ww = feat.shape; CO = Wt.shape[0]
    out = np.zeros((CO, Hh, Ww), np.int64)
    for co in range(CO):
        for y in range(Hh):
            for x in range(Ww):
                acc = 0
                for ci in range(CI):
                    for ky in range(3):
                        hi = y+ky-1
                        if hi < 0 or hi >= Hh: continue
                        for kx in range(3):
                            wi = x+kx-1
                            if wi < 0 or wi >= Ww: continue
                            acc += int(feat[ci,hi,wi])*int(Wt[co,ci,ky,kx])
                v = requant(acc, shift, relu)
                if res is not None:
                    v = clamp_i8(v + int(res[co,y,x]))
                    if res_relu and v < 0: v = 0
                    v = clamp_i8(v)
                out[co,y,x] = v
    return out.astype(np.int64)

# ---- host golden ----
preds = np.zeros(N, np.int32)
res0 = None
for n in range(N):
    img = Xq[n].astype(np.int64)                    # [3,32,32]
    h = conv_i8(img, Ws.astype(np.int64), s_stem, relu=True)               # stem (CHIN=3 == padded-16 w/ zero w)
    a = conv_i8(h,   W1.astype(np.int64), s1, relu=True)                   # block conv1
    r = conv_i8(a,   W2.astype(np.int64), s2, relu=False, res=h, res_relu=bool(RESADD_RELU))
    if n == 0: res0 = r.copy()
    gap = (r.reshape(C, -1).sum(axis=1) >> GAP_SHIFT).astype(np.int64)      # [C]
    logit = (Wfc.astype(np.int64) @ gap)                                    # [NCLS]
    preds[n] = int(np.argmax(logit))
gold_acc = 100.0*np.mean(preds == Y)
print(f"host golden: acc={gold_acc:.1f}% ({int((preds==Y).sum())}/{N})  preds={list(preds[:20])}")
print(f"            truths={list(Y[:20])}")

# ---- packing ----
def pack_conv(Wt, CHIN):     # Wt[CO,CIN,3,3] -> MAC stream order, weights padded to TIN over CHIN
    CO = Wt.shape[0]; CI = Wt.shape[1]
    CO_PAD = ((CO+TOUT-1)//TOUT)*TOUT
    CI_DT=(CHIN+TIN-1)//TIN; TIN_DT=(TIN+TOUT-1)//TOUT; CO_DT=(CO_PAD+TOUT-1)//TOUT
    out=[]
    for cog in range(CO_DT):
     for cig in range(CI_DT):
      for y in range(3):
       for x in range(3):
        for t in range(TOUT):
         for tio in range(TIN_DT):
          for lane in range(TOUT):
            tin=tio*TOUT+lane; chin=cig*TIN+tin; gco=cog*TOUT+t
            out.append(int(Wt[gco,chin,y,x]) if (gco<CO and chin<CI) else 0)
    return np.array(out, np.int8)

def pack_planes(t, cpad):    # t[C,H,W] -> (c/8)*H*W*8+(h*W+w)*8+c%8, channels padded to cpad
    Cc, Hh, Ww = t.shape
    out = np.zeros((cpad//TOUT)*Hh*Ww*TOUT, np.int8)
    for c in range(Cc):
        for y in range(Hh):
            for x in range(Ww):
                out[((c//TOUT)*Hh*Ww + y*Ww + x)*TOUT + (c%TOUT)] = int(t[c,y,x])
    return out

# stem weights padded to CHIN=16 (zeros ch3..15); images padded to 16 channels
Ws16 = np.zeros((C, 16, 3, 3), np.int8); Ws16[:, :3] = Ws
seg_ws  = pack_conv(Ws16, 16).tobytes()
seg_w1  = pack_conv(W1, C).tobytes()
seg_w2  = pack_conv(W2, C).tobytes()
seg_wfc = np.ascontiguousarray(Wfc, np.int8).tobytes()           # [NCLS,C] plain
img_group = 16
testx = b"".join(pack_planes(np.pad(Xq[n], ((0,img_group-3),(0,0),(0,0))), img_group).tobytes() for n in range(N))
seg_testy = Y.astype(np.int32).tobytes()
seg_pred  = preds.astype(np.int32).tobytes()
seg_res0  = pack_planes(res0.astype(np.int8), ((C+TOUT-1)//TOUT)*TOUT).tobytes()
segs = [seg_ws, seg_w1, seg_w2, seg_wfc, testx, seg_testy, seg_pred, seg_res0]

def pad16(n): return (n+15)&~15
NHDR = 12                          # magic + 11 fields
hdr_len = 4*NHDR + len(segs)*8
off = pad16(hdr_len); offlens=[]
for s in segs:
    offlens.append((off, len(s))); off = pad16(off+len(s))
blob  = struct.pack("<I", 0x4D524E31)                               # "MRN1"
blob += struct.pack("<11I", N, C, NCLS, 16, H, W, s_stem, s1, s2, RESADD_RELU, GAP_SHIFT)
for o,l in offlens: blob += struct.pack("<II", o, l)
blob += b"\x00"*(offlens[0][0]-len(blob))
for s,(o,l) in zip(segs, offlens):
    blob += s + b"\x00"*(pad16(o+l)-(o+l))
open(OUT,"wb").write(blob)
names=["w_stem","w1","w2","w_fc","testx","testy","gold_pred","gold_res0"]
print(f"{OUT}: {len(blob)} B (MRN1)")
for nm,(o,l) in zip(names, offlens): print(f"  {nm:9s} off=0x{o:05X} len={l}")
