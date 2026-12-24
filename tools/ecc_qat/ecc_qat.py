#!/usr/bin/env python3
"""ECC-aware training —— 把内嵌 ECC 作为训练约束,让网络学会带着校验位工作。

与"事后腾位"的区别:
  INT8 量化权重高位是符号扩展,天然空闲 → 事后写入校验位,零精度损失。
  FP16 每一位都编码数值,没有空闲 → 只能占用低位尾数,再让训练迭代适应。
  网络最终收敛到"低位恰好是自身校验位"的那个解。

前向:W_eff = Π(W)      —— 低位被改写成校验位
反向:直通(STE),梯度照常更新 W,下一轮重新投影。
      Π 是非连续的(校验位是离散函数),故不能直接求导。
"""
import torch, numpy as np, sys, os
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from fp16_ecc_fast import project as _project_np

class ECCProject(torch.autograd.Function):
    """带 straight-through 梯度的 ECC 投影"""
    @staticmethod
    def forward(ctx, w, n, k):
        arr = w.detach().cpu().numpy().astype(np.float16)
        out = _project_np(arr, n=n, k=k)
        return torch.from_numpy(out.astype(np.float32)).to(w.device).view_as(w)

    @staticmethod
    def backward(ctx, g):
        return g, None, None      # STE:梯度原样穿过

def ecc_project(w, n=16, k=2):
    return ECCProject.apply(w, n, k)

class ECCLinear(torch.nn.Linear):
    """前向用投影后的权重,反向更新原始权重"""
    def __init__(self, *a, ecc_n=16, ecc_k=2, **kw):
        super().__init__(*a, **kw)
        self.ecc_n, self.ecc_k = ecc_n, ecc_k
    def forward(self, x):
        return torch.nn.functional.linear(x, ecc_project(self.weight, self.ecc_n, self.ecc_k), self.bias)

def convert(model, n=16, k=2, skip=()):
    """把模型里的 nn.Linear 换成 ECCLinear(就地)"""
    cnt = 0
    for name, mod in model.named_children():
        if name in skip: continue
        if isinstance(mod, torch.nn.Linear) and not isinstance(mod, ECCLinear):
            new = ECCLinear(mod.in_features, mod.out_features,
                            bias=mod.bias is not None, ecc_n=n, ecc_k=k)
            new.weight.data.copy_(mod.weight.data)
            if mod.bias is not None: new.bias.data.copy_(mod.bias.data)
            setattr(model, name, new); cnt += 1
        else:
            cnt += convert(mod, n, k, skip)
    return cnt
