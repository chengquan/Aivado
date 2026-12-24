#!/usr/bin/env python3
# verify_int4_blob.py -- reconstruct Qwen weights FROM the packed INT4 blob (HW-faithful unpack) and
#   run the reference forward. Validates: blob offsets/naming, INT4 F2W unpack, FP16 bias/embed segs.
#   Whatever greedy sequence this prints IS the new on-board golden (INT4 lm_head classifier + FP16
#   embed lookup -- exactly what acc_qwen.c will compute). Prints it in acc_qwen/qwen_golden format.
import os, json, numpy as np
import int4_format as I4
from st_load import SafeTensors   # only for config
HERE = os.path.dirname(os.path.abspath(__file__))
BIN = os.path.join(HERE, "qwen_hw_int4.bin"); J = json.load(open(BIN.replace(".bin", "_layout.json")))
m, L = J["meta"], J["layout"]
NE, NL, NH, NKV, HD, FF, VOCAB = m["NE"], m["NL"], m["NH"], m["NKV"], m["HD"], m["FF"], m["VOCAB"]
NREP, EPS, THETA, SCALE, EOS, TOUT = m["NREP"], m["eps"], m["theta"], m["scale"], m["eos"], m["TOUT"]
blob = np.fromfile(BIN, np.uint8)
def seg(n): d = L[n]; return blob[d["off"]:d["off"]+d["len"]]
def f16(n): return seg(n).view(np.float16).astype(np.float32)
def ceil(a): return ((a+TOUT-1)//TOUT)*TOUT
def deq(name, chin, chout):        # INT4 inline blob seg -> Wdq (chin,chout) fp32, HW-faithful
    f2w = I4.unpack_int4_hw(seg(name), chin, chout).view(np.float16)
    cout_pad, chin_pad = ceil(chout), ceil(chin)
    return f2w.reshape(cout_pad//TOUT, chin_pad, TOUT).transpose(1,0,2).reshape(chin_pad,cout_pad)[:chin,:chout].astype(np.float32)

EMB = f16("embed").reshape(VOCAB, NE)                          # raw FP16 lookup table
inv_freq = 1.0/(THETA**(np.arange(0,HD,2,dtype=np.float64)/HD))
def rope(T):
    fr = np.outer(np.arange(T,dtype=np.float64), inv_freq); e = np.concatenate([fr,fr],-1)
    return np.cos(e).astype(np.float32), np.sin(e).astype(np.float32)
def rot_half(x): return np.concatenate([-x[...,HD//2:], x[...,:HD//2]], -1)
def rmsnorm(x,w): return (x/np.sqrt(np.mean(x.astype(np.float32)**2,-1,keepdims=True)+EPS))*w
def silu(x): return x/(1.0+np.exp(-x))
def softmax(x): x=x-x.max(-1,keepdims=True); e=np.exp(x); return e/e.sum(-1,keepdims=True)

# preload dequantized weights (once)
Wl = []
for i in range(NL):
    Wl.append(dict(
        ln1=f16(f"l{i}_ln1"), ln2=f16(f"l{i}_ln2"),
        q=deq(f"l{i}_q",NE,NE),   qb=f16(f"l{i}_q_b"),
        k=deq(f"l{i}_k",NE,NKV*HD), kb=f16(f"l{i}_k_b"),
        v=deq(f"l{i}_v",NE,NKV*HD), vb=f16(f"l{i}_v_b"),
        o=deq(f"l{i}_o",NE,NE),
        gate=deq(f"l{i}_gate",NE,FF), up=deq(f"l{i}_up",NE,FF), down=deq(f"l{i}_down",FF,NE)))
LNF = f16("lnf"); LMH = deq("lm_head", NE, VOCAB)

def forward(ids):
    T=len(ids); x=EMB[ids]; cos,sin=rope(T); cmask=np.triu(np.ones((T,T),np.float32),1)*-1e9
    for i in range(NL):
        w=Wl[i]; h=rmsnorm(x,w["ln1"])
        q=h@w["q"]+w["qb"]; k=h@w["k"]+w["kb"]; v=h@w["v"]+w["vb"]
        q=q.reshape(T,NH,HD); k=k.reshape(T,NKV,HD); v=v.reshape(T,NKV,HD)
        q=q*cos[:,None,:]+rot_half(q)*sin[:,None,:]; k=k*cos[:,None,:]+rot_half(k)*sin[:,None,:]
        k=np.repeat(k,NREP,1); v=np.repeat(v,NREP,1)
        qh,kh,vh=q.transpose(1,0,2),k.transpose(1,0,2),v.transpose(1,0,2)
        att=softmax(qh@kh.transpose(0,2,1)*SCALE+cmask)
        x=x+(att@vh).transpose(1,0,2).reshape(T,NE)@w["o"]
        h=rmsnorm(x,w["ln2"]); h=silu(h@w["gate"])*(h@w["up"]); x=x+h@w["down"]
    return rmsnorm(x,LNF)@LMH

RAW=[785,6722,315,9625,374]
FP16_GOLD=[12095,13,1084,374,279,7772,3283,304]
ids=list(RAW); gen=[]
for _ in range(8): gen.append(int(np.argmax(forward(ids)[-1]))); ids.append(gen[-1])
from qwen_bpe import QwenBPE
print(f"blob {BIN.split(os.sep)[-1]}: {blob.nbytes/1e6:.1f}MB int4={m['int4']} G={m['g']}")
print(f"INT4 greedy: {gen}")
print(f"  decoded:   {QwenBPE().decode(gen)!r}")
print(f"  first token 12095 (' Paris'): {'YES ✅' if gen[0]==12095 else 'NO ❌ '+str(gen[0])}")
print(f"  vs FP16 golden {FP16_GOLD}: match {sum(a==b for a,b in zip(gen,FP16_GOLD))}/8")
print(f"\n=== NEW INT4 GOLDEN (for board bit-exact compare) ===\n{gen}")
