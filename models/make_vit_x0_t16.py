# vit_small x0: Tout8 feat layout -> Tout16(deitgelu/from-src bit 用)。已对 deit _t16 逐字节验证。
# 用法: python make_vit_x0_t16.py vit_small_patch16_224_x0.bin vit_small_x0_t16.bin
import sys
T,C=197,384
def dearr(b,TOUT,PIX):
    v=[[0]*C for _ in range(T)]
    for c in range(C):
        base=(c//TOUT)*T*PIX+(c%TOUT)*2
        for t in range(T): off=base+t*PIX; v[t][c]=b[off]|(b[off+1]<<8)
    return v
def arr(v,TOUT,PIX):
    buf=bytearray(((C+TOUT-1)//TOUT)*T*PIX)
    for c in range(C):
        base=(c//TOUT)*T*PIX+(c%TOUT)*2
        for t in range(T): off=base+t*PIX; buf[off]=v[t][c]&0xff; buf[off+1]=(v[t][c]>>8)&0xff
    return bytes(buf)
inp,outp=sys.argv[1],sys.argv[2]
open(outp,'wb').write(arr(dearr(open(inp,'rb').read(),8,16),16,32))
print(f"wrote {outp}")
