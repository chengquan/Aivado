#!/usr/bin/env python3
# inspect_vgg16.py -- load pretrained cifar100_vgg16_bn, print structure (conv widths, FC, maxpools)
#   + float accuracy, to plan the hardware VGG-16 (CHout tiling for 512-ch convs).
import os, torch
try:
    m=torch.hub.load("chenyaofo/pytorch-cifar-models","cifar100_vgg16_bn",pretrained=True,trust_repo=True)
except Exception as e:
    print("HUB FAIL:",repr(e)); raise SystemExit(1)
m.eval()
print("=== layers (Conv/BN/Pool/Linear in order) ===")
for name,mod in m.named_modules():
    t=type(mod).__name__
    if t=="Conv2d": print(f"{name:26s} Conv in={mod.in_channels} out={mod.out_channels} k={mod.kernel_size} s={mod.stride} p={mod.padding} bias={mod.bias is not None}")
    elif t=="BatchNorm2d": print(f"{name:26s} BN {mod.num_features}")
    elif t=="MaxPool2d": print(f"{name:26s} MaxPool k={mod.kernel_size} s={mod.stride}")
    elif t=="Linear": print(f"{name:26s} Linear in={mod.in_features} out={mod.out_features} bias={mod.bias is not None}")
import numpy as np
from torchvision import datasets, transforms
MEAN=(0.5071,0.4865,0.4409); STD=(0.2673,0.2564,0.2762)
tf=transforms.Compose([transforms.ToTensor(),transforms.Normalize(MEAN,STD)])
te=datasets.CIFAR100(os.path.expanduser("~/cifar_data"),train=False,download=True,transform=tf)
dl=torch.utils.data.DataLoader(te,batch_size=256)
c=t=0
with torch.no_grad():
    for xb,yb in dl:
        c+=(m(xb).argmax(1)==yb).sum().item(); t+=yb.size(0)
        if t>=2000: break
print(f"=== pretrained float acc (first {t}) = {100.0*c/t:.2f}% ===")
