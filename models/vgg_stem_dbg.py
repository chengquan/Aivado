#!/usr/bin/env python3
# vgg_stem_dbg.py -- isolate VGG layer-0 (stem 16->64 3x3) as a PCU1 blob for acc_pc_unit.c.
#   Uses img0's real input + stem weights/params from vgg16_pc.npz. If acc_pc_unit passes on this,
#   layer 0 per-channel is bit-exact on HW and the VGG mismatch is a LATER layer / chaining issue.
import os, sys, struct
import numpy as np
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import pack_pc_params as P
TOUT,TIN=8,16
HERE=os.path.dirname(os.path.abspath(__file__))
d=np.load(os.path.join(HERE,"vgg16_pc.npz"))
Xq=d["Xq"].astype(np.int64)            # (N,3,32,32) INT8 input
W0=d["W_0"].astype(np.int64)           # (64,3,3,3)
M0,S0,B0=d["M_0"],d["S_0"],d["B_0"]
CIN,COUT,H,W=16,64,32,32; KX=KY=3
x3=Xq[0]                                # img0, 3ch
x=np.zeros((CIN,H,W),np.int64); x[:3]=x3           # pad 3->16
W16=np.zeros((COUT,CIN,3,3),np.int64); W16[:,:3]=W0  # pad weight 3->16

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
out=conv_pc(x,W16,M0,S0,B0)
print(f"stem out range [{out.min()},{out.max()}] nz={int((out!=0).sum())}/{out.size}")

def pack_conv(Wt,CHIN,Ky,Kx):
    CO=Wt.shape[0];CI=Wt.shape[1];CO_PAD=((CO+TOUT-1)//TOUT)*TOUT
    CI_DT=(CHIN+TIN-1)//TIN;TIN_DT=(TIN+TOUT-1)//TOUT;CO_DT=(CO_PAD+TOUT-1)//TOUT
    o=[]
    for cog in range(CO_DT):
     for cig in range(CI_DT):
      for y in range(Ky):
       for xx in range(Kx):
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
param=P.pack_group_rows(M0,S0,B0,COUT)
segs=[pack_planes(x).tobytes(), pack_conv(W16,CIN,KY,KX).tobytes(), param, pack_planes(out).tobytes()]
def pad16(n):return (n+15)&~15
NHDR=8;hdr=4*NHDR+len(segs)*8;off=pad16(hdr);offl=[]
for s in segs: offl.append((off,len(s)));off=pad16(off+len(s))
blob=struct.pack("<I",0x50435531)+struct.pack("<7I",CIN,COUT,H,W,KX,KY,1)
for o,l in offl: blob+=struct.pack("<II",o,l)
blob+=b"\x00"*(offl[0][0]-len(blob))
for s,(o,l) in zip(segs,offl): blob+=s+b"\x00"*(pad16(o+l)-(o+l))
OUT=sys.argv[1] if len(sys.argv)>1 else os.path.join(HERE,"vgg_stem.bin")
open(OUT,"wb").write(blob)
print(f"{OUT}: {len(blob)} B  (VGG stem as PCU1: {CIN}->{COUT} {H}x{W})")
