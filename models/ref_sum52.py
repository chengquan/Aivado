#!/usr/bin/env python3
"""ref_sum52.py -- 用 Python 整数参考算出【每一层输出的全字节 sum32】,作为板上 -DDUMP_SUM 的判据。

为什么要有这个文件:「和历史板上 trace 逐层相同」是**自指的**判据,板上第一版就错的东西
永远查不出来。例:最后一层读进输入缓冲的边界行、丢掉真实最后一行,对历史 trace 52 层全过,
只有拿独立的 Python 参考对拍才现形(L51 的错误值能被"插一行零、丢末行"在 Python 里精确复刻)。

字节序必须和固件里的 DUMP_SUM 完全一致:通道组 -> 真实输出行 -> (列, 组内通道),
s32 = s32*31 + byte。通道补齐到 32 的倍数,补出来的通道按 0 计(板上打包器把权重/参数补零,
算出来也是 0 —— 若某层对不上,先怀疑这个假设)。

用法(WSL,需要 torch):python3 models/ref_sum52.py [图序号=0]
"""
import os, sys, json
import numpy as np

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import mobilenetv2_ref as R

TOUT = 32

def sum32(o):
    """复刻固件 DUMP_SUM 的字节序与哈希。o: [C,H,W] int"""
    C, H, W = o.shape
    CP = (C + TOUT - 1) // TOUT * TOUT
    p = np.zeros((CP, H, W), np.int64); p[:C] = o
    b = p.reshape(CP // TOUT, TOUT, H, W).transpose(0, 2, 3, 1).reshape(-1).astype(np.uint8)
    s = 0
    for v in b.tolist(): s = (s * 31 + v) & 0xFFFFFFFF
    return s

def main():
    import torch, torchvision
    from torchvision import transforms
    which = int(sys.argv[1]) if len(sys.argv) > 1 else 0
    Z = np.load(R.NPZ, allow_pickle=True); meta = json.loads(str(Z["meta"]))
    tf = transforms.Compose([transforms.Resize(256), transforms.CenterCrop(224),
                             transforms.ToTensor(),
                             transforms.Normalize([0.485, 0.456, 0.406], [0.229, 0.224, 0.225])])
    ds = torchvision.datasets.ImageFolder(os.path.join(HERE, "imagenette2-320", "val"), tf)
    g = torch.Generator().manual_seed(1)            # 与 pack_mobilenetv2_x0.py 同一个取图顺序
    idx = torch.randperm(len(ds), generator=g)[:4]
    x, _ = ds[int(idx[which])]
    dump = []
    logits = R.forward(x.numpy(), Z, meta, dump=dump)
    for i, (name, o) in enumerate(dump):
        print("L%d sum=0x%08x" % (i, sum32(o)))
    print("PRED pred=%d logit=%d" % (int(logits.argmax()), int(logits.max())))

if __name__ == "__main__":
    main()
