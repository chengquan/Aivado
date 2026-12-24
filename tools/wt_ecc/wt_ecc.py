#!/usr/bin/env python3
"""权重内嵌 SECDED —— 把校验位塞进 INT8 权重的空闲高位。

原理:量化后的权重实际只用低 N 位(实测 ResNet-20 卷积层 N=5),
高位是符号扩展的冗余。把 8 个权重打包成 64 bit 字时,腾出的位放 SECDED,
存储与 DMA 带宽零增加,硬件只需解码器。
"""
import numpy as np

# ---- 布局:8 个权重 × B 位有效 + 校验位,合计 64 bit ----
def layout(B):
    """B = 每个权重保留的位数。返回 (数据位数, 校验位数)"""
    d = 8 * B
    r = 1
    while (1 << r) < d + r + 1:
        r += 1
    return d, r + 1          # +1 = 总奇偶(DED)

def _data_positions(d, r):
    """数据位在汉明码字里的位置(1-based),跳过 2 的幂次(留给校验位)"""
    pos = []
    p = 1
    while len(pos) < d:
        if p & (p - 1):          # 不是 2 的幂
            pos.append(p)
        p += 1
    return pos

def hamming_bits(data, r):
    """校验位 j = 覆盖 位置编号第 j 位为 1 的所有数据位"""
    pos = _data_positions(len(data), r)
    s = [0] * r
    for b, p in zip(data, pos):
        for j in range(r):
            if (p >> j) & 1:
                s[j] ^= b
    return s

def _syndrome_to_index(syn, d, r):
    """syndrome 值 -> 数据位下标;若指向校验位则返回 None"""
    if syn & (syn - 1) == 0:     # 2 的幂 -> 校验位自身出错
        return None
    pos = _data_positions(d, r)
    return pos.index(syn) if syn in pos else None

def encode(ws, B):
    """ws: 8 个 int 权重 -> 64bit 整数"""
    d, nchk = layout(B)
    bits = []
    for w in ws:
        v = w & ((1 << B) - 1)          # 补码低 B 位
        bits += [(v >> k) & 1 for k in range(B)]
    r = nchk - 1
    chk = hamming_bits(bits, r)
    p = 0
    for b in bits: p ^= b
    for c in chk:  p ^= c
    word = 0
    for i, b in enumerate(bits): word |= b << i
    for j, c in enumerate(chk):  word |= c << (d + j)
    word |= p << (d + r)
    return word

def decode(word, B):
    """返回 (权重列表, 状态)  状态: ok / corrected / detected"""
    d, nchk = layout(B); r = nchk - 1
    bits = [(word >> i) & 1 for i in range(d)]
    chk  = [(word >> (d + j)) & 1 for j in range(r)]
    p_rx = (word >> (d + r)) & 1
    syn = 0
    calc = hamming_bits(bits, r)
    for j in range(r):
        if calc[j] ^ chk[j]: syn |= 1 << j
    p_calc = 0
    for b in bits: p_calc ^= b
    for c in chk:  p_calc ^= c
    pd = (p_calc != p_rx)
    st = "ok"
    if syn != 0 and pd:
        idx = _syndrome_to_index(syn, d, r)
        if idx is not None:
            bits[idx] ^= 1
        st = "corrected"
    elif syn != 0 and not pd:
        st = "detected"          # 双错
    elif syn == 0 and pd:
        st = "corrected"         # 奇偶位自身错
    ws = []
    for i in range(8):
        v = 0
        for k in range(B): v |= bits[i * B + k] << k
        if v >> (B - 1): v -= (1 << B)      # 符号扩展
        ws.append(v)
    return ws, st

if __name__ == "__main__":
    for B in (5, 6, 7):
        d, n = layout(B)
        print(f"B={B}: 数据 {d} bit + 校验 {n} bit = {d+n} bit "
              f"({'✓ 装得下 64' if d+n <= 64 else '✗ 超了'})，权重范围 "
              f"[{-(1<<(B-1))}, {(1<<(B-1))-1}]")
