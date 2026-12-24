#!/usr/bin/env python3
# -----------------------------------------------------------------
# vgg16_pc_ptq.py -- VGG-16 CIFAR-100 with PER-CHANNEL requant (pc_mode), post-training quant.
#   The per-layer-shift version COLLAPSED (folding BN's per-channel scale into weights made them
#   imbalanced 38746x -> INT8 killed small channels -> 1%). Here BN is NOT folded into weights:
#     - weights = RAW conv weights, per-TENSOR symmetric INT8 (well-conditioned, no imbalance)
#     - BN per-channel affine lives in the HW requant:  out[c]=clamp_i8(relu( round(acc[c]*scale[c])+bias[c] ))
#       scale[c] = gamma[c]*a_in*sw / (sqrt(var[c]+eps)*a_out),  bias[c] = (beta[c]-gamma[c]*mean[c]/sqrt(..))/a_out
#   Integer forward EXACTLY mirrors convi8pc_requantize (bit-exact HW ref) so on-board == sim.
#   Reports CIFAR-100 accuracy; if >> 1% the per-channel RTL resurrects VGG. Exports npz for packing.
# -----------------------------------------------------------------
import os, sys, math
import numpy as np
import torch, torch.nn.functional as F
from torchvision import datasets, transforms
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import pack_pc_params as P

IN_SCALE = 32.0                      # input activation scale: h0 = round(x_real*IN_SCALE)
MEAN=(0.5071,0.4865,0.4409); STD=(0.2673,0.2564,0.2762)
WIDTHS=[64,64,128,128,256,256,256,512,512,512,512,512,512]
POOL_AFTER={1,3,6,9,12}
PRE_CONV=[0,3,7,10,14,17,20,24,27,30,34,37,40]
NTEST = int(sys.argv[1]) if len(sys.argv)>1 else 2000
WMAX = 127                           # per-tensor weight quant to full INT8 (weights well-conditioned)
# W4=1: INT4 weight tier (CONV_WT_FMT_SET=16'h0001). Each conv layer's raw weights are quantised per OUTPUT channel to
#   [-7, 7] with GPTQ (w4_gptq.py) on the INT8 inputs this flow produces for that layer on the calibration batch
#   (earlier layers already INT4); the per-channel weight scale folds into the requant scale. Output: vgg16_pc_w4.npz.
W4 = os.environ.get("W4", "0") == "1"

