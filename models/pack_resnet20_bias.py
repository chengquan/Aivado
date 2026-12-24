#!/usr/bin/env python3
# pack_resnet20_bias.py -- host golden + "R20C" blob for the bias-augmented ResNet-20.
#   Per-channel biases on stem/conv1/downsample are packed as BROADCAST res_add tensors
#   (bias[c] at every h,w). conv2 uses res_add for its skip. Byte-identical to run_ci8 layouts.
#   usage: python3 pack_resnet20_bias.py [npz] [out]
import sys, os, struct
import numpy as np
TOUT,TIN=8,16
HERE=os.path.dirname(os.path.abspath(__file__))
NPZ=sys.argv[1] if len(sys.argv)>1 else os.path.join(HERE,"resnet20_bias_int8.npz")
OUT=sys.argv[2] if len(sys.argv)>2 else os.path.join(HERE,"resnet20_bias.bin")
d=np.load(NPZ); Xq,Y,Wfc=d["Xq"],d["Y"],d["Wfc"]; GSH=int(d["GSH"]); NCLS=Wfc.shape[0]
N=Xq.shape[0]
def gw(k): return d[f"W_{k}"].astype(np.int64)
def gb(k): return d[f"B_{k}"].astype(np.int64)
def gs(k): return d[f"S_{k}"]
BLOCKS=[("l1b0",16,16,1,False),("l1b1",16,16,1,False),("l1b2",16,16,1,False),
        ("l2b0",16,32,2,True ),("l2b1",32,32,1,False),("l2b2",32,32,1,False),
        ("l3b0",32,64,2,True ),("l3b1",64,64,1,False),("l3b2",64,64,1,False)]
print(f"npz: N={N} NCLS={NCLS} GSH={GSH} train_acc={float(d['acc']):.2f}%")

def conv_r(feat,Wt,Kx,Ky,Sx,Sy,Px,Py,shift,res,res_relu):
    # res: [CO,Ho,Wo] tensor (broadcast bias OR skip). base=clip(requant); out=clip(base+res); relu.
    CI,Hh,Ww=feat.shape; CO=Wt.shape[0]
    Ho=(Hh+2*Py-Ky)//Sy+1; Wo=(Ww+2*Px-Kx)//Sx+1
    fp=np.zeros((CI,Hh+2*Py,Ww+2*Px),np.int64); fp[:,Py:Py+Hh,Px:Px+Ww]=feat
    cols=np.empty((CI,Ky,Kx,Ho,Wo),np.int64)
    for ky in range(Ky):
        for kx in range(Kx):
            cols[:,ky,kx]=fp[:, ky:ky+Sy*Ho:Sy, kx:kx+Sx*Wo:Sx]
    acc=(Wt.reshape(CO,CI*Ky*Kx)@cols.reshape(CI*Ky*Kx,Ho*Wo)).reshape(CO,Ho,Wo)
    b=(1<<(shift-1)) if shift>0 else 0
    base=np.clip((acc+b)>>shift,-128,127)
    out=np.clip(base+res,-128,127)
    if res_relu: out=np.maximum(out,0)
    return np.clip(out,-128,127).astype(np.int64)

def bcast(bias,Ho,Wo): return np.repeat(bias.reshape(-1,1,1),Ho,axis=1).repeat(Wo,axis=2)  # [C,Ho,Wo]

preds=np.zeros(N,np.int32); resF=None
for n in range(N):
    h=conv_r(Xq[n].astype(np.int64), gw("stem"),3,3,1,1,1,1, int(gs("stem")), bcast(gb("stem"),32,32), True)  # stem
    for (nm,cin,cout,st,hd) in BLOCKS:
        sh=gs(nm); Ho=32//((2 if st==2 else 1)) if nm.startswith("l1") else (16 if nm.startswith("l2") else 8)
        # input spatial:
        Hin=32 if nm.startswith("l1") else (32 if nm=="l2b0" else (16 if nm.startswith("l2") else (16 if nm=="l3b0" else 8)))
        Hout=Hin//st
        skip = conv_r(h, gw(nm+"_dn"),1,1, st,st, 0,0, int(sh[2]), bcast(gb(nm+"_dn"),Hout,Hout), False) if hd else h
        a = conv_r(h, gw(nm+"_c1"),3,3, st,st, 1,1, int(sh[0]), bcast(gb(nm+"_c1"),Hout,Hout), True)
        h = conv_r(a, gw(nm+"_c2"),3,3, 1,1, 1,1, int(sh[1]), skip, True)
    if n==0: resF=h.copy()
    C=h.shape[0]; gap=(h.reshape(C,-1).sum(axis=1)>>GSH).astype(np.int64)
    preds[n]=int(np.argmax(Wfc.astype(np.int64)@gap))
