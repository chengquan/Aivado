#!/usr/bin/env python3
# tiling_unit_gen.py -- CHout weight-tiling unit test: one 512->512 3x3 conv whose weights
#   (2.25MB) exceed the 128KB on-chip cache, so it must be computed in output-channel batches.
#   Validates the baremetal tiling (weight-slice + output-group offset) bit-exact. "TIL1" blob.
import sys, os, struct
import numpy as np
TOUT,TIN=8,16
CIN,COUT,H,W=512,512,4,4
SHIFT=8; SEED=5
HERE=os.path.dirname(os.path.abspath(__file__))
OUT=sys.argv[1] if len(sys.argv)>1 else os.path.join(HERE,"tiling_unit.bin")
rng=np.random.default_rng(SEED)
x =rng.integers(0,17,size=(CIN,H,W)).astype(np.int64)
Wt=rng.integers(-4,5,size=(COUT,CIN,3,3)).astype(np.int64)

def conv(feat,Wt,shift,relu):
    CI,Hh,Ww=feat.shape; CO=Wt.shape[0]; Px=Py=1
    fp=np.zeros((CI,Hh+2,Ww+2),np.int64); fp[:,1:1+Hh,1:1+Ww]=feat
    cols=np.empty((CI,3,3,Hh,Ww),np.int64)
    for ky in range(3):
        for kx in range(3): cols[:,ky,kx]=fp[:, ky:ky+Hh, kx:kx+Ww]
    acc=(Wt.reshape(CO,CI*9)@cols.reshape(CI*9,Hh*Ww)).reshape(CO,Hh,Ww)
    b=1<<(shift-1); o=(acc+b)>>shift
    if relu: o=np.maximum(o,0)
    return np.clip(o,-128,127).astype(np.int64)
out=conv(x,Wt,SHIFT,relu=True)
print(f"TIL1: {CIN}->{COUT} {H}x{W}  weight={COUT*CIN*9} bytes (>128KB)  out nonzero={int((out!=0).sum())}/{out.size}")

def pack_conv(Wt,CHIN,Ky,Kx):
    CO=Wt.shape[0]; CI=Wt.shape[1]; CO_PAD=((CO+TOUT-1)//TOUT)*TOUT
    CI_DT=(CHIN+TIN-1)//TIN; TIN_DT=(TIN+TOUT-1)//TOUT; CO_DT=(CO_PAD+TOUT-1)//TOUT
    o=[]
    for cog in range(CO_DT):
     for cig in range(CI_DT):
      for y in range(Ky):
       for xx in range(Kx):
        for t in range(TOUT):
         for tio in range(TIN_DT):
          for lane in range(TOUT):
            tin=tio*TOUT+lane; chin=cig*TIN+tin; gco=cog*TOUT+t
            o.append(int(Wt[gco,chin,y,xx]) if (gco<CO and chin<CI) else 0)
    return np.array(o,np.int8)
def pack_planes(t):
    Cc,Hh,Ww=t.shape; cpad=((Cc+TOUT-1)//TOUT)*TOUT
    o=np.zeros((cpad//TOUT)*Hh*Ww*TOUT,np.int8)
    for c in range(Cc):
        for y in range(Hh):
            for w in range(Ww):
                o[((c//TOUT)*Hh*Ww+y*Ww+w)*TOUT+(c%TOUT)]=int(t[c,y,w])
    return o
segs=[pack_planes(x).tobytes(), pack_conv(Wt,CIN,3,3).tobytes(), pack_planes(out).tobytes()]
def pad16(n): return (n+15)&~15
NHDR=7   # magic + CIN,COUT,H,W,SHIFT,relu
hdr_len=4*NHDR+len(segs)*8
off=pad16(hdr_len); offl=[]
for s in segs: offl.append((off,len(s))); off=pad16(off+len(s))
blob=struct.pack("<I",0x54494C31)                              # "TIL1"
blob+=struct.pack("<6I",CIN,COUT,H,W,SHIFT,1)
for o,l in offl: blob+=struct.pack("<II",o,l)
blob+=b"\x00"*(offl[0][0]-len(blob))
for s,(o,l) in zip(segs,offl): blob+=s+b"\x00"*(pad16(o+l)-(o+l))
open(OUT,"wb").write(blob)
print(f"{OUT}: {len(blob)} B  (x off={offl[0][0]} wt off={offl[1][0]} out off={offl[2][0]})")
