#!/usr/bin/env python3
# layer_test.py L [OUT.bin] -- emit a PCU1 blob for VGG conv layer L (0..12): input = the HW-exact
#   chain up to L on img0, plus L's weights/params + golden. Run with acc_pc_tiled (isolates one
#   layer's tiled per-channel conv, no preceding VGG chain). Localizes L7+ failures.
import os, sys, struct
import numpy as np
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import pack_pc_params as P
TOUT,TIN=8,16
HERE=os.path.dirname(os.path.abspath(__file__))
L=int(sys.argv[1]); OUT=sys.argv[2] if len(sys.argv)>2 else os.path.join(HERE,f"layer{L}.bin")
IMG=int(sys.argv[3]) if len(sys.argv)>3 else 0
d=np.load(os.path.join(HERE,"vgg16_pc.npz"))
Xq=d["Xq"].astype(np.int64)
W=[d[f"W_{i}"].astype(np.int64) for i in range(13)]
M=[d[f"M_{i}"] for i in range(13)]; S=[d[f"S_{i}"] for i in range(13)]; B=[d[f"B_{i}"] for i in range(13)]
WIDTHS=[64,64,128,128,256,256,256,512,512,512,512,512,512]; POOL_AFTER={1,3,6,9,12}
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
def maxpool(f): C,H,Wd=f.shape; return f.reshape(C,H//2,2,Wd//2,2).max(axis=(2,4))
# run chain up to layer L's INPUT
h=Xq[IMG]
for i in range(L):
    h=conv_pc(h,W[i],M[i],S[i],B[i])
    if i in POOL_AFTER: h=maxpool(h)
CIN=h.shape[0]; H=h.shape[1]; CO=WIDTHS[L]
CIN_PAD=((CIN+TIN-1)//TIN)*TIN
lin=np.zeros((CIN_PAD,H,H),np.int64); lin[:CIN]=h        # pad input channels to a TIN multiple
Wp=np.pad(W[L],((0,0),(0,CIN_PAD-W[L].shape[1]),(0,0),(0,0)))   # pad weight input channels to match
out=conv_pc(lin, Wp, M[L],S[L],B[L])
print(f"layer {L}: {CIN}(pad{CIN_PAD})->{CO} {H}x{H}  out range[{out.min()},{out.max()}] nz={int((out!=0).sum())}/{out.size}")

def pack_conv(Wt,CHIN):
    CO_=Wt.shape[0];CI=Wt.shape[1];CO_PAD=((CO_+TOUT-1)//TOUT)*TOUT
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
            o.append(int(Wt[gco,chin,y,xx]) if (gco<CO_ and chin<CI) else 0)
    return np.array(o,np.int8)
def pack_planes(t):
    Cc,Hh,Ww=t.shape;cpad=((Cc+TOUT-1)//TOUT)*TOUT
    o=np.zeros((cpad//TOUT)*Hh*Ww*TOUT,np.int8)
    for c in range(Cc):
        for y in range(Hh):
            for w in range(Ww): o[((c//TOUT)*Hh*Ww+y*Ww+w)*TOUT+(c%TOUT)]=int(t[c,y,w])
    return o
mm2=(M[L]//2+1).astype(M[L].dtype)
segs=[pack_planes(lin).tobytes(), pack_conv(Wp,CIN_PAD).tobytes(), P.pack_group_rows(M[L],S[L],B[L],CO),
      pack_planes(out).tobytes(), P.pack_group_rows(mm2,S[L],B[L],CO)]
def pad16(n):return (n+15)&~15
NHDR=8;hdr=4*NHDR+len(segs)*8;off=pad16(hdr);offl=[]
for s in segs: offl.append((off,len(s)));off=pad16(off+len(s))
blob=struct.pack("<I",0x50435531)+struct.pack("<7I",CIN_PAD,CO,H,H,3,3,1)
for o,l in offl: blob+=struct.pack("<II",o,l)
blob+=b"\x00"*(offl[0][0]-len(blob))
for s,(o,l) in zip(segs,offl): blob+=s+b"\x00"*(pad16(o+l)-(o+l))
open(OUT,"wb").write(blob)
print(f"{OUT}: {len(blob)}B  (layer {L}: {CIN_PAD}->{CO} {H}x{H})")
