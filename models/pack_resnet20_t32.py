#!/usr/bin/env python3
# pack_resnet20_t32.py -- host golden (pure-int sim of the exact hardware ResNet-20 forward) + "R20B" blob.
#   arch: stem 3->16 | 9 basic blocks (widths 16/32/64, downsample at l2b0/l3b0 via 1x1 s2 skip)
#         | GAP(sum>>gsh) -> FC(64->100) -> argmax.  Ops: convint8 (any stride/kernel) + res_add.
#   Layouts byte-identical to run_ci8 (generalized). usage: python3 pack_resnet20_t32.py [npz] [out]
import sys, os, struct
import numpy as np
TOUT, TIN = 32, 32   # Tout16 基线
HERE=os.path.dirname(os.path.abspath(__file__))
NPZ=sys.argv[1] if len(sys.argv)>1 else os.path.join(HERE,"resnet20_int8.npz")
OUT=sys.argv[2] if len(sys.argv)>2 else os.path.join(HERE,"resnet20.bin")
RR=1
d=np.load(NPZ)
Xq,Y,Wfc=d["Xq"],d["Y"],d["Wfc"]; GSH=int(d["GSH"]); NCLS=Wfc.shape[0]
N,H,W=Xq.shape[0],Xq.shape[2],Xq.shape[3]
def gw(k): return d[f"W_{k}"].astype(np.int64)
def gs(k): return d[f"S_{k}"]
# block metadata: (name, cin, cout, stride, has_down)
BLOCKS=[("l1b0",16,16,1,False),("l1b1",16,16,1,False),("l1b2",16,16,1,False),
        ("l2b0",16,32,2,True ),("l2b1",32,32,1,False),("l2b2",32,32,1,False),
        ("l3b0",32,64,2,True ),("l3b1",64,64,1,False),("l3b2",64,64,1,False)]
print(f"npz: N={N} NCLS={NCLS} GSH={GSH} train_acc={float(d['acc']):.2f}%")

def clamp_i8(v): return int(max(-128,min(127,int(v))))
def requant(acc,shift,relu):
    bias=(1<<(shift-1)) if shift>0 else 0; sh=(int(acc)+bias)>>shift
    if relu and sh<0: sh=0
    return clamp_i8(sh)
def conv(feat,Wt,Kx,Ky,Sx,Sy,Px,Py,shift,relu,res=None,res_relu=False):
    # vectorized INT conv (im2col + matmul), byte-identical to the scalar hardware forward.
    CI,Hh,Ww=feat.shape; CO=Wt.shape[0]
    Ho=(Hh+2*Py-Ky)//Sy+1; Wo=(Ww+2*Px-Kx)//Sx+1
    fp=np.zeros((CI,Hh+2*Py,Ww+2*Px),np.int64); fp[:,Py:Py+Hh,Px:Px+Ww]=feat
    cols=np.empty((CI,Ky,Kx,Ho,Wo),np.int64)
    for ky in range(Ky):
        for kx in range(Kx):
            cols[:,ky,kx]=fp[:, ky:ky+Sy*Ho:Sy, kx:kx+Sx*Wo:Sx]
    acc=(Wt.reshape(CO,CI*Ky*Kx) @ cols.reshape(CI*Ky*Kx,Ho*Wo)).reshape(CO,Ho,Wo)
    bias=(1<<(shift-1)) if shift>0 else 0
    o=(acc+bias)>>shift                       # arithmetic shift (numpy int64) = floor, matches HW >>>
    if relu: o=np.maximum(o,0)
    o=np.clip(o,-128,127)
    if res is not None:
        o=np.clip(o+res,-128,127)
        if res_relu: o=np.maximum(o,0)
        o=np.clip(o,-128,127)
    return o.astype(np.int64)

