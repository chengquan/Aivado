#!/usr/bin/env python3
# -----------------------------------------------------------------
# resnet20_pc_ptq.py -- ResNet-20 (CIFAR-100, chenyaofo cifar100_resnet20 FP32) post-training INT8
#   quantization for the per-channel requant path (pc_mode = 1), the same recipe as resnet50_pc_ptq.py:
#     * BN is not folded into the weights; every per-channel factor lives in the hardware requant
#       out[c] = clamp_i8( relu?( ((acc[c]*mult[c] + round) >>> shift[c]) + bias[c] ) ).
#     * weights INT8 per OUTPUT channel, round to nearest, symmetric [-127, 127].
#     * activations INT8 per tensor, range = 99.99th percentile of |x| on the calibration images.
#     * a residual add needs one scale for both operands, so every tensor of a stage shares one scale:
#       the stage's block outputs, its downsample output, every conv2 output -- and for stage 1 the
#       stem output (block l1b0 has no downsample: its shortcut IS the stem output).
#     * 8x8 global average pool on the pool engine: ONE_DIV = 256 // 64 = 4, an exact /64.
#
#   Calibration: the first N_CALIB (256) CIFAR-100 TRAIN images (as models/cnn_fmt_top1.py); the
#   percentile subsample uses torch.Generator seed 0. Nothing else is random: rerunning gives the
#   same npz bytes for the same torch / torchvision / checkpoint.
#
#   Then the INTEGER reference (resnet50_ref.forward: bit-exact with the convint8 per-channel path
#   and the pool engine, POOL rounding as in the bits without POOL_AVG_FLOOR) runs the full CIFAR-100
#   test set (10,000) and the top-1 is written into the npz.
#
#   usage (WSL; needs torch + torchvision, ~/cifar_data, the torch hub cache of chenyaofo):
#       python3 models/resnet20_pc_ptq.py [n_calib=256] [--n-eval 10000]
#   writes models/resnet20_pc.npz (AIVADO_MODEL_DIR overrides the directory), keys as resnet50_pc.npz
#   plus Xq / Y (the first 20 test images, quantised, and labels: the board's input) and top1.
# -----------------------------------------------------------------
import argparse
import hashlib
import json
import os
import sys

import numpy as np
import torch
import torch.nn.functional as F

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import resnet50_ref as R                       # forward() / requant / gap: the integer reference

DATA = os.environ.get("AIVADO_MODEL_DIR", HERE)
OUT = os.path.join(DATA, "resnet20_pc.npz")
HOME = os.path.expanduser("~")
CIFAR = os.path.join(HOME, "cifar_data")
HUB = os.path.join(HOME, ".cache", "torch", "hub")
REPO = os.path.join(HUB, "chenyaofo_pytorch-cifar-models_master")
CKPT = os.path.join(HUB, "checkpoints", "cifar100_resnet20-23dac2f1.pt")
MEAN, STD = (0.5070, 0.4865, 0.4409), (0.2673, 0.2564, 0.2762)   # chenyaofo's normalisation
PCTL = 99.99
LPCTL = 99.99
N_BOARD = 20                                   # the board runs the first 20 test images (as resnet20_int8.npz)
POOL_K = 8
ONE_DIV = 256 // (POOL_K * POOL_K)             # 4: exact /64


def md5(p):
    return hashlib.md5(open(p, "rb").read()).hexdigest()


def quantize_scale(scale):
    """scale[c] -> (mult 18-bit signed, shift 0..31), mult/2^shift ~= scale (as resnet50_pc_ptq.py)."""
    mult = np.zeros(len(scale), np.int32)
    shift = np.zeros(len(scale), np.int32)
    for c, s in enumerate(scale):
        if s == 0:
            continue
        sh = 0
        while abs(s) * (1 << sh) < 131071 and sh < 31:
            sh += 1
        m = int(round(s * (1 << sh)))
        while abs(m) > 131071 and sh > 0:
            sh -= 1
            m = int(round(s * (1 << sh)))
        if abs(m) > 131071:
            raise SystemExit("scale %g does not fit an 18-bit multiplier" % s)
        mult[c], shift[c] = m, sh
    return mult, shift


class Rec:
    """A random subsample of |values| per tensor name, enough for a percentile (as resnet50_pc_ptq.py)."""
    def __init__(self, keep=400000):
        self.d, self.keep = {}, keep
        self.g = torch.Generator().manual_seed(0)

    def __call__(self, name, t):
        v = t.detach().flatten().abs()
        if v.numel() > self.keep:
            v = v[torch.randint(0, v.numel(), (self.keep,), generator=self.g)]
        self.d.setdefault(name, []).append(v)

    def pctl(self, name, q):
        return float(np.percentile(torch.cat(self.d[name]).numpy(), q))


