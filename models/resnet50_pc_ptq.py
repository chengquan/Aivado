#!/usr/bin/env python3
# -----------------------------------------------------------------
# resnet50_pc_ptq.py -- ResNet-50 (ImageNet, torchvision IMAGENET1K_V1) post-training INT8
#   quantization for the per-channel requant path (pc_mode, convi8pc_top). Same recipe as
#   mobilenetv2_pc_ptq.py:
#     * BN is never folded into the weights; every per-channel factor lives in the hardware
#       requant  out[c] = clamp_i8( relu?( ((acc[c]*mult[c] + round) >>> shift[c]) + bias[c] ) ).
#     * weights are quantised per OUTPUT channel (the scale folds into the same per-channel mult).
#
#   What ResNet-50 adds:
#     * The residual add runs inside the last conv of each bottleneck (reg27 res_base) and is
#       followed by ReLU (reg28[0] ResAdd_relu). Both operands of an INT8 add must share one scale,
#       and a block's output is the next block's shortcut, so ALL blocks of a stage share one
#       activation scale: the downsample conv, every conv3 and every block output of that stage.
#     * 3x3 stride-2 max pool on the pool engine: a max of INT8 values needs no requant, so the
#       pooled tensor keeps the stem's scale.
#     * 7x7 global average pool: the engine multiplies by ONE_DIV = 256 // 49 = 5 and shifts by 8
#       (divides by 51.2, not 49); the factor is folded into the FC's per-channel scale.
#
#   Calibration uses Imagenette TRAIN images; resnet50_ref.py evaluates on Imagenette VAL.
#
#   usage: python3 resnet50_pc_ptq.py [n_calib]
#   data : AIVADO_MODEL_DIR (default: this directory) holds resnet50-0676ba61.pth and
#          imagenette2-320/; resnet50_pc.npz is written there.
#          (weights: https://download.pytorch.org/models/resnet50-0676ba61.pth)
# -----------------------------------------------------------------
import json
import os
import sys

import numpy as np
import torch
import torch.nn.functional as F

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import resnet50_ref as R

OUT = R.NPZ
N_CALIB = int(sys.argv[1]) if len(sys.argv) > 1 else 256
W4 = os.environ.get("W4", "0") == "1"   # INT4 weights by GPTQ (see the W4 section in main); write to R50_NPZ

IN_SCALE = 48.0       # 127/2.64: the ImageNet-normalised input range is [-2.118, +2.640]
PCTL = float(os.environ.get("R50_PCTL", "99.99"))        # activation-range percentile
#   A stage's shared scale has to cover the block outputs (>= 0 after ReLU) and the two operands
#   of every add (the conv3 / downsample outputs, signed). R50_BRANCH scales how much of the
#   operands' own range is kept: 0 = size the stage for the block outputs only (operands that
#   exceed it saturate before the add), 1 = cover the operands' percentile too.
BRANCH = float(os.environ.get("R50_BRANCH", "1.0"))
LPCTL = float(os.environ.get("R50_LPCTL", "99.99"))      # logit-range percentile


def quantize_scale(scale):
    """scale[c] -> (mult 18-bit signed, shift 0..31) with mult/2^shift ~= scale."""
    mult = np.zeros(len(scale), np.int32)
    shift = np.zeros(len(scale), np.int32)
    for c, s in enumerate(scale):
        if s == 0:
            continue
        sh = 0
        a = abs(s)
        while a * (1 << sh) < 131071 and sh < 31:
            sh += 1
        m = int(round(s * (1 << sh)))
        while abs(m) > 131071 and sh > 0:
            sh -= 1
            m = int(round(s * (1 << sh)))
        if abs(m) > 131071:
            raise SystemExit("scale %g does not fit an 18-bit multiplier" % s)
        mult[c] = m
        shift[c] = sh
    return mult, shift


def build_ops(net):
    """Flat op list in execution order. Each: name, type, conv/bn modules, relu, src, res_from,
    res_relu, plus 'stage' (ops that must share the stage scale carry the stage index)."""
    ops = [dict(name="stem", type="conv", conv=net.conv1, bn=net.bn1, relu=True, src=-1,
                res_from=None, res_relu=False, stage=None),
           dict(name="maxpool", type="pool", k=3, stride=2, pad=1, src=0, stage=None)]
    cur = 1
    for li, layer in enumerate([net.layer1, net.layer2, net.layer3, net.layer4]):
        for bi, blk in enumerate(layer):
            n = "l%db%d" % (li + 1, bi)
            x = cur
            ops.append(dict(name=n + "_c1", type="conv", conv=blk.conv1, bn=blk.bn1, relu=True, src=x,
                            res_from=None, res_relu=False, stage=None))
            c1 = len(ops) - 1
            ops.append(dict(name=n + "_c2", type="conv", conv=blk.conv2, bn=blk.bn2, relu=True, src=c1,
                            res_from=None, res_relu=False, stage=None))
            c2 = len(ops) - 1
            sc = x
            if blk.downsample is not None:
                ops.append(dict(name=n + "_ds", type="conv", conv=blk.downsample[0], bn=blk.downsample[1],
                                relu=False, src=x, res_from=None, res_relu=False, stage=li))
                sc = len(ops) - 1
            ops.append(dict(name=n + "_c3", type="conv", conv=blk.conv3, bn=blk.bn3, relu=False, src=c2,
                            res_from=sc, res_relu=True, stage=li))
            cur = len(ops) - 1
    return ops