gacc=100.0*np.mean(preds==Y)
print(f"host golden(+bias): acc={gacc:.1f}% ({int((preds==Y).sum())}/{N})  preds={list(preds[:20])}")
print(f"                   truths={list(Y[:20])}")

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
def pack_planes(t,cpad):
    Cc,Hh,Ww=t.shape; o=np.zeros((cpad//TOUT)*Hh*Ww*TOUT,np.int8)
    for c in range(Cc):
        for y in range(Hh):
            for w in range(Ww):
                o[((c//TOUT)*Hh*Ww+y*Ww+w)*TOUT+(c%TOUT)]=int(t[c,y,w])
    return o
def biastensor(bias,C,Ho,Wo):   # broadcast INT8 bias -> output-layout tensor
    return pack_planes(bcast(bias.astype(np.int64),Ho,Wo).astype(np.int8), ((C+TOUT-1)//TOUT)*TOUT)

wsegs=[]; bsegs=[]
Ws16=np.zeros((16,16,3,3),np.int8); Ws16[:,:3]=gw("stem").astype(np.int8)
wsegs.append(pack_conv(Ws16,16,3,3).tobytes())
bsegs.append(biastensor(gb("stem"),16,32,32).tobytes())
for (nm,cin,cout,st,hd) in BLOCKS:
    Hout=(32 if nm.startswith("l1") else (16 if nm.startswith("l2") else 8))
    wsegs.append(pack_conv(gw(nm+"_c1").astype(np.int8),cin,3,3).tobytes())
    wsegs.append(pack_conv(gw(nm+"_c2").astype(np.int8),cout,3,3).tobytes())
    bsegs.append(biastensor(gb(nm+"_c1"),cout,Hout,Hout).tobytes())
    if hd:
        wsegs.append(pack_conv(gw(nm+"_dn").astype(np.int8),cin,1,1).tobytes())
        bsegs.append(biastensor(gb(nm+"_dn"),cout,Hout,Hout).tobytes())
img_group=16
tail=[np.ascontiguousarray(Wfc,np.int8).tobytes(),
      b"".join(pack_planes(np.pad(Xq[n],((0,img_group-3),(0,0),(0,0))),img_group).tobytes() for n in range(N)),
      Y.astype(np.int32).tobytes(), preds.astype(np.int32).tobytes(),
      pack_planes(resF.astype(np.int8),((resF.shape[0]+TOUT-1)//TOUT)*TOUT).tobytes()]
segs=wsegs+bsegs+tail; NSEG=len(segs); NW=len(wsegs); NB=len(bsegs)

sh_flat=[int(gs("stem"))]
for (nm,_,_,_,_) in BLOCKS: s=gs(nm); sh_flat+=[int(s[0]),int(s[1]),int(s[2])]
def pad16(n): return (n+15)&~15
NHDR=6+len(sh_flat)   # magic,N,NCLS,GSH,NW,NB + 28 shifts
hdr_len=4*NHDR+NSEG*8
off=pad16(hdr_len); offl=[]
for s in segs: offl.append((off,len(s))); off=pad16(off+len(s))
blob=struct.pack("<I",0x52323043)                          # "R20C"
blob+=struct.pack("<5I",N,NCLS,GSH,NW,NB)
blob+=struct.pack(f"<{len(sh_flat)}I",*sh_flat)
for o,l in offl: blob+=struct.pack("<II",o,l)
blob+=b"\x00"*(offl[0][0]-len(blob))
for s,(o,l) in zip(segs,offl): blob+=s+b"\x00"*(pad16(o+l)-(o+l))
open(OUT,"wb").write(blob)
print(f"{OUT}: {len(blob)} B (R20C)  NW={NW} NB={NB} NSEG={NSEG}")
