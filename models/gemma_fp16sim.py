#!/usr/bin/env python3
# gemma_fp16sim.py -- FAITHFUL fp16 emulation of the acc_gemma.c board dataflow (reads the packed blob,
#   fp16 weights, rounds every activation to fp16, and models the reduction-split fp16 accumulation for
#   matmuls with cin>RED_MAX exactly as mvm_f2w does).  Purpose: decide whether the board's greedy
#   divergence from the fp32 HF golden is a BUG or just fp16<->fp32 precision -- if the board matches
#   THIS, there is no bug and the golden-gap is the fp16 limit.
import os, json, sys
import numpy as np
HERE = os.path.dirname(os.path.abspath(__file__))
LO = json.load(open(os.path.join(HERE, "gemma_hw_layout.json")))
BLOB = np.fromfile(os.path.join(HERE, "gemma_hw.bin"), dtype=np.uint8)
D, QD, KVD, HD = LO["D"], LO["QD"], LO["KVD"], LO["HD"]
L, HQ, HKV, NREP = LO["L"], LO["HQ"], LO["HKV"], LO["NREP"]
FFN, VOCAB, TOUT = LO["FFN"], LO["VOCAB"], LO["TOUT"]
EPS, SCALE = LO["eps"], LO["scale"]
THETA_G, THETA_L, SW, SLD = LO["theta_g"], LO["theta_l"], LO["sw"], LO["sliding"]
OFF = LO["off"]
RED = 512                                                   # RED_MAX in acc_gemma.c

def h16(x): return np.asarray(x, np.float32).astype(np.float16).astype(np.float32)   # round to fp16
def seg_u16(name, n):
    o = OFF[name]; return BLOB[o:o+n*2].view(np.uint16).view(np.float16).astype(np.float32)
