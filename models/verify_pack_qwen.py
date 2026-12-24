#!/usr/bin/env python3
# verify_pack_qwen.py -- self-check: unpack qwen_hw.bin, compare every weight to the source
#   safetensors (must be bit-identical in fp16), then run the reference forward from the UNPACKED
#   weights and confirm the golden first token (12095 " Paris"). Catches transpose/layout bugs.
import os, json
import numpy as np
from st_load import SafeTensors

HERE = os.path.dirname(os.path.abspath(__file__))
lay = json.load(open(os.path.join(HERE, "qwen_hw_layout.json")))
meta, layout = lay["meta"], lay["layout"]
TOUT, NE, NL, NKV, HD, FF, VOCAB = meta["TOUT"], meta["NE"], meta["NL"], meta["NKV"], meta["HD"], meta["FF"], meta["VOCAB"]
blob = np.fromfile(os.path.join(HERE, "qwen_hw.bin"), dtype=np.uint8)
st = SafeTensors(os.path.join(HERE, "qwen", "model.safetensors"))

def seg_f16(name):
    e = layout[name]; return blob[e["off"]:e["off"]+e["len"]].view(np.float16)

def unpack_f2w(name, chin, chout, has_bias):
    chin_full = chin + (1 if has_bias else 0)
    chin_pad = ((chin_full+TOUT-1)//TOUT)*TOUT
    cout_pad = ((chout+TOUT-1)//TOUT)*TOUT
    s = seg_f16(name).reshape(cout_pad//TOUT, chin_pad, TOUT)
    Wp = s.transpose(1, 0, 2).reshape(chin_pad, cout_pad)
    Wt = Wp[:chin_full, :chout]                    # (chin[+bias], chout)
    if has_bias:
        return np.array(Wt[:chin]), np.array(Wt[chin])
    return np.array(Wt), None

# per-segment reconstruction spec: seg -> (orig weight name, chin, chout, has_bias, bias name)
LIN = {}
for l in range(NL):
    p = f"model.layers.{l}."
    LIN[f"l{l}_q"]    = (p+"self_attn.q_proj.weight", NE, NE,      True,  p+"self_attn.q_proj.bias")
    LIN[f"l{l}_k"]    = (p+"self_attn.k_proj.weight", NE, NKV*HD,  True,  p+"self_attn.k_proj.bias")
    LIN[f"l{l}_v"]    = (p+"self_attn.v_proj.weight", NE, NKV*HD,  True,  p+"self_attn.v_proj.bias")
    LIN[f"l{l}_o"]    = (p+"self_attn.o_proj.weight", NE, NE,      False, None)
    LIN[f"l{l}_gate"] = (p+"mlp.gate_proj.weight",    NE, FF,      False, None)
    LIN[f"l{l}_up"]   = (p+"mlp.up_proj.weight",      NE, FF,      False, None)
    LIN[f"l{l}_down"] = (p+"mlp.down_proj.weight",    FF, NE,      False, None)

WT = {}                                            # rebuilt weights keyed by ORIGINAL safetensors names
bad = 0; checked = 0
def cmp(tag, a, b):
    global bad, checked
    checked += 1
    a = np.ascontiguousarray(a, np.float16); b = np.ascontiguousarray(b, np.float16)
    if a.shape != b.shape or not np.array_equal(a.view(np.uint16), b.view(np.uint16)):
        d = np.max(np.abs(a.astype(np.float32)-b.astype(np.float32))) if a.shape == b.shape else -1
        print(f"  MISMATCH {tag}: shapes {a.shape} vs {b.shape}, maxabs={d}"); bad += 1

# linear/F2W segments (reconstruct [in,out] then .T -> original [out,in])
for seg, (wn, chin, chout, hb, bn) in LIN.items():
    Wt, b = unpack_f2w(seg, chin, chout, hb)
    Wrec = Wt.T                                    # -> [out,in] original orientation
    orig = st.get(wn, np.float16)
    cmp(seg, Wrec, orig); WT[wn] = Wrec.astype(np.float16)
    if hb:
        cmp(seg+".bias", b, st.get(bn, np.float16)); WT[bn] = np.array(b, np.float16)

# raw segments (RMSNorm gammas, embed)
for l in range(NL):
    p = f"model.layers.{l}."
    for seg, wn in [(f"l{l}_ln1", p+"input_layernorm.weight"), (f"l{l}_ln2", p+"post_attention_layernorm.weight")]:
        v = seg_f16(seg)[:NE]; cmp(seg, v, st.get(wn, np.float16)); WT[wn] = np.array(v, np.float16)
cmp("lnf", seg_f16("lnf")[:NE], st.get("model.norm.weight", np.float16)); WT["model.norm.weight"] = np.array(seg_f16("lnf")[:NE], np.float16)
emb = st.get("model.embed_tokens.weight", np.float16)
# NO raw "embed" segment (dropped to fit the 1GB window). lm_head (tied) is the only copy: check it
#   == embed.T, and check the token_embed RECONSTRUCTION embed[tok][c]=lm[((tok/T)*chin_pad+c)*T+tok%T].
Wt, _ = unpack_f2w("lm_head", NE, VOCAB, False)
cmp("lm_head(vs embed.T)", Wt, emb.T)
WT["model.embed_tokens.weight"] = emb
lm2 = seg_f16("lm_head").reshape(-1, TOUT)
cp = ((NE+TOUT-1)//TOUT)*TOUT
for tok in [0, 785, 12095, 68990, 105196, VOCAB-1]:
    rec = np.array([lm2[(tok//TOUT)*cp + c, tok % TOUT] for c in range(NE)], np.float16)
    cmp(f"embed-reconstruct[{tok}]", rec, emb[tok])

print(f"weight check: {checked} tensors, {bad} mismatches")

# ---- RoPE / SiLU LUT sanity ----
inv_freq = 1.0/(meta["theta"]**(np.arange(0, HD, 2, dtype=np.float64)/HD))
femb = np.concatenate([np.outer(np.arange(meta["MAXTOK"]), inv_freq)]*2, axis=-1)
rc = seg_f16("rope_cos").reshape(meta["MAXTOK"], HD); rs = seg_f16("rope_sin").reshape(meta["MAXTOK"], HD)
print(f"rope_cos maxerr {np.max(np.abs(rc.astype(np.float32)-np.cos(femb))):.2e}  "
      f"rope_sin maxerr {np.max(np.abs(rs.astype(np.float32)-np.sin(femb))):.2e}")
lut = seg_f16("silu_lut")
for xv in [-4.0, -1.0, 0.5, 2.0, 5.0]:
    bits = np.float16(xv).view(np.uint16); got = float(lut[bits]); ref = xv/(1+np.exp(-xv))
    print(f"  silu({xv:+.1f}) lut={got:+.4f} ref={ref:+.4f}")

# ---- forward from UNPACKED weights -> golden first token ----
import qwen_ref as R
R.WT = WT; R.EMB = WT["model.embed_tokens.weight"].astype(np.float32)
ids = R.bpe.encode("The capital of France is")
tok = int(np.argmax(R.forward(ids)[-1]))
print(f"unpacked forward first token = {tok} {R.bpe.decode([tok])!r}  (golden=12095 ' Paris')  "
      f"{'OK' if tok==12095 else 'FAIL'}")
