#!/usr/bin/env python3
# -----------------------------------------------------------------
# pack_hw_blob.py —— 把 mnist_data.bin(MI81,原始张量)预排成硬件流序蓝本
#   mnist_data_hw.bin(MI82):权重按 convint8 MAC 阵列流序、图按 conv1 输入布局
#   预排好,板上零拷贝——加速器 DMA 直接读,CPU 不做运行时重排。
#
#   冻结档位:Tout=8, Tin=16(与 bit 一致);头带 tout/tin 供开机校验。
#   冻结"整层一份"(MNIST 权重不超片上缓存;换大网络需改回运行时分批)。
#
#   用法: python3 pack_hw_blob.py [in=mnist_data.bin] [out=mnist_data_hw.bin]
#   排布公式与 acc_mnist_int8.c 的 run_convint8_batch/run_fc_batch/ci_in_put 逐字节等价
#   (离线自检见 scratchpad/pack_verify.py)。
# -----------------------------------------------------------------
import sys, os, struct
import numpy as np

TOUT, TIN = 8, 16
HERE = os.path.dirname(os.path.abspath(__file__))
IN  = sys.argv[1] if len(sys.argv) > 1 else os.path.join(HERE, "mnist_data.bin")
OUT = sys.argv[2] if len(sys.argv) > 2 else os.path.join(HERE, "mnist_data_hw.bin")

# ---- 读 MI81 原始蓝本 ----
b = open(IN, "rb").read()
assert struct.unpack_from("<I", b, 0)[0] == 0x4D493831, "输入不是 MI81 蓝本"
n_test, c1, c2, fc1, fc2 = struct.unpack_from("<5I", b, 4)
shifts = struct.unpack_from("<5I", b, 24)
seg = [struct.unpack_from("<II", b, 44 + i*8) for i in range(7)]  # (off,len)×7
def raw(i): o, l = seg[i]; return b[o:o+l]
Wq1 = np.frombuffer(raw(0), np.int8).reshape(c1, 1, 3, 3)
Wq2 = np.frombuffer(raw(1), np.int8).reshape(c2, c1, 3, 3)
Wf1 = np.frombuffer(raw(2), np.int8).reshape(fc1, 7*7*c2)
Wf2 = np.frombuffer(raw(3), np.int8).reshape(fc2, fc1)
Wf3 = np.frombuffer(raw(4), np.int8).reshape(10, fc2)
Xq  = np.frombuffer(raw(5), np.int8).reshape(n_test, 28, 28)
Y   = np.frombuffer(raw(6), np.uint8)

# ---- 硬件流序打包(与 C 逐字节等价,scratchpad/pack_verify.py 已自检)----
def pack_conv(W, ky, kx):
    CHOUT, CHIN = W.shape[0], W.shape[1]
    CHOUT_PAD = ((CHOUT+TOUT-1)//TOUT)*TOUT
    CHIN_DT=(CHIN+TIN-1)//TIN; TIN_DT=(TIN+TOUT-1)//TOUT; CHOUT_DT=(CHOUT_PAD+TOUT-1)//TOUT
    out=[]
    for cog in range(CHOUT_DT):
     for cig in range(CHIN_DT):
      for y in range(ky):
       for x in range(kx):
        for tout in range(TOUT):
         for tio in range(TIN_DT):
          for lane in range(TOUT):
            tin=tio*TOUT+lane; chin=cig*TIN+tin; gco=cog*TOUT+tout
            out.append(int(W[gco,chin,y,x]) if (gco<CHOUT and chin<CHIN) else 0)
    return np.array(out, np.int8)

def pack_fc(W):
    CHOUT, CHIN = W.shape
    CHOUT_PAD=((CHOUT+TOUT-1)//TOUT)*TOUT
    if CHOUT_PAD<16: CHOUT_PAD=16
    CHIN_DT=(CHIN+TIN-1)//TIN; TIN_DT=(TIN+TOUT-1)//TOUT; CHOUT_DT=(CHOUT_PAD+TOUT-1)//TOUT
    out=[]
    for cog in range(CHOUT_DT):
     for cig in range(CHIN_DT):
      for tout in range(TOUT):
       for tio in range(TIN_DT):
        for lane in range(TOUT):
          tin=tio*TOUT+lane; chout=cog*TOUT+tout; chin=cig*TIN+tin
          out.append(int(W[chout,chin]) if (chout<CHOUT and chin<CHIN) else 0)
    return np.array(out, np.int8)

def pack_img(img):   # [28,28] → conv1 输入布局(单通道占满 Tout 槽)
    H,W=img.shape
    out=np.zeros(H*W*TOUT, np.int8)
    for h in range(H):
      for w in range(W):
        out[(h*W+w)*TOUT] = img[h,w]   # ci=0 → 每 8 字节第 0 字节
    return out

segs = [pack_conv(Wq1,3,3).tobytes(),
        pack_conv(Wq2,3,3).tobytes(),
        pack_fc(Wf1).tobytes(),
        pack_fc(Wf2).tobytes(),
        pack_fc(Wf3).tobytes(),
        b"".join(pack_img(Xq[n]).tobytes() for n in range(n_test)),  # 20 张预排图
        Y.tobytes()]

# ---- 写 MI82 蓝本(头多 tout/tin;段:5权重流序 + testx预排 + testy)----
def pad16(n): return (n+15)&~15   # DMA 突发对齐到 16B
hdr_len = 4 + 5*4 + 2*4 + 5*4 + 7*8    # magic + dims5 + [tout,tin] + shifts5 + seg(off,len)×7
off = pad16(hdr_len); offlens=[]
for sg in segs:
    offlens.append((off, len(sg))); off = pad16(off+len(sg))
blob  = struct.pack("<I", 0x4D493832)                       # "MI82"
blob += struct.pack("<5I", n_test, c1, c2, fc1, fc2)
blob += struct.pack("<2I", TOUT, TIN)
blob += struct.pack("<5I", *shifts)
for o,l in offlens: blob += struct.pack("<II", o, l)
blob += b"\x00" * (offlens[0][0]-len(blob))
for sg,(o,l) in zip(segs, offlens):
    blob += sg + b"\x00"*(pad16(o+l)-(o+l))
open(OUT,"wb").write(blob)
names=["wq1","wq2","wf1","wf2","wf3","testx","testy"]
print(f"{OUT}: {len(blob)} B (MI82, tout={TOUT} tin={TIN}, n_test={n_test})")
for nm,(o,l) in zip(names, offlens): print(f"  {nm:6s} off=0x{o:06X} len={l}")
