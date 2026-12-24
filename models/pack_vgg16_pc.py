#!/usr/bin/env python3
# pack_vgg16_pc.py -- "VGP1" blob for VGG-16 with PER-CHANNEL requant (pc_mode). Consumes vgg16_pc.npz
#   (vgg16_pc_ptq.py). HW runs the 13 conv layers with per-channel {mult,shift,bias}; the 3-layer
#   classifier runs on the HOST from the read-back 512 conv features. Blob carries: 13 conv weights
#   (per-tensor INT8, big convs tiled by baremetal) + 13 param tables (pack_pc_params layout) +
#   test images + golden conv-features (img0) + host preds. C self-checks img0 features byte-exact.
import sys, os, struct
import numpy as np
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import pack_pc_params as P
#   阵列档位。默认 8/16 = 这个脚本一直以来的行为;其余档用 --tout/--tin 传。
#     这里曾是四份拷贝(pack_vgg16_pc{,_t16,_t32,_t64}.py,各约 118 行,
#     彼此只差这一行和下面三处),改一处忘改另三处就会静默打错 blob。
def _arg(name, dflt):
    return int(sys.argv[sys.argv.index(name) + 1]) if name in sys.argv else dflt
TOUT, TIN = _arg("--tout", 8), _arg("--tin", 16)
HERE = os.path.dirname(os.path.abspath(__file__))
#   位置参数要跳过 --tout/--tin 和它们的值,否则 `--tout 32 x.npz` 会把 "--tout" 当 npz 路径
_pos = []
_skip = False
for _i, _a in enumerate(sys.argv[1:]):
    if _skip:
        _skip = False
    elif _a in ("--tout", "--tin"):
        _skip = True
    else:
        _pos.append(_a)
NPZ = _pos[0] if len(_pos) > 0 else os.path.join(HERE, "vgg16_pc.npz")
OUT = _pos[1] if len(_pos) > 1 else os.path.join(HERE, "vgg16_pc.bin")
WIDTHS = [64,64,128,128,256,256,256,512,512,512,512,512,512]; POOL_AFTER = {1,3,6,9,12}
d = np.load(NPZ)
N = d["Xq"].shape[0]; Xq = d["Xq"].astype(np.int64); Y = d["Y"]
a_in13 = float(d["a_in13"])
W = [d[f"W_{i}"].astype(np.int64) for i in range(13)]
M = [d[f"M_{i}"] for i in range(13)]; S = [d[f"S_{i}"] for i in range(13)]; B = [d[f"B_{i}"] for i in range(13)]
print(f"npz: N={N} sim_acc={float(d['acc']):.2f}%")

def conv_pc(feat, Wt, mult, shift, bias):
    CI,Hh,Ww = feat.shape; CO = Wt.shape[0]
    fp = np.zeros((CI,Hh+2,Ww+2), np.int64); fp[:,1:1+Hh,1:1+Ww] = feat
    cols = np.empty((CI,3,3,Hh,Ww), np.int64)
    for ky in range(3):
        for kx in range(3): cols[:,ky,kx] = fp[:, ky:ky+Hh, kx:kx+Ww]
    acc = (Wt.reshape(CO,CI*9) @ cols.reshape(CI*9,Hh*Ww)).reshape(CO,Hh,Ww)
    o = np.empty_like(acc)
    for c in range(CO):
        m=int(mult[c]); s=int(shift[c]); b=int(bias[c]); rnd=0 if s==0 else (1<<(s-1))
        sh=((acc[c]*m + rnd) >> s) + b
        o[c]=np.clip(np.maximum(sh,0),-128,127)
    return o.astype(np.int64)

