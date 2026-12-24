#!/usr/bin/env python3
# -----------------------------------------------------------------
# mobilenetv2_pc_ptq.py -- MobileNetV2 (ImageNet) post-training INT8 quantization for the
#   per-channel requant path (pc_mode, convi8pc_top). 8th model; same flow as the other seven.
#
#   Design follows the lesson recorded in vgg16_pc_ptq.py: **BN is never folded into the weights**
#   (folding a per-channel scale in makes them imbalanced and INT8 kills the small channels).
#   Instead every per-channel factor lives in the hardware requant, which is exactly an affine:
#       out[c] = clamp_i8( relu?( ((acc[c]*mult[c] + round) >>> shift[c]) + bias[c] ) )
#   MobileNetV2 needs per-OUTPUT-CHANNEL weight scales too (depthwise channels differ wildly),
#   and that is free: a per-co weight scale folds into the same per-co mult.
#
#   ReLU6 costs no hardware: pick the output activation scale so 6.0 -> 127, and the INT8
#   saturation the hardware already does IS the upper clamp (the standard TFLite trick).
#
#   usage: python3 mobilenetv2_pc_ptq.py [n_calib] [n_eval]
# -----------------------------------------------------------------
import os, sys, json
import numpy as np
import torch, torch.nn as nn
import torchvision
from torchvision import transforms

HERE = os.path.dirname(os.path.abspath(__file__))
WPTH = os.path.join(HERE, "mobilenet_v2-b0353104.pth")
DATA = os.path.join(HERE, "imagenette2-320")
OUT  = os.path.join(HERE, "mobilenetv2_pc.npz")

N_CALIB = int(sys.argv[1]) if len(sys.argv) > 1 else 128
N_EVAL  = int(sys.argv[2]) if len(sys.argv) > 2 else 200

IN_SCALE   = 48.0     # 127/2.64: the ImageNet-normalised input range is [-2.118, +2.640].
                      # 64.0 pushed 2.4% of pixels past +-127 and clipped them.
RELU6_SCALE = 127.0 / 6.0     # 6.0 -> 127, so INT8 saturation == ReLU6's upper clamp
PCTL = float(os.environ.get("MBV2_PCTL", "99.9"))   # activation-range percentile (env-overridable)


# ---------------------------------------------------------------- model surgery
def collect(model):
    """Walk MobileNetV2 into a flat op list the accelerator can execute.

    Each conv entry: name, conv module, bn module, relu6(bool), stride, groups,
    plus 'res_from' when the block output is added to a previous tensor.
    """
    ops = []
    feats = model.features
    for bi, blk in enumerate(feats):
        if isinstance(blk, torchvision.ops.misc.Conv2dNormActivation):     # stem / final 1x1
            c = blk[0]; b = blk[1]
            ops.append(dict(name=f"f{bi}", conv=c, bn=b, relu6=True, res_from=None))
        else:                                                              # InvertedResidual
            use_res = blk.use_res_connect
            sub = list(blk.conv)
            first = len(ops)
            for si, layer in enumerate(sub):
                if isinstance(layer, torchvision.ops.misc.Conv2dNormActivation):
                    ops.append(dict(name=f"f{bi}.{si}", conv=layer[0], bn=layer[1],
                                    relu6=True, res_from=None))
                elif isinstance(layer, nn.Conv2d):                         # linear projection
                    ops.append(dict(name=f"f{bi}.{si}", conv=layer, bn=sub[si + 1],
                                    relu6=False, res_from=(first - 1) if use_res else None))
    return ops