def main():
    torch.manual_seed(0)
    pre = torch.hub.load("chenyaofo/pytorch-cifar-models","cifar100_vgg16_bn",pretrained=True,trust_repo=True).eval()
    feats = pre.features
    # ---- extract raw conv weights + BN affine per layer ----
    Wf=[]; Abn=[]; Bbn=[]; sw=[]
    for ci in PRE_CONV:
        conv=feats[ci]; bn=feats[ci+1]
        W=conv.weight.detach()                                    # raw weights (NO BN fold)
        g=bn.weight.detach(); b=bn.bias.detach(); m=bn.running_mean.detach(); v=bn.running_var.detach(); eps=bn.eps
        a=g/torch.sqrt(v+eps); bb=b-g*m/torch.sqrt(v+eps)         # BN: y = a*conv + bb (per out-channel)
        s=(W.abs().amax()/WMAX).clamp(min=1e-8)                   # per-TENSOR weight scale
        Wf.append(torch.clamp(torch.round(W/s),-128,127)); sw.append(float(s)); Abn.append(a); Bbn.append(bb)
    classifier = pre.classifier   # 3-layer MLP on the 512 conv features (kept float; deploy on host later)

    te=transforms.Compose([transforms.ToTensor(),transforms.Normalize(MEAN,STD)])
    root=os.path.expanduser("~/cifar_data")
    ds=datasets.CIFAR100(root,False,download=True,transform=te)
    dl=torch.utils.data.DataLoader(ds,batch_size=256,num_workers=4)

    # ---- calibrate per-layer activation scales a_out on ONE batch (p99.9 of relu(y)) ----
    xb,_=next(iter(dl))
    if W4:   # W4 calibrates (GPTQ statistics and activation scales) on 256 TRAINING images, not on the test set it is scored on
        tr=datasets.CIFAR100(root,True,download=True,transform=te)
        xb=torch.stack([tr[k][0] for k in range(256)])
    a_in=[1.0/IN_SCALE]*14
    with torch.no_grad():
        h=torch.clamp(torch.round(xb*IN_SCALE),-128,127)
        for i in range(13):
            if W4:   # INT4 weights from GPTQ on this layer's actual INT8 inputs; sw becomes a per-channel vector
                import w4_gptq
                Wi4, s4 = w4_gptq.gptq_int4(feats[PRE_CONV[i]].weight.detach(), h, stride=1, padding=1)
                Wf[i] = Wi4.float(); sw[i] = s4.view(-1,1,1)
                print(f"  W4 layer {i}: INT4 weights in [{int(Wi4.min())}, {int(Wi4.max())}]", flush=True)
            acc=F.conv2d(h, Wf[i], padding=1)
            y=Abn[i].view(1,-1,1,1)*(acc*a_in[i]*sw[i]) + Bbn[i].view(1,-1,1,1)     # real post-BN
            yr=F.relu(y)
            p=torch.quantile(yr.flatten().float(),0.999).item()
            a_in[i+1]=max(p,1e-6)/127.0
            hq=torch.clamp(torch.round(yr/a_in[i+1]),-128,127)                        # next-layer INT8 (approx)
            h=F.max_pool2d(hq,2) if i in POOL_AFTER else hq
    # ---- per-channel mult/shift/bias per layer (scale[c] = a*a_in*sw/a_out, bias = bb/a_out) ----
    MULT=[]; SHIFT=[]; BIAS=[]
    for i in range(13):
        swv = sw[i].flatten() if W4 else sw[i]           # W4: per-channel weight scale
        scale=(Abn[i]*a_in[i]*swv/a_in[i+1]).numpy()
        bias =np.round((Bbn[i]/a_in[i+1]).numpy()).astype(np.int64)
        m,s=P.quantize_scale(scale)
        MULT.append(m); SHIFT.append(s); BIAS.append(np.clip(bias,P.BIAS_MIN,P.BIAS_MAX))

    MULT_t=[torch.from_numpy(m) for m in MULT]; SHIFT_t=[torch.from_numpy(s) for s in SHIFT]; BIAS_t=[torch.from_numpy(b) for b in BIAS]
    def hw_convfeat(h):
        # integer conv stack EXACTLY as hardware (per-channel requant = convi8pc_requantize), vectorized over channels
        for i in range(13):
            acc=F.conv2d(h.float(), Wf[i], padding=1).long()           # INT32 accumulate (N,C,H,W)
            m=MULT_t[i].view(1,-1,1,1); s=SHIFT_t[i].view(1,-1,1,1); b=BIAS_t[i].view(1,-1,1,1)
            rnd=torch.where(s==0, torch.zeros_like(s), (1<<(s-1)))
            sh=((acc*m + rnd) >> s) + b                                 # arithmetic shift (floor) matches Verilog >>>
            h=torch.clamp(torch.where(sh<0, torch.zeros_like(sh), sh), -128,127)   # relu + clamp -> INT8
            if i in POOL_AFTER: h=F.max_pool2d(h.float(),2).long()
        return h                                                       # (N,512,1,1) INT8

    correct=t=0
    with torch.no_grad():
        for xb,yb in dl:
            h=torch.clamp(torch.round(xb*IN_SCALE),-128,127).long()
            hc=hw_convfeat(h)
            feat=hc.flatten(1).float()*a_in[13]                        # dequant conv features -> float
            logits=classifier(feat)                                    # float 3-layer MLP (downstream)
            correct+=(logits.argmax(1)==yb).sum().item(); t+=yb.size(0)
            if t>=NTEST: break
    acc=100.0*correct/t
    print(f"\n===== VGG-16 CIFAR-100 PER-CHANNEL {'INT4-weight (W4A8, GPTQ)' if W4 else 'INT8'} conv (HW-exact) + float head: {acc:.2f}%  ({correct}/{t}) =====")
    print(f"(per-layer-shift version COLLAPSED to ~1%; float ref 73.58%)")

    # export test images (INT8) for on-board packing + the float classifier weights (host runs it)
    N_EXPORT=min(NTEST,200)
    xs=[]; ys=[]
    with torch.no_grad():
        for xb,yb in dl:
            for i in range(xb.size(0)):
                xs.append(xb[i].numpy()); ys.append(int(yb[i]))
                if len(xs)>=N_EXPORT: break
            if len(xs)>=N_EXPORT: break
    Xq=np.clip(np.round(np.stack(xs)*IN_SCALE),-128,127).astype(np.int8)
    cls_w=[classifier[j].weight.detach().numpy() for j in (0,3,6)]
    cls_b=[classifier[j].bias.detach().numpy()   for j in (0,3,6)]
    out=os.path.join(os.path.dirname(os.path.abspath(__file__)),"vgg16_pc_w4.npz" if W4 else "vgg16_pc.npz")
    np.savez(out, acc=acc, a_in13=a_in[13], Xq=Xq, Y=np.array(ys,np.int32), wbits=4 if W4 else 8,
             cls_w0=cls_w[0],cls_b0=cls_b[0],cls_w1=cls_w[1],cls_b1=cls_b[1],cls_w2=cls_w[2],cls_b2=cls_b[2],
             **{f"W_{i}":Wf[i].to(torch.int8).numpy() for i in range(13)},
             **{f"M_{i}":MULT[i].astype(np.int64) for i in range(13)},
             **{f"S_{i}":SHIFT[i].astype(np.int64) for i in range(13)},
             **{f"B_{i}":BIAS[i].astype(np.int64) for i in range(13)})
    print(f"wrote {out}")

if __name__=="__main__": main()