def load_net():
    net = torch.hub.load(REPO, "cifar100_resnet20", source="local", pretrained=True, verbose=False)
    return net.eval()


def build_ops(net):
    """Flat op list in execution order (c1, ds, c2 per block: the shortcut is ready before the add)."""
    ops = [dict(name="stem", conv=net.conv1, bn=net.bn1, relu=True, src=-1, res_from=None, res_relu=False, stage=0)]
    cur = 0
    for li, layer in enumerate([net.layer1, net.layer2, net.layer3]):
        for bi, blk in enumerate(layer):
            n = "l%db%d" % (li + 1, bi)
            x = cur
            ops.append(dict(name=n + "_c1", conv=blk.conv1, bn=blk.bn1, relu=True, src=x,
                            res_from=None, res_relu=False, stage=None))
            c1 = len(ops) - 1
            sc = x
            if blk.downsample is not None:
                ops.append(dict(name=n + "_ds", conv=blk.downsample[0], bn=blk.downsample[1], relu=False, src=x,
                                res_from=None, res_relu=False, stage=li))
                sc = len(ops) - 1
            ops.append(dict(name=n + "_c2", conv=blk.conv2, bn=blk.bn2, relu=False, src=c1,
                            res_from=sc, res_relu=True, stage=li))
            cur = len(ops) - 1
    return ops