preds=np.zeros(N,np.int32); resF=None
for n in range(N):
    h=conv(Xq[n].astype(np.int64), gw("stem"), 3,3,1,1,1,1, int(gs("stem")), relu=True)   # stem 32x32x16
    for (nm,cin,cout,st,hd) in BLOCKS:
        sh=gs(nm)  # [c1,c2,dn]
        skip = conv(h, gw(nm+"_dn"), 1,1, st,st, 0,0, int(sh[2]), relu=False) if hd else h
        a = conv(h, gw(nm+"_c1"), 3,3, st,st, 1,1, int(sh[0]), relu=True)
        h = conv(a, gw(nm+"_c2"), 3,3, 1,1, 1,1, int(sh[1]), relu=False, res=skip, res_relu=bool(RR))
    if n==0: resF=h.copy()
    C=h.shape[0]
    gap=(h.reshape(C,-1).sum(axis=1)>>GSH).astype(np.int64)
    preds[n]=int(np.argmax(Wfc.astype(np.int64)@gap))
gacc=100.0*np.mean(preds==Y)
print(f"host golden: acc={gacc:.1f}% ({int((preds==Y).sum())}/{N})  preds={list(preds[:20])}")
print(f"           truths={list(Y[:20])}")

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

# weight segments in the fixed order the baremetal expects
segs=[]; names=[]
Ws16=np.zeros((16,TIN,3,3),np.int8); Ws16[:,:3]=gw("stem").astype(np.int8)      # stem padded to CHIN=16
segs.append(pack_conv(Ws16,TIN,3,3).tobytes()); names.append("stem")
for (nm,cin,cout,st,hd) in BLOCKS:
    segs.append(pack_conv(gw(nm+"_c1").astype(np.int8),cin,3,3).tobytes()); names.append(nm+"_c1")
    segs.append(pack_conv(gw(nm+"_c2").astype(np.int8),cout,3,3).tobytes()); names.append(nm+"_c2")
    if hd: segs.append(pack_conv(gw(nm+"_dn").astype(np.int8),cin,1,1).tobytes()); names.append(nm+"_dn")
segs.append(np.ascontiguousarray(Wfc,np.int8).tobytes()); names.append("wfc")
img_group=TIN
segs.append(b"".join(pack_planes(np.pad(Xq[n],((0,img_group-3),(0,0),(0,0))),img_group).tobytes() for n in range(N))); names.append("testx")
segs.append(Y.astype(np.int32).tobytes()); names.append("testy")
segs.append(preds.astype(np.int32).tobytes()); names.append("gold_pred")
Cpad=((resF.shape[0]+TOUT-1)//TOUT)*TOUT
segs.append(pack_planes(resF.astype(np.int8),Cpad).tobytes()); names.append("gold_resF")
NSEG=len(segs)

# header: magic, N, NCLS, GSH, stem_sh, then 9*3 block shifts, then NSEG (fixed), seg table
sh_flat=[int(gs("stem"))]
for (nm,_,_,_,_) in BLOCKS:
    s=gs(nm); sh_flat += [int(s[0]),int(s[1]),int(s[2])]
def pad16(n): return (n+15)&~15
# Tout32 + CI8_NARROW(256bit)路:conv DMA 按 4KB(128拍×32B)突发读权重/图。段起址必须
#   4KB 对齐,否则突发跨 4KB 页 → splitter 拆分路径把共享 fabric 拖死(stem L0 CSR 读永挂,
#   与 VGG 的 realign_blob_4k.py 同理)。每张图 32ch×32×32=32KB=4KB 整数倍,故只需对齐段起址。
def pad4k(n): return (n+4095)&~4095
NHDR=4+len(sh_flat)   # magic,N,NCLS,GSH + stem + 27 block shifts = 4+28=32
hdr_len=4*NHDR+NSEG*8
off=pad4k(hdr_len); offl=[]
for s in segs: offl.append((off,len(s))); off=pad4k(off+len(s))
blob=struct.pack("<I",0x52323042)                              # "R20B"
blob+=struct.pack("<3I",N,NCLS,GSH)
blob+=struct.pack(f"<{len(sh_flat)}I",*sh_flat)
for o,l in offl: blob+=struct.pack("<II",o,l)
blob+=b"\x00"*(offl[0][0]-len(blob))
for s,(o,l) in zip(segs,offl): blob+=s+b"\x00"*(pad4k(o+l)-(o+l))
open(OUT,"wb").write(blob)
print(f"{OUT}: {len(blob)} B (R20B)  {NSEG} segs, sh_flat[0..3]={sh_flat[:4]}")
