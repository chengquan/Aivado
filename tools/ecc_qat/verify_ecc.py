# verify_ecc.py -- FP16 内嵌 ECC 的编解码往返 + 注错验证。
#   结论见 docs/FP16权重内嵌ECC-抗SEU.md。
import numpy as np, sys; sys.path.insert(0,'.')
from fp16_ecc_fast import _plan
import random
random.seed(3)

def decode(group_u16, n, k):
    """返回 (纠正后的组, 状态)"""
    dat_w, d, r, H = _plan(n, k)
    hi = (group_u16 >> k).astype(np.uint16)
    bits = ((hi[:,None] >> np.arange(dat_w)[None,:]) & 1).astype(np.uint8).reshape(d)
    chk_rx = np.zeros(r, np.uint8); par_rx = 0
    for idx in range(r+1):
        wi, bi = idx//k, idx%k
        v = (int(group_u16[wi]) >> bi) & 1
        if idx < r: chk_rx[idx] = v
        else:       par_rx = v
    chk_calc = (H @ bits) & 1
    syn = int(((chk_calc ^ chk_rx) * (1 << np.arange(r))).sum())
    par_calc = (int(bits.sum()) + int(chk_calc.sum())) & 1
    pd = (par_calc != par_rx)
    if syn == 0 and not pd: return group_u16, "ok"
    if syn != 0 and pd:
        from fp16_ecc_fast import _data_positions
        pos = list(_data_positions(d, r))
        if syn in pos:
            i = pos.index(syn); bits[i] ^= 1
            fixed = group_u16.copy()
            wi, bi = i//dat_w, i%dat_w
            fixed[wi] ^= np.uint16(1 << (bi+k))
            return fixed, "corrected"
        return group_u16, "corrected"     # 校验位自身错,数据无恙
    return group_u16, "detected"

n, k = 16, 2
dat_w, d, r, H = _plan(n, k)
np.random.seed(1)
from fp16_ecc_fast import project
ok=corr=det=sil=0
for t in range(3000):
    W = (np.random.randn(n)*0.1).astype(np.float16)
    g = project(W, n, k).view(np.uint16).copy()
    bad = g.copy()
    # 只翻数据位(高 dat_w 位),那才是要保护的
    wi = np.random.randint(n); bi = np.random.randint(k, 16)
    bad[wi] ^= np.uint16(1 << bi)
    fixed, st = decode(bad, n, k)
    if st=="corrected":
        corr += 1
        if not np.array_equal(fixed, g): sil += 1
    elif st=="detected": det += 1
    else: ok += 1
print(f"单错 3000 例: 纠正 {corr}  检出 {det}  未察觉 {ok}  ★纠错后仍不符 {sil}")