class Rec:
    """Keeps a random subsample of |values| per tensor name (a percentile needs no more)."""
    def __init__(self, keep=400000):
        self.d = {}
        self.keep = keep
        self.g = torch.Generator().manual_seed(0)

    def __call__(self, name, t):
        v = t.detach().flatten().abs()
        if v.numel() > self.keep:
            v = v[torch.randint(0, v.numel(), (self.keep,), generator=self.g)]
        self.d.setdefault(name, []).append(v)

    def pctl(self, name, q):
        return float(np.percentile(torch.cat(self.d[name]).numpy(), q))


def fp_forward(net, x, rec):
    """The float network, written out so every tensor the hardware materialises is recorded."""
    h = F.relu(net.bn1(net.conv1(x)))
    rec("stem", h)
    h = F.max_pool2d(h, 3, 2, 1)
    for li, layer in enumerate([net.layer1, net.layer2, net.layer3, net.layer4]):
        for bi, blk in enumerate(layer):
            n = "l%db%d" % (li + 1, bi)
            o = F.relu(blk.bn1(blk.conv1(h)))
            rec(n + "_c1", o)
            o = F.relu(blk.bn2(blk.conv2(o)))
            rec(n + "_c2", o)
            o = blk.bn3(blk.conv3(o))
            rec("stage%d_branch" % li, o)
            idt = h
            if blk.downsample is not None:
                idt = blk.downsample(h)
                rec("stage%d_branch" % li, idt)
            h = F.relu(o + idt)
            rec("stage%d_out" % li, h)
    return net.fc(torch.flatten(F.adaptive_avg_pool2d(h, 1), 1))


