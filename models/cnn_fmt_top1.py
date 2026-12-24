#!/usr/bin/env python3
"""cnn_fmt_top1.py -- does INT4 weight storage (W4A8) keep CNN top-1 within the DSE tolerance? (B6-6 gate)

    python3 models/cnn_fmt_top1.py <model> [--n N] [--calib C] [--json out.json]
        model = resnet20 | vgg16 | mobilenetv2 | resnet50

Recipes, all post-training, round-to-nearest, symmetric (the same family as the delivered INT8 PTQ flows
resnet50_pc_ptq.py / mobilenetv2_pc_ptq.py / vgg16_pc_ptq.py: weights per OUTPUT channel on the raw conv
weights -- BN stays a per-channel affine that the hardware folds into its per-channel multiplier --,
activations INT8 per tensor at every conv / linear input, calibrated on held-out images):
    fp32        reference
    w8a8        INT8 weights per channel, INT8 activations            (what the delivered bits run)
    w4a8        INT4 weights per channel in every conv / linear, INT8 activations
    w4a8_fl8    as w4a8, but the first conv and the classifier keep INT8 weights (the usual 4-bit recipe)
Depthwise convs (MobileNetV2) always keep INT8: they run on the dw operator, which this format does not touch.

Data: CIFAR-100 test set (10,000) for resnet20 / vgg16 (chenyaofo hub weights, the ones the delivered
models start from); imagenette2-320 val (3,925 images of 10 ImageNet classes, top-1 over all 1000 classes)
for mobilenetv2 / resnet50 (torchvision weights, as in the delivered PTQ flows).
This is a fake-quant (float-simulated) measurement, not the bit-exact integer forward: it answers the
go / no-go question "does 4-bit lose more than the tolerance (top-1 drop <= 0.5 points, DSE --top1-tol)?".
"""
import argparse
import json
import os
import sys

import numpy as np
import torch
import torch.nn as nn

HOME = os.path.expanduser("~")
CIFAR = os.path.join(HOME, "cifar_data")
NETTE = os.path.join(HOME, "mbv2", "imagenette2-320", "val")
MBV2_PTH = os.path.join(HOME, "mbv2", "mobilenet_v2-b0353104.pth")
# imagenette folder (WordNet id) -> ImageNet-1k class index
NETTE_IDX = {"n01440764": 0, "n02102040": 217, "n02979186": 482, "n03000684": 491, "n03028079": 497,
             "n03394916": 566, "n03417042": 569, "n03425413": 571, "n03445777": 574, "n03888257": 701}


def load_model(name):
    import torchvision
    if name in ("resnet20", "vgg16"):
        hub = {"resnet20": "cifar100_resnet20", "vgg16": "cifar100_vgg16_bn"}[name]
        net = torch.hub.load("chenyaofo/pytorch-cifar-models", hub, pretrained=True, trust_repo=True, verbose=False)
    elif name == "mobilenetv2":
        net = torchvision.models.mobilenet_v2(weights=None)
        net.load_state_dict(torch.load(MBV2_PTH, map_location="cpu"))
    elif name == "resnet50":
        net = torchvision.models.resnet50(weights=torchvision.models.ResNet50_Weights.IMAGENET1K_V1)
    else:
        sys.exit("unknown model " + name)
    return net.eval()


def load_data(name, n, calib):
    """(calib images, eval images, eval labels); calib is disjoint from eval."""
    import torchvision.transforms as T
    from torchvision import datasets
    if name in ("resnet20", "vgg16"):
        tf = T.Compose([T.ToTensor(), T.Normalize((0.5070, 0.4865, 0.4409), (0.2673, 0.2564, 0.2762))])
        test = datasets.CIFAR100(CIFAR, train=False, download=False, transform=tf)
        train = datasets.CIFAR100(CIFAR, train=True, download=False, transform=tf)
        cal = torch.stack([train[i][0] for i in range(calib)])
        idx = range(min(n, len(test)))
        return cal, idx, test
    tf = T.Compose([T.Resize(256), T.CenterCrop(224), T.ToTensor(),
                    T.Normalize((0.485, 0.456, 0.406), (0.229, 0.224, 0.225))])
    ds = datasets.ImageFolder(NETTE, transform=tf)
    ds.target_transform = lambda c: NETTE_IDX[ds.classes[c]]
    g = torch.Generator().manual_seed(0)
    perm = torch.randperm(len(ds), generator=g).tolist()
    cal_idx, ev_idx = perm[:calib], perm[calib:calib + n]
    cal = torch.stack([ds[i][0] for i in cal_idx])
    return cal, ev_idx, ds


