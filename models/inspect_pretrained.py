#!/usr/bin/env python3
# inspect_pretrained.py -- try to load a pretrained CIFAR-100 ResNet and print its structure,
#   so we can match it in the hardware (bias-free, power-of-2 shift) format for QAT fine-tuning.
import torch
try:
    m = torch.hub.load("chenyaofo/pytorch-cifar-models", "cifar100_resnet20", pretrained=True, trust_repo=True)
except Exception as e:
    print("HUB LOAD FAILED:", repr(e)); raise SystemExit(1)
m.eval()
print("=== modules ===")
for name, mod in m.named_modules():
    if isinstance(mod, (torch.nn.Conv2d, torch.nn.BatchNorm2d, torch.nn.Linear)):
        if isinstance(mod, torch.nn.Conv2d):
            print(f"{name:40s} Conv2d in={mod.in_channels} out={mod.out_channels} k={mod.kernel_size} s={mod.stride} p={mod.padding} bias={mod.bias is not None}")
        elif isinstance(mod, torch.nn.Linear):
            print(f"{name:40s} Linear in={mod.in_features} out={mod.out_features}")
        else:
            print(f"{name:40s} BN {mod.num_features}")
# quick float accuracy sanity on a few CIFAR-100 test images
import numpy as np
from torchvision import datasets, transforms
MEAN=(0.5071,0.4865,0.4409); STD=(0.2673,0.2564,0.2762)
tf=transforms.Compose([transforms.ToTensor(),transforms.Normalize(MEAN,STD)])
import os
te=datasets.CIFAR100(os.path.expanduser("~/cifar_data"),train=False,download=True,transform=tf)
dl=torch.utils.data.DataLoader(te,batch_size=256)
c=t=0
with torch.no_grad():
    for xb,yb in dl:
        c+=(m(xb).argmax(1)==yb).sum().item(); t+=yb.size(0)
        if t>=2000: break
print(f"=== pretrained float acc (first {t}) = {100.0*c/t:.2f}% ===")
