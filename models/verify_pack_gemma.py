#!/usr/bin/env python3
# verify_pack_gemma.py -- read the PACKED blob (gemma_hw.bin) back, reconstruct every weight exactly as
#   acc_gemma.c will (F2W inverse-reshape, embed from tied lm_head F2W, (1+w) gammas stored as-is, dual
#   RoPE tables, query scale 2^-4, embed x sqrt(D)) and run the full forward -- must still reproduce the
#   HF golden.  This validates the PACKER + LAYOUT off-board so the board bring-up only has to debug the
#   HW data-movement, not the math/packing.
import os, json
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

def seg_u16(name, n):                                       # read n FP16 values at segment `name`
    o = OFF[name]; return BLOB[o:o+n*2].view(np.uint16).view(np.float16).astype(np.float32)
def unpack_f2w(name, chin, chout):                          # inverse of reshape_f2w -> (chin,chout)
    chin_p = ((chin+TOUT-1)//TOUT)*TOUT; chout_p = ((chout+TOUT-1)//TOUT)*TOUT
    raw = seg_u16(name, chin_p*chout_p).reshape(chout_p//TOUT, chin_p, TOUT)
    W = raw.transpose(1, 0, 2).reshape(chin_p, chout_p)
    return W[:chin, :chout]
def proj(name, out_dim, in_dim):                            # Linear y=x@W.T ; stored (in,out) -> return (out,in)
    return unpack_f2w(name, in_dim, out_dim).T.copy()
def gamma(name, C): return seg_u16(name, C)                 # stored already as (1+w)

# tied lm_head F2W (in=D, out=VOCAB); embed[tok] = column tok = W_lmT[:,tok]
LM = unpack_f2w("lm_head", D, VOCAB)                         # (D, VOCAB); logits = x @ LM ; embed = LM.T
EMB = LM.T                                                  # [VOCAB, D]

def rope_from_tab(name_c, name_s, T):
    cos = seg_u16(name_c, LO["MAXTOK"]*HD).reshape(LO["MAXTOK"], HD)[:T]
    sin = seg_u16(name_s, LO["MAXTOK"]*HD).reshape(LO["MAXTOK"], HD)[:T]
    return cos, sin
def rot_half(x): return np.concatenate([-x[..., HD//2:], x[..., :HD//2]], axis=-1)
def apply_rope(x, cs, sn): return x*cs[:, None, :] + rot_half(x)*sn[:, None, :]
def rmsnorm(x, g):
    v = np.mean(x.astype(np.float32)**2, axis=-1, keepdims=True)
    return (x/np.sqrt(v+EPS))*g                              # g already (1+w)
def gelu_tanh(x): return 0.5*x*(1.0+np.tanh(0.7978845608028654*(x+0.044715*x**3)))
def gelu_hwpoly(x):                                         # s_GELU.v 2nd-order poly (== acc_deit cpu_gelu)
    x = x.astype(np.float32); z = x*0.70710678
    az = np.minimum(np.abs(z), 1.769); sgn = np.sign(z); sgn[sgn == 0] = 1.0
    u = az-1.769; Lc = sgn*(-0.2888*u*u+1.0); return x*0.5*(1.0+Lc)
_LIDX = np.arange(65536, dtype=np.uint16)
_GLUT = gelu_tanh(_LIDX.view(np.float16).astype(np.float32)).astype(np.float16)   # fp16->fp16 tanh-GELU table
def gelu_lut(x):                                            # faithful to firmware: round input to fp16, table lookup
    return _GLUT[x.astype(np.float16).view(np.uint16)].astype(np.float32)
_MODE = os.environ.get("GEMMA_GELU", "tanh")
GELU = {"tanh": gelu_tanh, "hwpoly": gelu_hwpoly, "lut": gelu_lut}[_MODE]
def softmax(x):
    x = x-x.max(-1, keepdims=True); e = np.exp(x); return e/e.sum(-1, keepdims=True)

def forward(ids):
    T = len(ids)
    x = EMB[ids] * (D**0.5)
    cg, sg = rope_from_tab("rope_cos_g", "rope_sin_g", T)
    cl, sl = rope_from_tab("rope_cos_l", "rope_sin_l", T)
    ii = np.arange(T)
    causal = np.triu(np.ones((T, T), np.float32), 1)*-1e9
    sliding = causal + (ii[None, :] <= (ii[:, None]-SW)).astype(np.float32)*-1e9
    for l in range(L):
        sld = SLD[l]
        cs, sn = (cl, sl) if sld else (cg, sg)
        mask = sliding if sld else causal
        res = x
        h = rmsnorm(x, gamma(f"l{l}_ln_in", D))
        q = (h @ proj(f"l{l}_q", QD, D).T).reshape(T, HQ, HD)
        k = (h @ proj(f"l{l}_k", KVD, D).T).reshape(T, HKV, HD)
        v = (h @ proj(f"l{l}_v", KVD, D).T).reshape(T, HKV, HD)
        q = rmsnorm(q, gamma(f"l{l}_qn", HD))
        k = rmsnorm(k, gamma(f"l{l}_kn", HD))
        q = apply_rope(q, cs, sn); k = apply_rope(k, cs, sn)
        k = np.repeat(k, NREP, axis=1); v = np.repeat(v, NREP, axis=1)
        qh, kh, vh = q.transpose(1,0,2), k.transpose(1,0,2), v.transpose(1,0,2)
        att = softmax(qh @ kh.transpose(0,2,1) * SCALE + mask)
        o = (att @ vh).transpose(1,0,2).reshape(T, QD)
        o = o @ proj(f"l{l}_o", D, QD).T
        x = res + rmsnorm(o, gamma(f"l{l}_ln_pa", D))
        res = x
        h = rmsnorm(x, gamma(f"l{l}_ln_pf", D))
        g = GELU(h @ proj(f"l{l}_gate", FFN, D).T) * (h @ proj(f"l{l}_up", FFN, D).T)
        h = g @ proj(f"l{l}_down", D, FFN).T
        x = res + rmsnorm(h, gamma(f"l{l}_ln_po", D))
    x = rmsnorm(x, gamma("lnf", D))
    return x @ LM

if __name__ == "__main__":
    gold = json.load(open(os.path.join(HERE, "gemma_golden.json")))
    npass = 0
    for prompt, gg in gold.items():
        ids = list(gg["input_ids"]); gen = []
        for _ in range(len(gg["greedy"])):
            nx = int(np.argmax(forward(ids)[-1])); ids.append(nx); gen.append(nx)
        ok = gen == gg["greedy"]; npass += ok
        print(f"## {prompt!r}\n  blob greedy  ={gen}\n  golden       ={gg['greedy']}  {'OK' if ok else 'MISMATCH'}")
    print(f"\n=== verify_pack (blob->forward) vs golden: {npass}/{len(gold)} match ===")