def qlayers(net):
    return [(nm, m) for nm, m in net.named_modules() if isinstance(m, (nn.Conv2d, nn.Linear))]


def quant_w(w, bits):
    """symmetric, per output channel, round to nearest; returns the dequantised tensor."""
    qmax = 2 ** (bits - 1) - 1
    s = w.detach().abs().flatten(1).amax(1).clamp(min=1e-12) / qmax
    s = s.view(-1, *([1] * (w.dim() - 1)))
    return torch.clamp(torch.round(w / s), -qmax, qmax) * s


class ActQ:
    """INT8 per-tensor symmetric fake-quant of a layer input; scale = 99.99th percentile of |x| on calib."""

    def __init__(self):
        self.vals, self.scale = [], None

    def __call__(self, mod, inp):
        x = inp[0]
        if self.scale is None:
            v = x.detach().abs().flatten()
            if v.numel() > 200000:
                v = v[torch.randint(0, v.numel(), (200000,))]
            self.vals.append(v)
            return None
        return (torch.clamp(torch.round(x / self.scale), -127, 127) * self.scale,)

    def freeze(self):
        v = torch.cat(self.vals)
        self.scale = max(torch.quantile(v.float(), 0.9999).item(), 1e-8) / 127.0
        self.vals = []


def make(net, recipe):
    import copy
    q = copy.deepcopy(net)
    if recipe == "fp32":
        return q, []
    layers = qlayers(q)
    first, last = layers[0][0], layers[-1][0]
    for nm, m in layers:
        bits = 8
        if recipe.startswith("w4"):
            bits = 4
            if isinstance(m, nn.Conv2d) and m.groups > 1:
                bits = 8                                  # depthwise: dw operator, stays INT8
            if recipe == "w4a8_fl8" and nm in (first, last):
                bits = 8
        m.weight.data = quant_w(m.weight.data, bits)
    hooks = []
    for nm, m in layers:
        a = ActQ()
        hooks.append((a, m.register_forward_pre_hook(a)))
    return q, hooks


def preload(idx, ds):
    """decode the evaluation images once (every recipe sees the same tensors)."""
    idx = list(idx)
    return torch.stack([ds[j][0] for j in idx]), torch.tensor([ds[j][1] for j in idx])


@torch.no_grad()
def evaluate(net, X, Y, bs=250):
    ok = 0
    for i in range(0, len(X), bs):
        ok += (net(X[i:i + bs]).argmax(1) == Y[i:i + bs]).sum().item()
    return 100.0 * ok / len(X)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("model")
    ap.add_argument("--n", type=int, default=10000)
    ap.add_argument("--calib", type=int, default=256)
    ap.add_argument("--json")
    A = ap.parse_args()
    torch.set_num_threads(int(os.environ.get("TOP1_THREADS", "4")))   # shared machine: more threads spin and run slower (ledger )
    torch.manual_seed(0)
    net = load_model(A.model)
    cal, idx, ds = load_data(A.model, A.n, A.calib)
    X, Y = preload(idx, ds)
    res = {"model": A.model, "n_eval": len(X), "n_calib": A.calib}
    for recipe in ("fp32", "w8a8", "w4a8", "w4a8_fl8"):
        q, hooks = make(net, recipe)
        with torch.no_grad():
            for i in range(0, len(cal), 64):
                q(cal[i:i + 64])
        for a, _ in hooks:
            a.freeze()
        res[recipe] = round(evaluate(q, X, Y), 2)
        print("%-12s %-9s top-1 %.2f%%" % (A.model, recipe, res[recipe]), flush=True)
    res["drop_w4a8"] = round(res["w8a8"] - res["w4a8"], 2)
    res["drop_w4a8_fl8"] = round(res["w8a8"] - res["w4a8_fl8"], 2)
    print(json.dumps(res))
    if A.json:
        json.dump(res, open(A.json, "w"), indent=1)


if __name__ == "__main__":
    main()
