"""ISA-28 取指字对相邻双错(MBU)的表现。
取指字是【一个】56 数据位的 SECDED 码字 —— 一次 MBU 打中物理相邻两位,
两位都落在同一个码字里 -> 必然是双错 -> 只能 fatal + 重灌,不能纠。
问:现有物理映射下,双错是否 100% 被【检出】(不出静默错误)?
"""
import sys, random
import os
#   ★按本文件位置找 isa28,不写死某台机器上的绝对路径。
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from isa28 import secded_encode, secded_decode
random.seed(5)
N=20000
sil=det=corr=0
for t in range(N):
    a=random.getrandbits(28); b=random.getrandbits(28)
    p0,p1=secded_encode(a,b)
    phys=p0|(p1<<32)
    j=random.randrange(63)
    bad=phys ^ (0b11 << j)
    q0,q1=bad & 0xffffffff, bad>>32
    ra,rb,st=secded_decode(q0,q1)
    if st=="uncorrectable": det+=1
    elif (ra,rb)==(a,b):    corr+=1
    else:                   sil+=1
print(f"ISA-28 取指字 相邻双错 {N} 例:")
print(f"  检出(fatal→重灌) {det} ({det/N*100:.1f}%)")
print(f"  纠正             {corr}")
print(f"  ★静默错误        {sil} ({sil/N*100:.2f}%)")