def maxpool(feat):
    C,Hh,Ww=feat.shape; return feat.reshape(C,Hh//2,2,Ww//2,2).max(axis=(2,4))

# ---- host golden: per-channel conv features + float classifier ----
def relu(a): return np.maximum(a,0)
cw=[d["cls_w0"],d["cls_w1"],d["cls_w2"]]; cb=[d["cls_b0"],d["cls_b1"],d["cls_b2"]]
def classify(feat512):
    x=feat512
    x=relu(x@cw[0].T+cb[0]); x=relu(x@cw[1].T+cb[1]); return x@cw[2].T+cb[2]
CKIMG=int(os.environ.get("CKIMG","0"))   # which image's per-layer ckpts to store (localizer target)
preds=np.zeros(N,np.int32); featsN=np.zeros((N,512),np.int8); ckpt=[]
for n in range(N):
    h=Xq[n]
    for i in range(13):
        h=conv_pc(h, W[i], M[i], S[i], B[i])
        if n==CKIMG: ckpt.append(h.astype(np.int8).copy())  # per-conv output (pre-pool) for on-board layer localizer
        if i in POOL_AFTER: h=maxpool(h)
    featsN[n]=h.reshape(-1).astype(np.int8)   # 512x1x1 INT8 conv features (all N, for on-board byte-check)
    feat=h.reshape(-1).astype(np.float64)*a_in13
    preds[n]=int(np.argmax(classify(feat)))
resF=featsN[0].reshape(512,1,1)
gacc=100.0*np.mean(preds==Y)
print(f"host golden (HW conv-feat + float head): acc={gacc:.1f}% ({int((preds==Y).sum())}/{N})  preds[:20]={list(preds[:20])}")
print(f"                                          truths[:20]={list(Y[:20])}")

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

# segments: 13 conv weights, 13 per-channel param tables, then tail {imgs, Y, preds, resF}
#   W4(npz 的 wbits = 4,vgg16_pc_ptq.py W4=1):给 INT4 权重档的 bit(CONV_WT_FMT_SET=16'h0001)—— 同一个权重次序,
#   两个权重一个字节、低半字节在前(w4_gptq.pack_nibbles);头的第 4 个字写 4,固件拿它核对
WBITS = int(d["wbits"]) if "wbits" in d.files else 8
if WBITS == 4:
    import w4_gptq
def wt_bytes(stream):
    return w4_gptq.pack_nibbles(stream).tobytes() if WBITS == 4 else stream.tobytes()
segs=[]; cin=3
for i in range(13):
    Wi=W[i].astype(np.int8)
    if i==0:
        W16=np.zeros((WIDTHS[0],TIN,3,3),np.int8); W16[:,:3]=Wi; segs.append(wt_bytes(pack_conv(W16,TIN)))
    else: segs.append(wt_bytes(pack_conv(Wi,cin)))
    cin=WIDTHS[i]
for i in range(13):
    segs.append(P.pack_group_rows(M[i],S[i],B[i],WIDTHS[i],tout=TOUT))  # per-channel param table (5*TOUT B/group)
img_group=TIN
gfeat=b"".join(pack_planes(featsN[n].reshape(512,1,1).astype(np.int64),512).tobytes() for n in range(N))  # all-N golden conv features
tail=[b"".join(pack_planes(np.pad(Xq[n],((0,img_group-3),(0,0),(0,0))).astype(np.int64),img_group).tobytes() for n in range(N)),
      Y.astype(np.int32).tobytes(), preds.astype(np.int32).tobytes(), gfeat]
# img0 per-layer checkpoints (seg[30..42]) for the on-board layer localizer
CKW=[64,64,128,128,256,256,256,512,512,512,512,512,512]
for i in range(13):
    cpad=((CKW[i]+TOUT-1)//TOUT)*TOUT
    tail.append(pack_planes(ckpt[i].reshape(CKW[i],ckpt[i].shape[1],ckpt[i].shape[2]).astype(np.int64),cpad).tobytes())
segs+=tail; NSEG=len(segs)     # 13 conv + 13 param + 4 tail + 13 ckpt = 43

#   对齐不是装饰:Tout32 的 no-narrow 内部总线是 512-bit(ACC_DW=512),读需 **64 字节**对齐;
#     16/32 字节对齐会让读向下对齐、整体错位 -> blob 损坏(板上表现为饱和/错值)。
#     Tout<=16 是 128-bit(16B)读,16 字节就够。见 32x32 阵列探索那篇。
ALIGN = 64 if TOUT >= 32 else 16
def pad16(n): return (n + ALIGN - 1) & ~(ALIGN - 1)
NHDR=4         # magic,N,NCLS,pad
hdr_len=4*NHDR+NSEG*8
off=pad16(hdr_len); offl=[]
for s in segs: offl.append((off,len(s))); off=pad16(off+len(s))
blob=struct.pack("<I",0x56475031)                # "VGP1"
blob+=struct.pack("<3I",N,100,4 if WBITS == 4 else 0)   # 第 4 个字:0 = INT8 权重(不支持 INT4 的旧 blob 此字恒 0,兼容),4 = INT4 权重
for o,l in offl: blob+=struct.pack("<II",o,l)
blob+=b"\x00"*(offl[0][0]-len(blob))
for s,(o,l) in zip(segs,offl): blob+=s+b"\x00"*(pad16(o+l)-(o+l))
open(OUT,"wb").write(blob)
print(f"{OUT}: {len(blob)/1e6:.2f} MB (VGP1) NSEG={NSEG}  (13 conv + 13 param + 4 tail)")
