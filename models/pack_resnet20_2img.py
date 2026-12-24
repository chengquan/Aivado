#!/usr/bin/env python3
# pack_resnet20_2img.py -- ResNet-20 "R2IB" blob for 2-IMAGE CHANNEL-PACKED early layers.
#   The 7 early 16->16 layers (stem + block-group-1) only use 16 of the 32x32 array (25% util).
#   Pack image A into channels 0-15, image B into 16-31, with BLOCK-DIAGONAL weights (same conv
#   weights in both diagonal 16x16 blocks, off-diagonal zero) so one 32x32 pass computes BOTH
#   images independently (util 25%->50%). At the 16->32 width transition (l2b0) split A/B via a
#   channel-SHIFTED weight for B (weights in ch16-31) -> zero-copy split; stages 2-3 run per-image.
#   Host golden is per-image (unchanged math). usage: python3 pack_resnet20_2img.py [npz] [out]
import sys, os, struct
import numpy as np
TOUT, TIN = 32, int(os.environ.get("R20_TIN", "32"))   # R20_TIN=64: 64x32 阵列(Tin 64)的权重布局(2026-12-17 预算实验的 p64fb64rd512;
#   每个输出组的输入通道补到 64,块对角 / 移位权重照旧只占前 32 路);缺省 32 = 交付布局,逐字节不变
HERE=os.path.dirname(os.path.abspath(__file__))
NPZ=sys.argv[1] if len(sys.argv)>1 else os.path.join(HERE,"resnet20_int8.npz")
OUT=sys.argv[2] if len(sys.argv)>2 else os.path.join(HERE,"resnet20_2img.bin")
RR=1
d=np.load(NPZ)
Xq,Y,Wfc=d["Xq"],d["Y"],d["Wfc"]; GSH=int(d["GSH"]); NCLS=Wfc.shape[0]
N,H,W=Xq.shape[0],Xq.shape[2],Xq.shape[3]
if N%2: N-=1                                   # even count for pairing
def gw(k): return d[f"W_{k}"].astype(np.int64)
def gs(k): return d[f"S_{k}"]
BLOCKS=[("l1b0",16,16,1,False),("l1b1",16,16,1,False),("l1b2",16,16,1,False),
        ("l2b0",16,32,2,True ),("l2b1",32,32,1,False),("l2b2",32,32,1,False),
        ("l3b0",32,64,2,True ),("l3b1",64,64,1,False),("l3b2",64,64,1,False)]
print(f"npz: N={N} NCLS={NCLS} GSH={GSH}")

# ---- host golden (per-image, exact int sim; identical to pack_resnet20_t32.py) ----
def conv(feat,Wt,Kx,Ky,Sx,Sy,Px,Py,shift,relu,res=None,res_relu=False):
    CI,Hh,Ww=feat.shape; CO=Wt.shape[0]
    Ho=(Hh+2*Py-Ky)//Sy+1; Wo=(Ww+2*Px-Kx)//Sx+1
    fp=np.zeros((CI,Hh+2*Py,Ww+2*Px),np.int64); fp[:,Py:Py+Hh,Px:Px+Ww]=feat
    cols=np.empty((CI,Ky,Kx,Ho,Wo),np.int64)
    for ky in range(Ky):
        for kx in range(Kx): cols[:,ky,kx]=fp[:, ky:ky+Sy*Ho:Sy, kx:kx+Sx*Wo:Sx]
    acc=(Wt.reshape(CO,CI*Ky*Kx) @ cols.reshape(CI*Ky*Kx,Ho*Wo)).reshape(CO,Ho,Wo)
    bias=(1<<(shift-1)) if shift>0 else 0
    o=(acc+bias)>>shift
    if relu: o=np.maximum(o,0)
    o=np.clip(o,-128,127)
    if res is not None:
        o=np.clip(o+res,-128,127)
        if res_relu: o=np.maximum(o,0)
        o=np.clip(o,-128,127)
    return o.astype(np.int64)
preds=np.zeros(N,np.int32); resF=None
for n in range(N):
    h=conv(Xq[n].astype(np.int64), gw("stem"), 3,3,1,1,1,1, int(gs("stem")), relu=True)
    for (nm,cin,cout,st,hd) in BLOCKS:
        sh=gs(nm)
        skip = conv(h, gw(nm+"_dn"), 1,1, st,st, 0,0, int(sh[2]), relu=False) if hd else h
        a = conv(h, gw(nm+"_c1"), 3,3, st,st, 1,1, int(sh[0]), relu=True)
        h = conv(a, gw(nm+"_c2"), 3,3, 1,1, 1,1, int(sh[1]), relu=False, res=skip, res_relu=bool(RR))
    if n==0: resF=h.copy()
    gap=(h.reshape(h.shape[0],-1).sum(axis=1)>>GSH).astype(np.int64)
    preds[n]=int(np.argmax(Wfc.astype(np.int64)@gap))
print(f"host golden: acc={100.0*np.mean(preds==Y[:N]):.1f}%  preds[:8]={list(preds[:8])}")

