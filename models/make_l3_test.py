#!/usr/bin/env python3
# make_l3_test.py -- isolate whether the L3 on-board fail is CHIN=128 or TILING.
#   Builds img0's L3 input (run L0,L1,pool,L2), then emits TWO PCU1 blobs:
#     l3_half.bin : 128->64  (NOT tiled: per_cog*8groups=73KB<128KB) -> tests CHIN=128 alone
#     l3_full.bin : 128->128 (TILED) -> tests tiling+per-channel  (run via acc_vgg style? no: needs tiling)
#   acc_pc_unit runs l3_half (single run_ci8_pc, no tiling). If PASS -> CHIN fine, bug is TILING.
import os, sys, struct
import numpy as np
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import pack_pc_params as P
TOUT,TIN=8,16
HERE=os.path.dirname(os.path.abspath(__file__))
d=np.load(os.path.join(HERE,"vgg16_pc.npz"))
Xq=d["Xq"].astype(np.int64)
W=[d[f"W_{i}"].astype(np.int64) for i in range(13)]
M=[d[f"M_{i}"] for i in range(13)]; S=[d[f"S_{i}"] for i in range(13)]; B=[d[f"B_{i}"] for i in range(13)]
def conv_pc(feat,Wt,mult,shift,bias):
    CI,Hh,Ww=feat.shape; CO=Wt.shape[0]
    fp=np.zeros((CI,Hh+2,Ww+2),np.int64); fp[:,1:1+Hh,1:1+Ww]=feat
    cols=np.empty((CI,3,3,Hh,Ww),np.int64)
    for ky in range(3):
        for kx in range(3): cols[:,ky,kx]=fp[:,ky:ky+Hh,kx:kx+Ww]
    acc=(Wt.reshape(CO,CI*9)@cols.reshape(CI*9,Hh*Ww)).reshape(CO,Hh,Ww)
    o=np.empty_like(acc)
    for c in range(CO):
        m=int(mult[c]);s=int(shift[c]);b=int(bias[c]);rnd=0 if s==0 else (1<<(s-1))
        sh=((acc[c]*m+rnd)>>s)+b; o[c]=np.clip(np.maximum(sh,0),-128,127)
    return o.astype(np.int64)
def maxpool(f): C,H,W=f.shape; return f.reshape(C,H//2,2,W//2,2).max(axis=(2,4))
# img0 -> L3 input (128x16x16)
h=Xq[0]
h=conv_pc(h,W[0],M[0],S[0],B[0]); h=conv_pc(h,W[1],M[1],S[1],B[1]); h=maxpool(h)  # L0,L1,pool
h=conv_pc(h,W[2],M[2],S[2],B[2])                                                    # L2 -> 128x16x16
l3in=h
print(f"L3 input {l3in.shape} range [{l3in.min()},{l3in.max()}]")

def pack_conv(Wt,CHIN):
    CO=Wt.shape[0];CI=Wt.shape[1];CO_PAD=((CO+TOUT-1)//TOUT)*TOUT
    CI_DT=(CHIN+TIN-1)//TIN;TIN_DT=(TIN+TOUT-1)//TOUT;CO_DT=(CO_PAD+TOUT-1)//TOUT
    o=[]
    for cog in range(CO_DT):
     for cig in range(CI_DT):
      for y in range(3):
       for xx in range(3):
        for t in range(TOUT):
         for tio in range(TIN_DT):
          for lane in range(TOUT):
            tin=tio*TOUT+lane;chin=cig*TIN+tin;gco=cog*TOUT+t
            o.append(int(Wt[gco,chin,y,xx]) if (gco<CO and chin<CI) else 0)
    return np.array(o,np.int8)
def pack_planes(t):
    Cc,Hh,Ww=t.shape;cpad=((Cc+TOUT-1)//TOUT)*TOUT
    o=np.zeros((cpad//TOUT)*Hh*Ww*TOUT,np.int8)
    for c in range(Cc):
        for y in range(Hh):
            for w in range(Ww): o[((c//TOUT)*Hh*Ww+y*Ww+w)*TOUT+(c%TOUT)]=int(t[c,y,w])
    return o
def emit(fn,CO):
    Wt=W[3][:CO]; mm=M[3][:CO]; ss=S[3][:CO]; bb=B[3][:CO]
    out=conv_pc(l3in,Wt,mm,ss,bb)
    # param_wrong: deliberately DIFFERENT (mult halved) -> if a warmup conv with this leaks into the
    # real conv, the output visibly changes. seg[4].
    mm2=(mm//2+1).astype(mm.dtype)
    segs=[pack_planes(l3in).tobytes(), pack_conv(Wt,128).tobytes(), P.pack_group_rows(mm,ss,bb,CO),
          pack_planes(out).tobytes(), P.pack_group_rows(mm2,ss,bb,CO)]
    def pad16(n):return (n+15)&~15
    NHDR=8;hdr=4*NHDR+len(segs)*8;off=pad16(hdr);offl=[]
    for s in segs: offl.append((off,len(s)));off=pad16(off+len(s))
    blob=struct.pack("<I",0x50435531)+struct.pack("<7I",128,CO,16,16,3,3,1)
    for o,l in offl: blob+=struct.pack("<II",o,l)
    blob+=b"\x00"*(offl[0][0]-len(blob))
    for s,(o,l) in zip(segs,offl): blob+=s+b"\x00"*(pad16(o+l)-(o+l))
    open(fn,"wb").write(blob); print(f"{fn}: {len(blob)}B  128->{CO}  out nz={int((out!=0).sum())}/{out.size}")
emit(sys.argv[1] if len(sys.argv)>1 else os.path.join(HERE,"l3_half.bin"), int(sys.argv[2]) if len(sys.argv)>2 else 64)