def unpack_f2w(name, chin, chout):
    chin_p = ((chin+TOUT-1)//TOUT)*TOUT; chout_p = ((chout+TOUT-1)//TOUT)*TOUT
    raw = seg_u16(name, chin_p*chout_p).reshape(chout_p//TOUT, chin_p, TOUT)
    return raw.transpose(1, 0, 2).reshape(chin_p, chout_p)[:chin, :chout]
def proj(name, out_dim, in_dim): return unpack_f2w(name, in_dim, out_dim).T.copy()   # (out,in)
def gamma(name, C): return seg_u16(name, C)
LM = unpack_f2w("lm_head", D, VOCAB)                        # (D,VOCAB); embed = LM.T
EMB = LM.T
GLUT = seg_u16("gelu_lut", 65536)                          # the actual baked tanh-GELU table

def mvm(x, W):                                              # x[T,cin]@W[cin,cout], fp16 chunked accum (== mvm_f2w)
    cin = x.shape[1]; acc = None
    for c0 in range(0, cin, RED):
        part = h16(x[:, c0:c0+RED].astype(np.float32) @ W[c0:c0+RED, :].astype(np.float32))   # chunk dot -> fp16
        acc = part if acc is None else h16(acc + part)     # fp16 elem-add across chunks
    return acc
def gelu_lut(x):                                           # exactly what cpu_gelu does: fp16 index -> table
    return GLUT[x.astype(np.float16).view(np.uint16)].astype(np.float32)
def rope_tab(nc, ns, T):
    cos = seg_u16(nc, LO["MAXTOK"]*HD).reshape(LO["MAXTOK"], HD)[:T]
    sin = seg_u16(ns, LO["MAXTOK"]*HD).reshape(LO["MAXTOK"], HD)[:T]
    return cos, sin
def rot_half(x): return np.concatenate([-x[..., HD//2:], x[..., :HD//2]], axis=-1)
def apply_rope(x, cs, sn): return h16(h16(x*cs[:, None, :]) + h16(rot_half(x)*sn[:, None, :]))   # 3 elem ops
def rmsnorm(x, g):
    v = np.mean(x.astype(np.float32)**2, axis=-1, keepdims=True)                     # HW: FP20 var (~fp32 here)
    return h16((x/np.sqrt(v+EPS))*g)
def softmax(x):
    x = x-x.max(-1, keepdims=True); e = np.exp(x); return h16(e/e.sum(-1, keepdims=True))

def forward(ids):
    T = len(ids)
    x = h16(EMB[ids]*np.float32(D**0.5))
    cg, sg = rope_tab("rope_cos_g", "rope_sin_g", T); cl, sl = rope_tab("rope_cos_l", "rope_sin_l", T)
    ii = np.arange(T); causal = np.triu(np.ones((T, T), np.float32), 1)*-1e9
    sliding = causal + (ii[None, :] <= (ii[:, None]-SW)).astype(np.float32)*-1e9
    for l in range(L):
        cs, sn = (cl, sl) if SLD[l] else (cg, sg); mask = sliding if SLD[l] else causal
        res = x
        h = rmsnorm(x, gamma(f"l{l}_ln_in", D))
        q = mvm(h, proj(f"l{l}_q", QD, D).T).reshape(T, HQ, HD)
        k = mvm(h, proj(f"l{l}_k", KVD, D).T).reshape(T, HKV, HD)
        v = mvm(h, proj(f"l{l}_v", KVD, D).T).reshape(T, HKV, HD)
        q = rmsnorm(q, gamma(f"l{l}_qn", HD)); k = rmsnorm(k, gamma(f"l{l}_kn", HD))
        q = apply_rope(q, cs, sn); k = h16(apply_rope(k, cs, sn)*SCALE)              # scale2^-4 folded into K
        k = np.repeat(k, NREP, axis=1); v = np.repeat(v, NREP, axis=1)
        qh, kh, vh = q.transpose(1,0,2), k.transpose(1,0,2), v.transpose(1,0,2)
        att = softmax(h16(qh @ kh.transpose(0,2,1)) + mask)
        o = h16(att @ vh).transpose(1,0,2).reshape(T, QD)
        o = mvm(o, proj(f"l{l}_o", D, QD).T)
        x = h16(res + rmsnorm(o, gamma(f"l{l}_ln_pa", D)))
        res = x
        h = rmsnorm(x, gamma(f"l{l}_ln_pf", D))
        g = h16(gelu_lut(mvm(h, proj(f"l{l}_gate", FFN, D).T)) * mvm(h, proj(f"l{l}_up", FFN, D).T))
        h = mvm(g, proj(f"l{l}_down", D, FFN).T)
        x = h16(res + rmsnorm(h, gamma(f"l{l}_ln_po", D)))
    x = rmsnorm(x, gamma("lnf", D))
    return mvm(x, LM)

if __name__ == "__main__":
    BOARD = {
        "France": [9079, 236764, 532, 625, 563, 506, 1346, 13896],
        "Once":   [993, 691, 496, 3953, 7489, 60708, 236761, 2625],
        "Count":  [236743, 236825, 236743, 236832, 236743, 236828, 236743, 236819],
    }
    PROMPT = {"France":[2,818,5279,529,7001,563], "Once":[2,14946,3324,496,990,236764],
              "Count":[2,236770,236743,236778,236743,236800,236743,236812,236743,236810]}
    gold = json.load(open(os.path.join(HERE, "gemma_golden.json")))
    for name in ["France", "Once", "Count"]:
        ids = list(PROMPT[name]); gen = []
        for _ in range(len(BOARD[name])):
            gen.append(int(np.argmax(forward(ids)[-1]))); ids.append(gen[-1])
        gseq = [g for p,g in gold.items() if PROMPT[name][1:]==json.loads(json.dumps(gold[p]["input_ids"]))[1:len(PROMPT[name])]]
        print(f"## {name}")
        print(f"  fp16sim = {gen}")
        print(f"  board   = {BOARD[name]}   {'== MATCH' if gen==BOARD[name] else '!! DIFFER'}")
