#!/usr/bin/env python3
# bias_stats.py -- 看一个 .npz 里所有 B_* bias 张量的统计:
#   逐张量 min/max/mean|b|/非零个数,以及全体的 mean|b| / 非零占比 / |b|>=4 占比。
#   用法: python3 models/bias_stats.py <某个.npz>
#
# 用途:看 bias 的量级,用于判断要不要留 bias / 能不能用 2 的幂移位代替(ResNet-20 per-channel requant)。
#   独立的【看数】脚本,没有任何代码引用它;回答「bias 到底有多大、有多少是零」时直接跑。
#   相关产出脚本:train_resnet20_bias.py / pack_resnet20_bias.py / synth_resnet20_bias.py
import numpy as np, sys
d=np.load(sys.argv[1])
bk=[k for k in d.files if k.startswith("B_")]
print(f"{len(bk)} bias tensors:")
allabs=[]
for k in sorted(bk):
    v=d[k].astype(np.int64); allabs.append(np.abs(v))
    print(f"  {k:12s} n={v.size:3d} min={v.min():4d} max={v.max():4d} mean|b|={np.abs(v).mean():.1f} nonzero={int((v!=0).sum())}/{v.size}")
a=np.concatenate([x.ravel() for x in allabs])
print(f"ALL biases: mean|b|={a.mean():.2f}  frac nonzero={100*np.mean(a!=0):.0f}%  frac|b|>=4={100*np.mean(a>=4):.0f}%")
