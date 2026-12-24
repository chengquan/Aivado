#!/usr/bin/env python3
# pack_miniresnet2.py -- host golden (pure-int sim of the exact hardware path) + "MRN2" blob for
#   the 2-block pooled residual net. Ops: convint8 + POOL maxpool + convint8 res_add (all validated).
#   Chain: stem(3->C,+ReLU) -> pool -> [c1a(+ReLU); c1b+res(+ReLU)] -> pool -> [c2a(+ReLU); c2b+res(+ReLU)]
#          -> GAP(sum>>gsh) -> FC(C->100) -> argmax.  Layouts identical to run_convint8_batch/run_pool.
#   usage: python3 pack_miniresnet2.py [npz=miniresnet2_int8.npz] [out=miniresnet2.bin]
import sys, os, struct
import numpy as np
TOUT, TIN = 8, 16
HERE=os.path.dirname(os.path.abspath(__file__))
NPZ=sys.argv[1] if len(sys.argv)>1 else os.path.join(HERE,"miniresnet2_int8.npz")
OUT=sys.argv[2] if len(sys.argv)>2 else os.path.join(HERE,"miniresnet2.bin")
RESADD_RELU=1
d=np.load(NPZ)
Ws,W1a,W1b,W2a,W2b,Wfc=d["Ws"],d["W1a"],d["W1b"],d["W2a"],d["W2b"],d["Wfc"]
Xq,Y=d["Xq"],d["Y"]; C=int(d["C"]); sh=[int(v) for v in d["sh"]]; GSH=int(d["GSH"])
N,H,W=Xq.shape[0],Xq.shape[2],Xq.shape[3]; NCLS=Wfc.shape[0]
print(f"npz: C={C} N={N} {H}x{W} shifts={sh} GSH={GSH} train_acc={float(d['acc']):.2f}%")

def clamp_i8(v): return int(max(-128,min(127,int(v))))
def requant(acc,shift,relu):
    bias=(1<<(shift-1)) if shift>0 else 0; sh=(int(acc)+bias)>>shift
    if relu and sh<0: sh=0
    return clamp_i8(sh)
def conv_i8(feat,Wt,shift,relu,res=None,res_relu=False):
    CI,Hh,Ww=feat.shape; CO=Wt.shape[0]; out=np.zeros((CO,Hh,Ww),np.int64)
    for co in range(CO):
        for y in range(Hh):
            for x in range(Ww):
                acc=0
                for ci in range(CI):
                    for ky in range(3):
                        hi=y+ky-1
                        if hi<0 or hi>=Hh: continue
                        for kx in range(3):
                            wi=x+kx-1
                            if wi<0 or wi>=Ww: continue
                            acc+=int(feat[ci,hi,wi])*int(Wt[co,ci,ky,kx])
                v=requant(acc,shift,relu)
                if res is not None:
                    v=clamp_i8(v+int(res[co,y,x]))
                    if res_relu and v<0: v=0
                    v=clamp_i8(v)
                out[co,y,x]=v
    return out
def maxpool_i8(feat):     # 2x2 s2 signed max
    C_,Hh,Ww=feat.shape; Ho,Wo=Hh//2,Ww//2; out=np.zeros((C_,Ho,Wo),np.int64)
    for c in range(C_):
        for y in range(Ho):
            for x in range(Wo):
                out[c,y,x]=max(int(feat[c,2*y+dy,2*x+dx]) for dy in (0,1) for dx in (0,1))
    return out

preds=np.zeros(N,np.int32); resF=None
for n in range(N):
    h=conv_i8(Xq[n].astype(np.int64), Ws.astype(np.int64), sh[0], True)       # stem 32x32
    h=maxpool_i8(h)                                                           # 16x16
    a=conv_i8(h, W1a.astype(np.int64), sh[1], True)
    h=conv_i8(a, W1b.astype(np.int64), sh[2], False, res=h, res_relu=bool(RESADD_RELU))   # block1
    h=maxpool_i8(h)                                                           # 8x8
    a=conv_i8(h, W2a.astype(np.int64), sh[3], True)
    h=conv_i8(a, W2b.astype(np.int64), sh[4], False, res=h, res_relu=bool(RESADD_RELU))   # block2
    if n==0: resF=h.copy()
    gap=(h.reshape(C,-1).sum(axis=1)>>GSH).astype(np.int64)
    preds[n]=int(np.argmax(Wfc.astype(np.int64)@gap))
gacc=100.0*np.mean(preds==Y)
print(f"host golden: acc={gacc:.1f}% ({int((preds==Y).sum())}/{N})")
print(f"  preds ={list(preds[:20])}")
print(f"  truths={list(Y[:20])}")

def pack_conv(Wt,CHIN):
    CO=Wt.shape[0]; CI=Wt.shape[1]; CO_PAD=((CO+TOUT-1)//TOUT)*TOUT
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
    return np.array(out,np.int8)
def pack_planes(t,cpad):
    Cc,Hh,Ww=t.shape; out=np.zeros((cpad//TOUT)*Hh*Ww*TOUT,np.int8)
    for c in range(Cc):
        for y in range(Hh):
            for x in range(Ww):
                out[((c//TOUT)*Hh*Ww+y*Ww+x)*TOUT+(c%TOUT)]=int(t[c,y,x])
    return out

Ws16=np.zeros((C,16,3,3),np.int8); Ws16[:,:3]=Ws
seg_ws =pack_conv(Ws16,16).tobytes()
seg_1a =pack_conv(W1a,C).tobytes(); seg_1b=pack_conv(W1b,C).tobytes()
seg_2a =pack_conv(W2a,C).tobytes(); seg_2b=pack_conv(W2b,C).tobytes()
seg_wfc=np.ascontiguousarray(Wfc,np.int8).tobytes()
img_group=16
testx=b"".join(pack_planes(np.pad(Xq[n],((0,img_group-3),(0,0),(0,0))),img_group).tobytes() for n in range(N))
seg_ty=Y.astype(np.int32).tobytes(); seg_pred=preds.astype(np.int32).tobytes()
Cpad=((C+TOUT-1)//TOUT)*TOUT
seg_resF=pack_planes(resF.astype(np.int8),Cpad).tobytes()
segs=[seg_ws,seg_1a,seg_1b,seg_2a,seg_2b,seg_wfc,testx,seg_ty,seg_pred,seg_resF]

def pad16(n): return (n+15)&~15
NHDR=14   # magic + N,C,NCLS,16,H,W, sh0..4, GSH, resadd_relu
hdr_len=4*NHDR+len(segs)*8
off=pad16(hdr_len); offlens=[]
for s in segs:
    offlens.append((off,len(s))); off=pad16(off+len(s))
blob=struct.pack("<I",0x4D524E32)                                  # "MRN2"
blob+=struct.pack("<13I",N,C,NCLS,16,H,W,sh[0],sh[1],sh[2],sh[3],sh[4],GSH,RESADD_RELU)
for o,l in offlens: blob+=struct.pack("<II",o,l)
blob+=b"\x00"*(offlens[0][0]-len(blob))
for s,(o,l) in zip(segs,offlens): blob+=s+b"\x00"*(pad16(o+l)-(o+l))
open(OUT,"wb").write(blob)
names=["w_stem","w1a","w1b","w2a","w2b","w_fc","testx","testy","gold_pred","gold_resF"]
print(f"{OUT}: {len(blob)} B (MRN2)")
for nm,(o,l) in zip(names,offlens): print(f"  {nm:9s} off=0x{o:05X} len={l}")
