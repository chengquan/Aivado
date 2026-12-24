"""复核"写回擦洗把双错减少 93.4%"这个说法 —— 它和那批有 bug 的脚本同期,必须重验。

模型:权重在轨长期驻留 SRAM,单粒子事件按泊松过程持续打。
  不擦洗:错误累积,第二次打中同一码字 -> 双错(不可纠)
  擦洗  :每次读到单错就纠正后写回 -> 该码字回到零错状态
判据只看【数据位】。
"""
import numpy as np
np.random.seed(2024)
NCW   = 20000      # 码字数
BITS  = 224        # 每码字受保护的数据位
EVENTS= 400000     # 总翻转事件数
READ_P= 0.30       # 每个事件间隔里,一个码字被读到的概率(擦洗机会)

def run(scrub):
    err = np.zeros(NCW, np.int8)     # 每个码字当前累积的错误位数
    fatal = 0
    for e in range(EVENTS):
        c = np.random.randint(NCW)
        err[c] += 1
        if err[c] >= 2:
            fatal += 1               # 双错:检出但不可纠
            err[c] = 0               # 记一次后当作被重载修复
        if scrub:
            # 一批码字被读到:单错的被纠正并写回 -> 清零
            hit = np.random.rand(NCW) < READ_P
            single = hit & (err == 1)
            err[single] = 0
    return fatal

f0 = run(False); f1 = run(True)
print(f"不擦洗: 双错(不可纠) {f0}")
print(f"写回擦洗: 双错(不可纠) {f1}")
print(f"减少 {(f0-f1)/f0*100:.1f}%")