# ---- weight layout (byte-identical to run_ci8, generalized) ----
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
            for w in range(Ww): o[((c//TOUT)*Hh*Ww+y*Ww+w)*TOUT+(c%TOUT)]=int(t[c,y,w])
    return o

def bd(Wi):   # block-diagonal 32x32: same weights in [0:CO,0:CI] (image A) and [16:16+CO,16:16+CI] (image B)
    Wi=Wi.astype(np.int8); CO,CI=Wi.shape[0],Wi.shape[1]
    o=np.zeros((32,32,Wi.shape[2],Wi.shape[3]),np.int8)
    o[0:CO,0:CI]=Wi; o[16:16+CO,16:16+CI]=Wi
    return o
def bshift(Wi):  # shift input channels +16: read image B's channels 16-31 (weights zero in ch 0-15)
    Wi=Wi.astype(np.int8); CO,CI=Wi.shape[0],Wi.shape[1]
    o=np.zeros((CO,32,Wi.shape[2],Wi.shape[3]),np.int8); o[:,16:16+CI]=Wi
    return o

segs=[]; names=[]
def add(w,chin,ky,kx,nm): segs.append(pack_conv(w,chin,ky,kx).tobytes()); names.append(nm)
# [0..6] 7 early layers, block-diagonal, CHIN=CHOUT=32
add(bd(gw("stem")),32,3,3,"stem")
for nm in ("l1b0","l1b1","l1b2"):
    add(bd(gw(nm+"_c1")),32,3,3,nm+"_c1"); add(bd(gw(nm+"_c2")),32,3,3,nm+"_c2")
# [7..11] l2b0 transition: A(normal, reads ch0-15) + B(shifted, reads ch16-31); c2 shared
add(gw("l2b0_c1"),16,3,3,"l2b0_c1_A"); add(bshift(gw("l2b0_c1")),32,3,3,"l2b0_c1_B")
add(gw("l2b0_dn"),16,1,1,"l2b0_dn_A"); add(bshift(gw("l2b0_dn")),32,1,1,"l2b0_dn_B")
add(gw("l2b0_c2"),32,3,3,"l2b0_c2")
# [12..] remaining blocks, per-image normal
add(gw("l2b1_c1"),32,3,3,"l2b1_c1"); add(gw("l2b1_c2"),32,3,3,"l2b1_c2")
add(gw("l2b2_c1"),32,3,3,"l2b2_c1"); add(gw("l2b2_c2"),32,3,3,"l2b2_c2")
add(gw("l3b0_c1"),32,3,3,"l3b0_c1"); add(gw("l3b0_c2"),64,3,3,"l3b0_c2"); add(gw("l3b0_dn"),32,1,1,"l3b0_dn")
add(gw("l3b1_c1"),64,3,3,"l3b1_c1"); add(gw("l3b1_c2"),64,3,3,"l3b1_c2")
add(gw("l3b2_c1"),64,3,3,"l3b2_c1"); add(gw("l3b2_c2"),64,3,3,"l3b2_c2")
NWSEG=len(segs)   # weight segs = 23
# wfc
segs.append(np.ascontiguousarray(Wfc,np.int8).tobytes()); names.append("wfc")
# testx: 2-image pairs, A(RGB) -> ch0-2, B(RGB) -> ch16-18, packed 32-ch
def pack_pair(a,b):
    t=np.zeros((32,H,W),np.int8); t[0:3]=a; t[16:19]=b
    return pack_planes(t,32)
segs.append(b"".join(pack_pair(Xq[2*k],Xq[2*k+1]).tobytes() for k in range(N//2))); names.append("testx")
segs.append(Y[:N].astype(np.int32).tobytes()); names.append("testy")
segs.append(preds.astype(np.int32).tobytes()); names.append("gold_pred")
Cpad=((resF.shape[0]+TOUT-1)//TOUT)*TOUT
segs.append(pack_planes(resF.astype(np.int8),Cpad).tobytes()); names.append("gold_resF")
NSEG=len(segs)
print(f"segs={NSEG} (weights={NWSEG}): {names}")

# ---- header: magic 'R2IB', N, NCLS, GSH, stem_sh + 27 block shifts, NSEG, seg table ----
sh_flat=[int(gs("stem"))]
for (nm,_,_,_,_) in BLOCKS:
    s=gs(nm); sh_flat += [int(s[0]),int(s[1]),int(s[2])]
def pad4k(n): return (n+4095)&~4095
NHDR=4+len(sh_flat)
hdr_len=4*NHDR+NSEG*8
off=pad4k(hdr_len); offl=[]
for s in segs: offl.append((off,len(s))); off=pad4k(off+len(s))
blob=struct.pack("<I",0x52324942)                  # "R2IB"
blob+=struct.pack("<3I",N,NCLS,GSH)
blob+=struct.pack(f"<{len(sh_flat)}I",*sh_flat)
for o,l in offl: blob+=struct.pack("<II",o,l)
blob+=b"\x00"*(offl[0][0]-len(blob))
for s,(o,l) in zip(segs,offl): blob+=s+b"\x00"*(pad4k(o+l)-(o+l))
open(OUT,"wb").write(blob)
print(f"{OUT}: {len(blob)} B (R2IB)  {NSEG} segs")