def fp_forward(net, x, rec):
    h = F.relu(net.bn1(net.conv1(x)))
    rec("stage0_out", h)                       # the stem output is l1b0's shortcut
    for li, layer in enumerate([net.layer1, net.layer2, net.layer3]):
        for bi, blk in enumerate(layer):
            n = "l%db%d" % (li + 1, bi)
            o = F.relu(blk.bn1(blk.conv1(h)))
            rec(n + "_c1", o)
            o = blk.bn2(blk.conv2(o))
            rec("stage%d_branch" % li, o)
            idt = h
            if blk.downsample is not None:
                idt = blk.downsample(h)
                rec("stage%d_branch" % li, idt)
            h = F.relu(o + idt)
            rec("stage%d_out" % li, h)
    return net.fc(torch.flatten(F.adaptive_avg_pool2d(h, 1), 1))


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("n_calib", nargs="?", type=int, default=256)
    ap.add_argument("--n-eval", type=int, default=10000)
    a = ap.parse_args()
    torch.manual_seed(0)
    torch.set_num_threads(int(os.environ.get("TOP1_THREADS", "4")))
    import torchvision.transforms as T
    from torchvision import datasets
    tf = T.Compose([T.ToTensor(), T.Normalize(MEAN, STD)])
    train = datasets.CIFAR100(CIFAR, train=True, download=False, transform=tf)
    test = datasets.CIFAR100(CIFAR, train=False, download=False, transform=tf)
    net = load_net()
    ops = build_ops(net)
    print("ops: %d convs; checkpoint md5 %s" % (len(ops), md5(CKPT)))

    rec = Rec()
    lg = []
    with torch.no_grad():
        cal = torch.stack([train[i][0] for i in range(a.n_calib)])
        for b in range(0, a.n_calib, 64):
            lg.append(fp_forward(net, cal[b:b + 64], rec).numpy())
    lg = np.concatenate(lg)

    # input: the whole normalised range maps onto [-127, 127]
    lo = (0.0 - np.array(MEAN)) / np.array(STD)
    hi = (1.0 - np.array(MEAN)) / np.array(STD)
    in_scale = 127.0 / float(max(np.abs(lo).max(), np.abs(hi).max()))

    stage_hi = []
    for li in range(3):
        ho = rec.pctl("stage%d_out" % li, PCTL)
        hb = rec.pctl("stage%d_branch" % li, PCTL)
        stage_hi.append(max(ho, hb))
        print("  stage %d: block outputs p%s = %.3f, add operands = %.3f" % (li + 1, PCTL, ho, hb))
    a_out = [127.0 / stage_hi[o["stage"]] if o["stage"] is not None else 127.0 / max(rec.pctl(o["name"], PCTL), 1e-6)
             for o in ops]

    W8, MULT, SHIFT, BIAS, META = {}, {}, {}, {}, []
    for i, o in enumerate(ops):
        a_in = in_scale if o["src"] < 0 else a_out[o["src"]]
        c, b = o["conv"], o["bn"]
        W = c.weight.detach()
        aa = b.weight.detach() / torch.sqrt(b.running_var.detach() + b.eps)
        bb = b.bias.detach() - b.running_mean.detach() * aa
        sw = W.abs().amax(dim=(1, 2, 3)).clamp(min=1e-12) / 127.0
        Wq = torch.clamp(torch.round(W / sw[:, None, None, None]), -127, 127).to(torch.int8)
        scale = (aa * sw * a_out[i] / a_in).numpy().astype(np.float64)
        bias = np.round((bb * a_out[i]).numpy().astype(np.float64))
        if int((np.abs(bias) > 32767).sum()):
            print("  ! %s: bias clipped to 16 bit" % o["name"])
        W8[i] = Wq.numpy()
        MULT[i], SHIFT[i] = quantize_scale(scale)
        BIAS[i] = np.clip(bias, -32768, 32767).astype(np.int32)
        META.append(dict(name=o["name"], type="conv", cin=int(c.in_channels), cout=int(c.out_channels),
                         k=int(c.kernel_size[0]), stride=int(c.stride[0]), pad=int(c.padding[0]),
                         relu=bool(o["relu"]), src=o["src"], res_from=o["res_from"],
                         res_relu=bool(o["res_relu"]), a_in=a_in, a_out=a_out[i]))

    fw, fb = net.fc.weight.detach(), net.fc.bias.detach()          # [100, 64]
    swf = fw.abs().amax(dim=1).clamp(min=1e-12) / 127.0
    fcq = torch.clamp(torch.round(fw / swf[:, None]), -127, 127).to(torch.int8)
    a_logit = 127.0 / max(float(np.percentile(np.abs(lg), LPCTL)), 1e-6)
    pool_gain = ONE_DIV / 256.0
    fc_scale = (swf / (a_out[-1] * pool_gain * POOL_K * POOL_K)).numpy().astype(np.float64) * a_logit
    fc_mult, fc_shift = quantize_scale(fc_scale)
    fc_bias = np.clip(np.round(fb.numpy().astype(np.float64) * a_logit), -32768, 32767).astype(np.int32)

    Z = dict(fc_q=fcq.numpy(), fc_mult=fc_mult, fc_shift=fc_shift, fc_bias=fc_bias,
             pool_k=np.int32(POOL_K), pool_onediv=np.int32(ONE_DIV), wbits=np.int32(8),
             a_logit=np.float64(a_logit), in_scale=np.float64(in_scale), meta=json.dumps(META),
             **{"W%d" % i: w for i, w in W8.items()}, **{"M%d" % i: m for i, m in MULT.items()},
             **{"S%d" % i: s for i, s in SHIFT.items()}, **{"B%d" % i: b for i, b in BIAS.items()})

    # ---- full test set: FP32 and the integer reference ----
    n = min(a.n_eval, len(test))
    ok_fp = ok_q = 0
    Xq, Y = [], []
    for j in range(n):
        x, y = test[j]
        with torch.no_grad():
            ok_fp += int(net(x[None]).argmax(1).item() == y)
        q = R.forward(x.numpy(), Z, META)
        ok_q += int(int(np.asarray(q).argmax()) == y)
        if j < N_BOARD:
            Xq.append(R.quantize_input(x.numpy(), in_scale).astype(np.int8))
            Y.append(y)
        if (j + 1) % 1000 == 0:
            print("  [%d] fp32 %.2f%%  int8 per-channel (integer reference) %.2f%%"
                  % (j + 1, 100.0 * ok_fp / (j + 1), 100.0 * ok_q / (j + 1)), flush=True)
    top1, top1_fp = 100.0 * ok_q / n, 100.0 * ok_fp / n
    print("CIFAR-100 test %d: FP32 %.2f%%  INT8 per-channel integer reference %.2f%% (%d/%d)"
          % (n, top1_fp, top1, ok_q, n))
    recipe = ("resnet20_pc_ptq.py: chenyaofo cifar100_resnet20 (md5 %s); W8 per-out-channel RTN; A8 per tensor p%s of "
              "first %d CIFAR-100 train images (Rec seed 0); stage-shared residual scales; integer reference resnet50_ref.forward"
              % (md5(CKPT), PCTL, a.n_calib))
    np.savez_compressed(OUT, Xq=np.stack(Xq), Y=np.array(Y, np.int32), top1=np.float64(top1),
                        top1_fp32=np.float64(top1_fp), n_eval=np.int32(n), recipe=recipe, **Z)
    print("wrote %s (%.2f MB, md5 %s)" % (OUT, os.path.getsize(OUT) / 1e6, md5(OUT)))


if __name__ == "__main__":
    main()
