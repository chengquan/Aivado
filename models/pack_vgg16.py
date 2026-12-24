#!/usr/bin/env python3
# pack_vgg16.py -- host golden + "VGG1" blob for VGG-16 (13 conv + 5 maxpool + GAP + FC).
#   Vectorized int golden (im2col). Big-conv weights packed full (baremetal tiles them).
#   usage: python3 pack_vgg16.py [npz] [out]
import sys, os, struct
import numpy as np
TOUT,TIN=8,16
HERE=os.path.dirname(os.path.abspath(__file__))
NPZ=sys.argv[1] if len(sys.argv)>1 else os.path.join(HERE,"vgg16_int8.npz")
OUT=sys.argv[2] if len(sys.argv)>2 else os.path.join(HERE,"vgg16.bin")
WIDTHS=[64,64,128,128,256,256,256,512,512,512,512,512,512]; POOL_AFTER={1,3,6,9,12}
d=np.load(NPZ); Xq,Y,Wfc=d["Xq"],d["Y"],d["Wfc"]; GSH=int(d["GSH"]); sh=[int(v) for v in d["sh"]]; NCLS=Wfc.shape[0]
N=Xq.shape[0]
print(f"npz: N={N} NCLS={NCLS} GSH={GSH} shifts={sh} train_acc={float(d['acc']):.2f}%")

def conv(feat,Wt,shift,relu):
    CI,Hh,Ww=feat.shape; CO=Wt.shape[0]
    fp=np.zeros((CI,Hh+2,Ww+2),np.int64); fp[:,1:1+Hh,1:1+Ww]=feat
    cols=np.empty((CI,3,3,Hh,Ww),np.int64)
    for ky in range(3):
        for kx in range(3): cols[:,ky,kx]=fp[:, ky:ky+Hh, kx:kx+Ww]
    acc=(Wt.reshape(CO,CI*9)@cols.reshape(CI*9,Hh*Ww)).reshape(CO,Hh,Ww)
    b=1<<(shift-1); o=(acc+b)>>shift
    if relu: o=np.maximum(o,0)
    return np.clip(o,-128,127).astype(np.int64)
def maxpool(feat):
    C,Hh,Ww=feat.shape; return feat.reshape(C,Hh//2,2,Ww//2,2).max(axis=(2,4))

preds=np.zeros(N,np.int32); resF=None
for n in range(N):
    h=Xq[n].astype(np.int64)
    for i in range(13):
        h=conv(h, d[f"W_c{i}"].astype(np.int64), sh[i], relu=True)
        if i in POOL_AFTER: h=maxpool(h)
    if n==0: resF=h.copy()           # 1x1x512
    C=h.shape[0]; gap=(h.reshape(C,-1).sum(axis=1)>>GSH).astype(np.int64)
    preds[n]=int(np.argmax(Wfc.astype(np.int64)@gap))
gacc=100.0*np.mean(preds==Y)
print(f"host golden: acc={gacc:.1f}% ({int((preds==Y).sum())}/{N})  preds={list(preds[:20])}")
print(f"           truths={list(Y[:20])}")

def pack_conv(Wt,CHIN):
    CO=Wt.shape[0]; CI=Wt.shape[1]; CO_PAD=((CO+TOUT-1)//TOUT)*TOUT
    CI_DT=(CHIN+TIN-1)//TIN; TIN_DT=(TIN+TOUT-1)//TOUT; CO_DT=(CO_PAD+TOUT-1)//TOUT
    o=[]
    for cog in range(CO_DT):
     for cig in range(CI_DT):
      for y in range(3):
       for xx in range(3):
        for t in range(TOUT):
         for tio in range(TIN_DT):
          for lane in range(TOUT):
            tin=tio*TOUT+lane; chin=cig*TIN+tin; gco=cog*TOUT+t
            o.append(int(Wt[gco,chin,y,xx]) if (gco<CO and chin<CI) else 0)
    return np.array(o,np.int8)
def pack_planes(t,cpad):
    Cc,Hh,Ww=t.shape; o=np.zeros((cpad//TOUT)*Hh*Ww*TOUT,np.int8)
    for c in range(Cc):
        for y in range(Hh):
            for w in range(Ww):
                o[((c//TOUT)*Hh*Ww+y*Ww+w)*TOUT+(c%TOUT)]=int(t[c,y,w])
    return o

segs=[]; cin=3
for i in range(13):
    Wi=d[f"W_c{i}"].astype(np.int8)
    if i==0:                 # stem: pad CHIN 3->16 for the hardware
        W16=np.zeros((WIDTHS[0],16,3,3),np.int8); W16[:,:3]=Wi; segs.append(pack_conv(W16,16).tobytes())
    else:                    segs.append(pack_conv(Wi,cin).tobytes())
    cin=WIDTHS[i]
img_group=16
tail=[np.ascontiguousarray(Wfc,np.int8).tobytes(),
      b"".join(pack_planes(np.pad(Xq[n],((0,img_group-3),(0,0),(0,0))),img_group).tobytes() for n in range(N)),
      Y.astype(np.int32).tobytes(), preds.astype(np.int32).tobytes(),
      pack_planes(resF.astype(np.int8),((512+TOUT-1)//TOUT)*TOUT).tobytes()]
segs+=tail; NSEG=len(segs)   # 13 conv + 5 tail = 18

def pad16(n): return (n+15)&~15
NHDR=4+13    # magic,N,NCLS,GSH + 13 shifts
hdr_len=4*NHDR+NSEG*8
off=pad16(hdr_len); offl=[]
for s in segs: offl.append((off,len(s))); off=pad16(off+len(s))
blob=struct.pack("<I",0x56474731)                              # "VGG1"
blob+=struct.pack("<3I",N,NCLS,GSH)
blob+=struct.pack("<13I",*sh)
for o,l in offl: blob+=struct.pack("<II",o,l)
blob+=b"\x00"*(offl[0][0]-len(blob))
for s,(o,l) in zip(segs,offl): blob+=s+b"\x00"*(pad16(o+l)-(o+l))
open(OUT,"wb").write(blob)
print(f"{OUT}: {len(blob)/1e6:.1f} MB (VGG1) NSEG={NSEG}")
