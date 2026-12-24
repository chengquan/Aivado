#!/usr/bin/env python3
"""可开关的权重打包:RAD_OFF = 原始 INT8 直存;RAD_ON = 内嵌 SECDED。"""
import numpy as np, sys
from wt_ecc import encode, decode, layout
import os
#   ★仓库根从本文件位置推出来 —— 写死绝对路径(某台机器的家目录 + 仓库名)的话,
#     换一台机器或换个仓库名就跑不了。
_ROOT = os.path.abspath(os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", ".."))

def pack_plain(ws):                       # 8×INT8 -> 64bit,无保护
    w=0
    for i,v in enumerate(ws): w |= (int(v)&0xFF) << (i*8)
    return w

def unpack_plain(word):
    out=[]
    for i in range(8):
        v=(word>>(i*8))&0xFF
        out.append(v-256 if v>127 else v)
    return out

def pack_tensor(arr, rad_on, B=5):
    """返回 64bit 字的列表"""
    flat=arr.astype(np.int32).ravel()
    pad=(-len(flat))%8
    flat=np.concatenate([flat,np.zeros(pad,dtype=np.int32)])
    words=[]
    for i in range(0,len(flat),8):
        g=[int(x) for x in flat[i:i+8]]
        words.append(encode(g,B) if rad_on else pack_plain(g))
    return words,len(flat)-pad

def unpack_tensor(words,n,rad_on,B=5):
    out=[];stats={"ok":0,"corrected":0,"detected":0}
    for w in words:
        if rad_on:
            g,st=decode(w,B); stats[st]+=1
        else:
            g=unpack_plain(w); stats["ok"]+=1
        out+=g
    return np.array(out[:n],dtype=np.int32),stats

if __name__=="__main__":
    d=np.load(os.path.join(_ROOT, "models", "resnet20_int8.npz"))
    convs=[k for k in d.keys() if k.startswith('W_')]
    print("卷积权重 round-trip(两种模式都必须位精确):\n")
    for mode in (False,True):
        bad=0;tot=0
        for k in convs:
            a=d[k].astype(np.int32)
            w,n=pack_tensor(a,mode); back,st=unpack_tensor(w,n,mode)
            tot+=a.size
            bad+=int((back!=a.ravel()).sum())
        print(f"  RAD_{'ON ' if mode else 'OFF'}: 不一致 {bad}/{tot} 个权重"
              f"  {'✓ 位精确' if bad==0 else '✗'}")
