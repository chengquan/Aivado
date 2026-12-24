#!/usr/bin/env python3
"""merge_ts_hex.py —— 把 ELF(程序)+ input.bin + weights.bin 合并成一个 word-addressed hex,
   tb 一个 +IMAGE 就把 程序@0x80000000 + 输入@A_ACT0 + 权重@WT_BLOB_BASE 全灌进 DRAM。

   用法: merge_ts_hex.py <prog.elf> <out.hex>
     (input.bin/weights.bin 路径固定在 scratchpad;地址与 acc_tinystories.c 一致)
"""
import sys, os, struct
HERE = os.path.dirname(os.path.abspath(__file__))
SP = os.environ.get("TS_SCRATCH", os.path.join(HERE, "build_ts"))   # same default as pack_ts_blob.py
BASE      = 0x80000000
A_ACT0    = 0x80100000   # ts_input.bin
WT_BLOB   = 0x82000000   # ts_weights.bin
GOLD_ADDR = 0x83000000   # ts_golden.bin(tb 可读来比对,可选)

def elf_segments(path):
    with open(path,"rb") as f: data=f.read()
    assert data[:4]==b"\x7fELF"
    is64=data[4]==2; import struct as S
    if is64:
        e_phoff=S.unpack_from("<Q",data,0x20)[0]; e_phentsize=S.unpack_from("<H",data,0x36)[0]; e_phnum=S.unpack_from("<H",data,0x38)[0]
    else:
        e_phoff=S.unpack_from("<I",data,0x1c)[0]; e_phentsize=S.unpack_from("<H",data,0x2a)[0]; e_phnum=S.unpack_from("<H",data,0x2c)[0]
    segs=[]
    for i in range(e_phnum):
        off=e_phoff+i*e_phentsize
        if is64:
            p_type=S.unpack_from("<I",data,off)[0]; p_offset=S.unpack_from("<Q",data,off+8)[0]
            p_paddr=S.unpack_from("<Q",data,off+0x18)[0]; p_filesz=S.unpack_from("<Q",data,off+0x20)[0]
        else:
            p_type=S.unpack_from("<I",data,off)[0]; p_offset=S.unpack_from("<I",data,off+4)[0]
            p_paddr=S.unpack_from("<I",data,off+0x0c)[0]; p_filesz=S.unpack_from("<I",data,off+0x10)[0]
        if p_type==1 and p_filesz>0:
            segs.append((p_paddr, data[p_offset:p_offset+p_filesz]))
    return segs

def add_blob(words, paddr, blob):
    for i,b in enumerate(blob):
        addr=paddr+i
        if addr<BASE: continue
        widx=(addr-BASE)>>2; lane=(addr-BASE)&3
        words[widx]=(words.get(widx,0)|(b<<(lane*8)))&0xFFFFFFFF

def main():
    elf,out=sys.argv[1],sys.argv[2]
    words={}
    for paddr,blob in elf_segments(elf): add_blob(words,paddr,blob)
    for name,addr in [("ts_input.bin",A_ACT0),("ts_weights.bin",WT_BLOB),("ts_golden.bin",GOLD_ADDR),
                      ("ts_ids32.bin",0x81700000)]:
        p=os.path.join(SP,name)
        if os.path.exists(p):
            with open(p,"rb") as f: add_blob(words,addr,f.read())
    lo=min(words); hi=max(words)
    with open(out,"w") as f:
        f.write(f"// merged: prog+input+weights, base=0x{BASE:08x}, words {lo}..{hi}\n")
        run=False
        for w in range(lo,hi+1):
            if w in words:
                if not run: f.write(f"@{w:x}\n"); run=True
                f.write(f"{words[w]:08x}\n")
            else: run=False
    print(f"✅ {out}  ({(hi-lo)*4/1e6:.1f}MB span, {len(words)} words)")

if __name__=="__main__": main()