def main():
    sd = torch.load(WPTH, map_location="cpu")
    net = torchvision.models.mobilenet_v2(weights=None)
    net.load_state_dict(sd)
    net.eval()

    ops = collect(net)
    ndw = sum(1 for o in ops if o["conv"].groups > 1)
    print(f"ops: {len(ops)} convs  (depthwise {ndw}, pointwise/normal {len(ops)-ndw})")

    # ---------------------------------------------------------------- calibration data
    tf = transforms.Compose([transforms.Resize(256), transforms.CenterCrop(224),
                             transforms.ToTensor(),
                             transforms.Normalize([0.485, 0.456, 0.406], [0.229, 0.224, 0.225])])
    ds = torchvision.datasets.ImageFolder(os.path.join(DATA, "val"), tf)
    g = torch.Generator().manual_seed(0)
    idx = torch.randperm(len(ds), generator=g)
    calib = torch.stack([ds[int(i)][0] for i in idx[:N_CALIB]])
    print(f"calibration: {tuple(calib.shape)} from {DATA}")

    # ---------------------------------------------------------------- record activation ranges
    acts = {}
    hooks = []
    for i, o in enumerate(ops):
        def mk(i):
            def h(mod, inp, out):
                acts.setdefault(i, []).append(out.detach().flatten().abs())
            return h
        hooks.append(o["bn"].register_forward_hook(mk(i)))
    with torch.no_grad():
        net(calib)
    for h in hooks: h.remove()

    # ---------------------------------------------------------------- per-layer quant params
    a_in = [0.0] * len(ops)
    a_out = [0.0] * len(ops)
    for i, o in enumerate(ops):
        v = torch.cat(acts[i]).float().numpy()
        hi = float(np.percentile(v, PCTL))
        if o["relu6"]:
            hi = min(hi, 6.0)      # ReLU6 bounds it; INT8 saturation still enforces the clamp
        a_out[i] = 127.0 / max(hi, 1e-6)
    # residual adds require both operands to share a scale -> force the projection to the block input's.
    # res_from already indexes the op that PRODUCES the block input, so use it directly.
    # Chained blocks share one scale transitively, so propagate forward in order.
    for i, o in enumerate(ops):
        if o["res_from"] is not None:
            a_out[i] = a_out[o["res_from"]]
    a_in[0] = IN_SCALE
    for i in range(1, len(ops)):
        a_in[i] = a_out[i - 1]

    W8, MULT, SHIFT, BIAS, META = [], [], [], [], []
    for i, o in enumerate(ops):
        c, b = o["conv"], o["bn"]
        W = c.weight.detach()                                   # RAW weights, BN not folded
        gm = b.weight.detach(); be = b.bias.detach()
        mu = b.running_mean.detach(); var = b.running_var.detach()
        aa = gm / torch.sqrt(var + b.eps)                        # BN: y = aa*conv + bb
        bb = be - gm * mu / torch.sqrt(var + b.eps)

        sw = W.abs().amax(dim=(1, 2, 3)).clamp(min=1e-12) / 127.0     # per-OUTPUT-channel
        Wq = torch.clamp(torch.round(W / sw[:, None, None, None]), -127, 127).to(torch.int8)

        scale = (aa * sw * a_out[i] / a_in[i]).numpy().astype(np.float64)
        bias = (bb * a_out[i]).numpy().astype(np.float64)
        mult, shift = quantize_scale(scale)
        W8.append(Wq.numpy())
        MULT.append(mult); SHIFT.append(shift)
        BIAS.append(np.clip(np.round(bias), -32768, 32767).astype(np.int32))
        META.append(dict(name=o["name"], cin=int(c.in_channels), cout=int(c.out_channels),
                         k=int(c.kernel_size[0]), stride=int(c.stride[0]), pad=int(c.padding[0]),
                         groups=int(c.groups), relu=bool(o["relu6"]),
                         res_from=o["res_from"], a_in=a_in[i], a_out=a_out[i]))

    # ---------------------------------------------------------------- head, on the accelerator
    # pool: avg = (sum * ONE_DIV) >> 8 with ONE_DIV = 256 // (7*7) = 5  (integer reciprocal, floor)
    POOL_K = 7
    ONE_DIV = 256 // (POOL_K * POOL_K)
    pool_gain = ONE_DIV / 256.0                       # what the hardware actually divides by
    # FC as a 1x1 convolution over the 1x1x1280 pooled tensor.
    fw = net.classifier[1].weight.detach()            # [1000, 1280]
    fb = net.classifier[1].bias.detach()
    a_pool = a_out[-1]                                # pooled tensor keeps the last conv's scale
    swf = fw.abs().amax(dim=1).clamp(min=1e-12) / 127.0
    fcq = torch.clamp(torch.round(fw / swf[:, None]), -127, 127).to(torch.int8)
    # Logits only need to be ORDERED for argmax, but they still land in INT8, so the scale has to
    # come from the MEASURED logit range. A worst-case analytic bound saturated almost every class
    # at 127; argmax then returns the lowest index and top-1 collapsed to 9%.
    with torch.no_grad():
        lg = net(calib).numpy()
    lpctl = float(os.environ.get("MBV2_LPCTL", "99.99"))
    lhi = float(np.percentile(np.abs(lg), lpctl))
    a_logit = 127.0 / max(lhi, 1e-6)
    print("  logits +-%.2f  (p%s = %.2f)  -> a_logit %.3f"
          % (np.abs(lg).max(), lpctl, lhi, a_logit))
    # acc_fc[c] = sum_k fcq[c,k] * pooled[k];  pooled = real * a_pool * pool_gain / (1/POOL_K^2)
    #   real_fc[c] = acc_fc[c] * swf[c] / (a_pool * pool_gain * POOL_K * POOL_K)
    fc_scale = (swf / (a_pool * pool_gain * POOL_K * POOL_K)).numpy().astype(np.float64) * a_logit
    fc_mult, fc_shift = quantize_scale(fc_scale)
    fc_bias = np.clip(np.round(fb.numpy().astype(np.float64) * a_logit), -32768, 32767).astype(np.int32)
    print(f"head: pool 7x7 ONE_DIV={ONE_DIV} (hw divides by {256/ONE_DIV:.2f}, not 49) ; "
          f"FC as 1x1 conv 1280->1000")

    np.savez_compressed(OUT,
                        fc_q=fcq.numpy(), fc_mult=fc_mult, fc_shift=fc_shift, fc_bias=fc_bias,
                        pool_k=np.int32(POOL_K), pool_onediv=np.int32(ONE_DIV),
                        a_logit=np.float64(a_logit),
                        **{f"W{i}": w for i, w in enumerate(W8)},
                        **{f"M{i}": m for i, m in enumerate(MULT)},
                        **{f"S{i}": s for i, s in enumerate(SHIFT)},
                        **{f"B{i}": b for i, b in enumerate(BIAS)},
                        meta=json.dumps(META),
                        fc_w=net.classifier[1].weight.detach().numpy(),
                        fc_b=net.classifier[1].bias.detach().numpy(),
                        in_scale=np.float64(IN_SCALE))
    print(f"wrote {OUT}  ({os.path.getsize(OUT)/1e6:.2f} MB)")
    return net, ops, META, W8, MULT, SHIFT, BIAS, ds, idx


def quantize_scale(scale):
    """scale[c] -> (mult 18-bit signed, shift 0..31) with mult/2^shift ~= scale."""
    mult = np.zeros(len(scale), np.int32); shift = np.zeros(len(scale), np.int32)
    for c, s in enumerate(scale):
        if s == 0:
            continue
        sh = 0
        a = abs(s)
        while a * (1 << sh) < 131071 and sh < 31:     # fill the 18-bit signed range (2^17-1)
            sh += 1
        m = int(round(s * (1 << sh)))
        while abs(m) > 131071 and sh > 0:
            sh -= 1; m = int(round(s * (1 << sh)))
        mult[c] = m; shift[c] = sh
    return mult, shift


if __name__ == "__main__":
    main()