def main():
    net = R.fp32_model()
    ops = build_ops(net)
    nconv = sum(1 for o in ops if o["type"] == "conv")
    print("ops: %d (%d convs + maxpool)" % (len(ops), nconv))

    ds, idx = R.calib_indices(N_CALIB)
    rec = Rec()
    logits = []
    with torch.no_grad():
        for b in range(0, N_CALIB, 32):
            x = torch.stack([ds[int(i)][0] for i in idx[b:b + 32]])
            logits.append(fp_forward(net, x, rec).numpy())
    lg = np.concatenate(logits)
    print("calibration: %d Imagenette train images" % N_CALIB)

    # ---------------------------------------------------------------- activation scales
    stage_hi = []
    for li in range(4):
        ho = rec.pctl("stage%d_out" % li, PCTL)
        hb = rec.pctl("stage%d_branch" % li, PCTL)
        hi = max(ho, BRANCH * hb)
        stage_hi.append(hi)
        print("  stage %d: block outputs p%s = %.3f, add operands p%s = %.3f -> range %.3f"
              % (li + 1, PCTL, ho, PCTL, hb, hi))
    a_out = [0.0] * len(ops)
    for i, o in enumerate(ops):
        if o["type"] == "pool":
            a_out[i] = a_out[o["src"]]                       # max of INT8 values: scale unchanged
        elif o["stage"] is not None:
            a_out[i] = 127.0 / stage_hi[o["stage"]]
        else:
            a_out[i] = 127.0 / max(rec.pctl(o["name"], PCTL), 1e-6)

    # ---------------------------------------------------------------- W4: GPTQ statistics
    #   W4=1 (INT4 weight tier, CONV_WT_FMT_SET=16'h0001): every conv and the FC get INT4 weights per output channel by
    #   GPTQ (w4_gptq.py). Its statistic is each layer's input Gram matrix on the calibration images, with the input
    #   quantised at that layer's INT8 scale (a second pass over the float network) -- the recipe models/cnn_ptq4.py
    #   measured (ResNet-50 gptq: -0.08 top-1 points against INT8). Output: R50_NPZ (resnet50_pc_w4.npz).
    HG, HFC = {}, None
    if W4:
        import w4_gptq

        def hook_for(i):
            o = ops[i]
            c = o["conv"]
            ain = IN_SCALE if o["src"] < 0 else a_out[o["src"]]

            def hook(mod, inp):
                xq = torch.clamp(torch.round(inp[0] * ain), -128, 127).double()
                u = F.unfold(xq, c.kernel_size, padding=c.padding, stride=c.stride)
                u = u.permute(1, 0, 2).reshape(u.shape[1], -1)
                HG[i] = HG.get(i, 0) + u @ u.t()
            return hook
        hooks = [o["conv"].register_forward_pre_hook(hook_for(i)) for i, o in enumerate(ops) if o["type"] == "conv"]
        fc_in = []
        hooks.append(net.fc.register_forward_pre_hook(lambda m, inp: fc_in.append(inp[0].detach())))
        with torch.no_grad():
            for b in range(0, N_CALIB, 16):
                net(torch.stack([ds[int(i)][0] for i in idx[b:b + 16]]))
        for h in hooks:
            h.remove()
        #   the FC's hardware input is the INT8 global average pool: sum of 49 INT8 values * ONE_DIV(5) >> 8
        xf = torch.clamp(torch.round(torch.cat(fc_in) * a_out[-1] * 49 * 5 / 256.0), -128, 127).double()
        HFC = xf.t() @ xf
        print("W4: GPTQ statistics for %d convs + FC" % len(HG))

    W8, MULT, SHIFT, BIAS, META = {}, {}, {}, {}, []
    for i, o in enumerate(ops):
        a_in = IN_SCALE if o["src"] < 0 else a_out[o["src"]]
        if o["type"] == "pool":
            META.append(dict(name=o["name"], type="pool", k=o["k"], stride=o["stride"], pad=o["pad"],
                             src=o["src"], a_in=a_in, a_out=a_out[i]))
            continue
        c, b = o["conv"], o["bn"]
        W = c.weight.detach()                                    # RAW weights, BN not folded
        aa = b.weight.detach() / torch.sqrt(b.running_var.detach() + b.eps)     # BN: y = aa*conv + bb
        bb = b.bias.detach() - b.running_mean.detach() * aa
        if W4:                                                   # INT4, GPTQ, per-OUTPUT-channel scale sw
            Wi4, sw = w4_gptq.gptq_int4_H(W, HG[i])
            Wq = Wi4.to(torch.int8)
        else:
            sw = W.abs().amax(dim=(1, 2, 3)).clamp(min=1e-12) / 127.0             # per-OUTPUT-channel
            Wq = torch.clamp(torch.round(W / sw[:, None, None, None]), -127, 127).to(torch.int8)
        scale = (aa * sw * a_out[i] / a_in).numpy().astype(np.float64)
        bias = np.round((bb * a_out[i]).numpy().astype(np.float64))
        nclip = int((np.abs(bias) > 32767).sum())
        if nclip:
            print("  ! %s: %d bias values clipped to 16 bit" % (o["name"], nclip))
        W8[i] = Wq.numpy()
        MULT[i], SHIFT[i] = quantize_scale(scale)
        BIAS[i] = np.clip(bias, -32768, 32767).astype(np.int32)
        META.append(dict(name=o["name"], type="conv", cin=int(c.in_channels), cout=int(c.out_channels),
                         k=int(c.kernel_size[0]), stride=int(c.stride[0]), pad=int(c.padding[0]),
                         relu=bool(o["relu"]), src=o["src"], res_from=o["res_from"],
                         res_relu=bool(o["res_relu"]), a_in=a_in, a_out=a_out[i]))

    # ---------------------------------------------------------------- head, on the accelerator
    POOL_K = 7
    ONE_DIV = 256 // (POOL_K * POOL_K)                # 5: the engine divides by 51.2, not 49
    pool_gain = ONE_DIV / 256.0
    fw = net.fc.weight.detach()                       # [1000, 2048]
    fb = net.fc.bias.detach()
    a_pool = a_out[-1]
    if W4:
        fci, swf = w4_gptq.gptq_int4_H(fw, HFC)
        fcq = fci.to(torch.int8)
    else:
        swf = fw.abs().amax(dim=1).clamp(min=1e-12) / 127.0
        fcq = torch.clamp(torch.round(fw / swf[:, None]), -127, 127).to(torch.int8)
    # The logits land in INT8 too, so their scale comes from the MEASURED logit range
    # (a worst-case bound would saturate most classes at 127 and break argmax).
    lhi = float(np.percentile(np.abs(lg), LPCTL))
    a_logit = 127.0 / max(lhi, 1e-6)
    print("  logits +-%.2f (p%s = %.2f) -> a_logit %.3f" % (np.abs(lg).max(), LPCTL, lhi, a_logit))
    fc_scale = (swf / (a_pool * pool_gain * POOL_K * POOL_K)).numpy().astype(np.float64) * a_logit
    fc_mult, fc_shift = quantize_scale(fc_scale)
    fc_bias = np.clip(np.round(fb.numpy().astype(np.float64) * a_logit), -32768, 32767).astype(np.int32)

    np.savez_compressed(OUT,
                        fc_q=fcq.numpy(), fc_mult=fc_mult, fc_shift=fc_shift, fc_bias=fc_bias,
                        pool_k=np.int32(POOL_K), pool_onediv=np.int32(ONE_DIV), wbits=np.int32(4 if W4 else 8),
                        a_logit=np.float64(a_logit), in_scale=np.float64(IN_SCALE),
                        meta=json.dumps(META),
                        **{"W%d" % i: w for i, w in W8.items()},
                        **{"M%d" % i: m for i, m in MULT.items()},
                        **{"S%d" % i: s for i, s in SHIFT.items()},
                        **{"B%d" % i: b for i, b in BIAS.items()})
    print("wrote %s (%.2f MB)" % (OUT, os.path.getsize(OUT) / 1e6))


if __name__ == "__main__":
    main()
