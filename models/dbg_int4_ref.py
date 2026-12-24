#!/usr/bin/env python3
# dbg_int4_ref.py -- per-stage reference for the board -DDBG dump (INT4 blob, last prompt token t=4).
#   Mirrors acc_qwen.c dbg4 stages so we can see the FIRST divergence between board and numpy.
import os, json, numpy as np
import int4_format as I4
HERE=os.path.dirname(os.path.abspath(__file__))
BIN=os.path.join(HERE,"qwen_hw_int4.bin"); J=json.load(open(BIN.replace(".bin","_layout.json")))
m,L=J["meta"],J["layout"]
NE,NL,NH,NKV,HD,FF,VOCAB=m["NE"],m["NL"],m["NH"],m["NKV"],m["HD"],m["FF"],m["VOCAB"]
NREP,EPS,THETA,SCALE,TOUT=m["NREP"],m["eps"],m["theta"],m["scale"],m["TOUT"]
blob=np.fromfile(BIN,np.uint8)
def seg(n): d=L[n]; return blob[d["off"]:d["off"]+d["len"]]
def f16(n): return seg(n).view(np.float16).astype(np.float32)
def ceil(a): return ((a+TOUT-1)//TOUT)*TOUT
def deq(name,chin,chout):
    f2w=I4.unpack_int4_hw(seg(name),chin,chout).view(np.float16)
    cp,ip=ceil(chout),ceil(chin)
    return f2w.reshape(cp//TOUT,ip,TOUT).transpose(1,0,2).reshape(ip,cp)[:chin,:chout].astype(np.float32)
EMB=f16("embed").reshape(VOCAB,NE)
inv=1.0/(THETA**(np.arange(0,HD,2,dtype=np.float64)/HD))
def rope(T):
    fr=np.outer(np.arange(T,dtype=np.float64),inv); e=np.concatenate([fr,fr],-1); return np.cos(e).astype(np.float32),np.sin(e).astype(np.float32)
def rot(x): return np.concatenate([-x[...,HD//2:],x[...,:HD//2]],-1)
def rms(x,w): return (x/np.sqrt(np.mean(x.astype(np.float32)**2,-1,keepdims=True)+EPS))*w
def silu(x): return x/(1.0+np.exp(-x))
def smax(x): x=x-x.max(-1,keepdims=True); e=np.exp(x); return e/e.sum(-1,keepdims=True)
def p(tag,v): print(f"[R] {tag:20s} "+" ".join(f"{x:8.4f}" for x in v[:4]))

ids=[785,6722,315,9625,374]; T=len(ids); t=T-1
x=EMB[ids]; cos,sin=rope(T); cmask=np.triu(np.ones((T,T),np.float32),1)*-1e9
p("embed",x[t])
for i in range(NL):
    ln1=f16(f"l{i}_ln1"); ln2=f16(f"l{i}_ln2")
    q=deq(f"l{i}_q",NE,NE); k=deq(f"l{i}_k",NE,NKV*HD); v=deq(f"l{i}_v",NE,NKV*HD)
    o=deq(f"l{i}_o",NE,NE); g=deq(f"l{i}_gate",NE,FF); u=deq(f"l{i}_up",NE,FF); dn=deq(f"l{i}_down",FF,NE)
    qb=f16(f"l{i}_q_b"); kb=f16(f"l{i}_k_b"); vb=f16(f"l{i}_v_b")
    h=rms(x,ln1)
    if i==0: p("blk0 rmsnorm1",h[t])
    qq=h@q+qb; kk=h@k+kb; vv=h@v+vb
    qq=qq.reshape(T,NH,HD); kk=kk.reshape(T,NKV,HD); vv=vv.reshape(T,NKV,HD)
    qq=qq*cos[:,None,:]+rot(qq)*sin[:,None,:]; kk=kk*cos[:,None,:]+rot(kk)*sin[:,None,:]
    if i==0: p("blk0 q-postrope",qq[t,0])
    kk=np.repeat(kk,NREP,1); vv=np.repeat(vv,NREP,1)
    qh,kh,vh=qq.transpose(1,0,2),kk.transpose(1,0,2),vv.transpose(1,0,2)
    att=smax(qh@kh.transpose(0,2,1)*SCALE+cmask)
    ao=(att@vh).transpose(1,0,2).reshape(T,NE)
    if i==0: p("blk0 attn-out",ao[t])
    x=x+ao@o
    if i==0: p("blk0 aftresid",x[t])
    h=rms(x,ln2); s=silu(h@g)
    if i==0: p("blk0 silu",s[t])
    sw=s*(h@u)
    if i==0: p("blk0 swiglu",sw[t])
    x=x+sw@dn
    if i==0: p("blk0 OUT",x[t])
xf=rms(x,f16("lnf")); p("final-norm",xf[t])
lm=deq("lm_head",NE,VOCAB); logits=xf[t]@lm
print("[R] first token =",int(np.argmax(logits)),"(golden 12095)")
