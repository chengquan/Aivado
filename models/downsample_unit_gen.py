#!/usr/bin/env python3
# downsample_unit_gen.py -- ResNet downsample-block HARDWARE unit test (numpy, no dataset).
#   Exercises the NEW convint8 capabilities for B2: stride-2 3x3 conv, 1x1 stride-2 skip conv,
#   and res_add combining them -- the one hardware piece the identity-only bring-up net didn't use.
#
#   block(x: Cin,H,W):
#     a    = ReLU( conv3x3_s2(x, W1) )                 # main, downsample  -> Cout,H/2,W/2
#     skip = conv1x1_s2(x, Wsk)                        # skip, project+downsample
#     out  = ReLU( conv3x3_s1(a, W2) + skip )          # conv2 + res_add(skip)
#   "DSU1" blob: header + x, W1(3x3), W2(3x3), Wsk(1x1), skip(golden), out(golden).
#   usage: python3 downsample_unit_gen.py [out=downsample_unit.bin]
import sys, os, struct
import numpy as np
TOUT, TIN = 8, 16
CIN, COUT, H, W = 16, 32, 8, 8
HO, WO = H//2, W//2
S1, S2, SSK = 8, 8, 8       # requant shifts (conv1, conv2, skip)
SEED = 99
HERE=os.path.dirname(os.path.abspath(__file__))
OUT=sys.argv[1] if len(sys.argv)>1 else os.path.join(HERE,"downsample_unit.bin")
rng=np.random.default_rng(SEED)
x   = rng.integers(0,33,size=(CIN,H,W)).astype(np.int64)
W1  = rng.integers(-8,9,size=(COUT,CIN,3,3)).astype(np.int64)     # conv1 3x3
W2  = rng.integers(-8,9,size=(COUT,COUT,3,3)).astype(np.int64)    # conv2 3x3
Wsk = rng.integers(-8,9,size=(COUT,CIN,1,1)).astype(np.int64)     # skip 1x1

def clamp_i8(v): return int(max(-128,min(127,int(v))))
def requant(acc,shift,relu):
    bias=(1<<(shift-1)) if shift>0 else 0; sh=(int(acc)+bias)>>shift
    if relu and sh<0: sh=0
    return clamp_i8(sh)
def conv(feat,Wt,Kx,Ky,Sx,Sy,Px,Py,shift,relu,res=None,res_relu=False):
    CI,Hh,Ww=feat.shape; CO=Wt.shape[0]
    Ho=(Hh+2*Py-Ky)//Sy+1; Wo=(Ww+2*Px-Kx)//Sx+1
    out=np.zeros((CO,Ho,Wo),np.int64)
    for co in range(CO):
        for ho in range(Ho):
            for wo in range(Wo):
                acc=0
                for ci in range(CI):
                    for ky in range(Ky):
                        hi=ho*Sy+ky-Py
                        if hi<0 or hi>=Hh: continue
                        for kx in range(Kx):
                            wi=wo*Sx+kx-Px
                            if wi<0 or wi>=Ww: continue
                            acc+=int(feat[ci,hi,wi])*int(Wt[co,ci,ky,kx])
                v=requant(acc,shift,relu)
                if res is not None:
                    v=clamp_i8(v+int(res[co,ho,wo]))
                    if res_relu and v<0: v=0
                    v=clamp_i8(v)
                out[co,ho,wo]=v
    return out

a    = conv(x,  W1,3,3,2,2,1,1,S1,relu=True)                    # main s2 -> 4x4
skip = conv(x,  Wsk,1,1,2,2,0,0,SSK,relu=False)                 # skip 1x1 s2 -> 4x4
out  = conv(a,  W2,3,3,1,1,1,1,S2,relu=False,res=skip,res_relu=True)  # conv2 + res_add(skip)
nz=int((out!=0).sum()); sat=int(((out==127)|(out==-128)).sum())
print(f"DSU1: CIN={CIN} COUT={COUT} {H}x{W}->{HO}x{WO}  out nonzero={nz}/{COUT*HO*WO} sat={sat}")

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

segs=[pack_planes(x).tobytes(), pack_conv(W1,CIN,3,3).tobytes(), pack_conv(W2,COUT,3,3).tobytes(),
      pack_conv(Wsk,CIN,1,1).tobytes(), pack_planes(skip).tobytes(), pack_planes(out).tobytes()]
def pad16(n): return (n+15)&~15
NHDR=11   # magic + CIN,COUT,H,W,HO,WO,S1,S2,SSK,resadd_relu
hdr_len=4*NHDR+len(segs)*8
off=pad16(hdr_len); offl=[]
for s in segs: offl.append((off,len(s))); off=pad16(off+len(s))
blob=struct.pack("<I",0x44535531)                              # "DSU1"
blob+=struct.pack("<10I",CIN,COUT,H,W,HO,WO,S1,S2,SSK,1)
for o,l in offl: blob+=struct.pack("<II",o,l)
blob+=b"\x00"*(offl[0][0]-len(blob))
for s,(o,l) in zip(segs,offl): blob+=s+b"\x00"*(pad16(o+l)-(o+l))
open(OUT,"wb").write(blob)
names=["x","W1","W2","Wsk","skip_gold","out_gold"]
print(f"{OUT}: {len(blob)} B")
for nm,(o,l) in zip(names,offl): print(f"  {nm:10s} off=0x{o:04X} len={l}")
