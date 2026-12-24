#!/usr/bin/env python3
# pack_gemma_mx.py [model.safetensors] [out.bin] -- Gemma-3-270M 的混合精度权重包(MX 档 + FP16 GEMM),给 acc_gemma.c -DMXW
#   (bit:zcu102_gpt2_mx_pso.bit,和 GPT-2 MX 同一颗)。2026-12-09 改进清单第 28 条。
#   每类投影的格式来自 DSE 的精度搜索(models/nets/gemma3_270m.json 的 precision 段;models/mx/mx_pack.precision_assign):
#     交付的是 gate / up 留 FP16(MX 时 PPL 掉得最多),q / k / v / o、down、lm_head MXINT8。
#   段的结构照 pack_gemma.py(gemma_hw.bin),区别:
#     · MX 的那些投影存成 MX 权重流([out, in] 行优先 = HF Linear 的排法);FP16 的照旧 F2W。Gemma 的投影都没有偏置。
#     · lm_head:FP16 的 F2W 那份照旧留着(固件从它查嵌入,token_embed);lm_head 是 MX 时另打一份 MX 权重流 lm_head_mx,
#       版图头的 OFF_HEAD_W 指它(FP16 时 OFF_HEAD_W = OFF_LM_HEAD)。
#     · 每段 4 KB 对齐(MX 读口 512 位要权重流 64 字节对齐)。
#   环境:MX_DW(缺省 512)、MX_PREC(覆盖 DSE 的格式,研究用)、MX_HDR(版图头写到哪,缺省 sdk/baremetal/examples/gemma_layout_mx.h)、
#        MX_NL(只打前几层,整层仿真用;这时不打 lm_head)、MX_SIM_BASE="权重基址,激活基址"(整层仿真用)、MAX_TOKEN(64)。
#   出:<out>.bin、<out>_layout.json、版图头。
import sys, os, json
import numpy as np
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
sys.path.insert(0, os.path.join(HERE, "mx"))
from st_load import SafeTensors
from mx_pack import precision_assign, mx_stream, wf_lines

STP = sys.argv[1] if len(sys.argv) > 1 else os.path.join(HERE, "gemma", "model.safetensors")
OUT = sys.argv[2] if len(sys.argv) > 2 else os.path.join(HERE, "gemma_mx512.bin")
MX_DW = int(os.environ.get("MX_DW", "512"))
MAXTOK = int(os.environ.get("MAX_TOKEN", "64"))
TOUT = 16
A = precision_assign("models/nets/gemma3_270m.json")
CLS = {"q": "attn", "k": "attn", "v": "attn", "o": "attn", "gate": "ffn_gu", "up": "ffn_gu", "down": "ffn_down", "lm_head": "head"}

st = SafeTensors(STP)
def W(n): return st.get(n, np.float16)                     # bf16 -> fp16
cfg = json.load(open(os.path.join(os.path.dirname(os.path.abspath(STP)), "config.json")))
D, I, L = cfg["hidden_size"], cfg["intermediate_size"], cfg["num_hidden_layers"]
HQ, HKV, HD = cfg["num_attention_heads"], cfg["num_key_value_heads"], cfg["head_dim"]
VOCAB, EPS = cfg["vocab_size"], cfg["rms_norm_eps"]
THETA_G, THETA_L = cfg["rope_theta"], cfg["rope_local_base_freq"]
SW, LTYPES = cfg["sliding_window"], cfg["layer_types"]
QD, KVD, NREP = HQ * HD, HKV * HD, HQ // HKV
SCALE = float(cfg["query_pre_attn_scalar"]) ** -0.5
SLIDING = [1 if t == "sliding_attention" else 0 for t in LTYPES]
NL_PACK = int(os.environ.get("MX_NL", L))
print(f"pack gemma MX: D={D} I={I} L={NL_PACK}/{L} vocab={VOCAB} MX_DW={MX_DW} formats={A}")

def reshape_f2w(Wt):                                       # = pack_gemma.reshape_f2w
    Wt = np.ascontiguousarray(Wt, np.float16); chin, chout = Wt.shape
    cout_pad = ((chout + TOUT - 1) // TOUT) * TOUT; chin_pad = ((chin + TOUT - 1) // TOUT) * TOUT
    Wp = np.zeros((chin_pad, cout_pad), np.float16); Wp[:chin, :chout] = Wt
    return Wp.reshape(chin_pad, cout_pad // TOUT, TOUT).transpose(1, 0, 2).reshape(-1, TOUT).view(np.uint16)
def h16(x): return np.ascontiguousarray(x, np.float16).view(np.uint16)

segs = []
def add(name, arr): segs.append((name, np.frombuffer(np.ascontiguousarray(arr).tobytes(), np.uint8)))
def add_proj(name, key, wname):
    w = W(wname)                                           # HF Linear [out, in]
    fmt = A[CLS[key]]
    if fmt == "fp16":
        add(name, reshape_f2w(w.T.astype(np.float16)))
    else:
        assert w.shape[0] % TOUT == 0, (wname, w.shape)
        add(name, mx_stream(w, fmt, MX_DW))
def add_gamma(name, wname):                                # RMSNorm gamma 存 (1 + weight)
    add(name, h16((1.0 + W(wname).astype(np.float32)).astype(np.float16)))

def rope(theta):
    inv = 1.0 / (theta ** (np.arange(0, HD, 2, dtype=np.float64) / HD))
    emb = np.concatenate([np.outer(np.arange(MAXTOK, dtype=np.float64), inv)] * 2, axis=-1)
    return np.cos(emb).reshape(-1), np.sin(emb).reshape(-1)
cg, sg = rope(THETA_G); cl, sl = rope(THETA_L)
add("rope_cos_g", h16(cg)); add("rope_sin_g", h16(sg))
add("rope_cos_l", h16(cl)); add("rope_sin_l", h16(sl))
xf = np.arange(65536, dtype=np.uint16).view(np.float16).astype(np.float32)
with np.errstate(over="ignore", invalid="ignore"):
    g = 0.5 * xf * (1.0 + np.tanh(0.7978845608028654 * (xf + 0.044715 * xf ** 3)))
add("gelu_lut", h16(np.nan_to_num(g, nan=0.0)))

for l in range(NL_PACK):
    p = f"model.layers.{l}."
    add_gamma(f"l{l}_ln_in", p + "input_layernorm.weight")
    add_gamma(f"l{l}_qn", p + "self_attn.q_norm.weight")
    add_gamma(f"l{l}_kn", p + "self_attn.k_norm.weight")
    add_gamma(f"l{l}_ln_pa", p + "post_attention_layernorm.weight")
    add_gamma(f"l{l}_ln_pf", p + "pre_feedforward_layernorm.weight")
    add_gamma(f"l{l}_ln_po", p + "post_feedforward_layernorm.weight")
    add_proj(f"l{l}_q", "q", p + "self_attn.q_proj.weight")
    add_proj(f"l{l}_k", "k", p + "self_attn.k_proj.weight")
    add_proj(f"l{l}_v", "v", p + "self_attn.v_proj.weight")
    add_proj(f"l{l}_o", "o", p + "self_attn.o_proj.weight")
    add_proj(f"l{l}_gate", "gate", p + "mlp.gate_proj.weight")
    add_proj(f"l{l}_up", "up", p + "mlp.up_proj.weight")
    add_proj(f"l{l}_down", "down", p + "mlp.down_proj.weight")
add_gamma("lnf", "model.norm.weight")
if NL_PACK == L:
    emb = W("model.embed_tokens.weight")
    add("lm_head", reshape_f2w(emb.T.astype(np.float16)))  # FP16 F2W:嵌入表(也是 FP16 的 lm_head)
    if A["head"] != "fp16":
        add("lm_head_mx", mx_stream(emb, A["head"], MX_DW))
    del emb

def pad4k(n): return (n + 4095) & ~4095
off = 0; layout = {}
with open(OUT, "wb") as fh:
    for name, arr in segs:
        b = arr.tobytes(); layout[name] = off
        fh.write(b); fh.write(b"\x00" * (pad4k(off + len(b)) - (off + len(b)))); off = pad4k(off + len(b))
assert off <= 0x40000000, off
json.dump(dict(off=layout, D=D, QD=QD, KVD=KVD, HD=HD, L=NL_PACK, HQ=HQ, HKV=HKV, NREP=NREP, FFN=I, VOCAB=VOCAB,
               MAXTOK=MAXTOK, TOUT=TOUT, MX_DW=MX_DW, formats=A, scale=SCALE, sliding=SLIDING[:NL_PACK],
               eps=EPS, theta_g=THETA_G, theta_l=THETA_L, sw=SW),
          open(OUT.replace(".bin", "_layout.json"), "w"))
print(f"{OUT}: {off / 1e6:.2f} MB, {len(segs)} segs")

# ---- 版图头(acc_gemma.c -DMXW)----
wb, ab = (os.environ["MX_SIM_BASE"].split(",") if os.environ.get("MX_SIM_BASE") else ("0xC0000000", "0x85000000"))
def arr(key_fmt):
    return "{ " + ", ".join(f"{layout[key_fmt.format(l=l)]}u" for l in range(NL_PACK)) + " }"
o = ["// AUTO-GENERATED by models/pack_gemma_mx.py -- Gemma-3 混合精度(MX + FP16)权重包的偏移和维度,给 acc_gemma.c -DMXW",
     "#ifndef GEMMA_LAYOUT_H", "#define GEMMA_LAYOUT_H",
     f"#define D       {D}", f"#define QD      {QD}", f"#define KVD     {KVD}",
     f"#define NBLK    {NL_PACK}", f"#define NH      {HQ}", f"#define NKV     {HKV}", f"#define NREP    {NREP}",
     f"#define HD      {HD}", f"#define FFN     {I}", f"#define VOCAB   {VOCAB}",
     f"#define MAXTOK  {MAXTOK}", f"#define EOS_ID  {cfg['eos_token_id']}", f"#define BOS_ID  {cfg['bos_token_id']}",
     f"#define RMS_EPS {EPS:.8e}f", f"#define SW_WIN  {SW}",
     f"#define EMB_SCALE {float(D) ** 0.5:.9f}f   // sqrt(D)",
     "#define QSCALE_LOG2 4   // query_pre_attn_scalar^-.5 = 256^-.5 = 2^-4 (exact FP16 exp shift)",
     f"#define MX_DW   {MX_DW}   // 权重流按 MX 读口 {MX_DW} 位排",
     "// 每个投影的格式(DSE 精度搜索选的,models/nets/gemma3_270m.json 的 precision 段):-1 = FP16 GEMM,0 = MXFP4,1 = MXINT8",
     *wf_lines(A, [("Q", "attn"), ("K", "attn"), ("V", "attn"), ("O", "attn"), ("GATE", "ffn_gu"), ("UP", "ffn_gu"),
                   ("DN", "ffn_down"), ("HEAD", "head")]),
     f"#define WT_BLOB_BASE {wb}u", f"#define A_BASE   {ab}u", "#define A_STRIDE 0x100000u",
     "static const unsigned char SLIDING[NBLK] = { " + ", ".join(str(s) for s in SLIDING[:NL_PACK]) + " };",
     f"#define OFF_ROPE_COS_G {layout['rope_cos_g']}u", f"#define OFF_ROPE_SIN_G {layout['rope_sin_g']}u",
     f"#define OFF_ROPE_COS_L {layout['rope_cos_l']}u", f"#define OFF_ROPE_SIN_L {layout['rope_sin_l']}u",
     f"#define OFF_GELU_LUT {layout['gelu_lut']}u", f"#define OFF_LNF   {layout['lnf']}u"]
if "lm_head" in layout:
    o.append(f"#define OFF_LM_HEAD {layout['lm_head']}u   // FP16 F2W:嵌入表{'' if A['head'] != 'fp16' else '和 lm_head'}")
    o.append(f"#define OFF_HEAD_W  {layout.get('lm_head_mx', layout['lm_head'])}u   // lm_head 的权重({A['head']})")
else:                                       # 整层仿真包(MX_NL)没有嵌入表 / 头;固件的 SIM_LAYER main 不读它
    o += ["#define OFF_LM_HEAD 0u   // 整层仿真包没有这段", "#define OFF_HEAD_W  0u   // 整层仿真包没有这段"]
for nm, key in [("OFF_LN_IN", "l{l}_ln_in"), ("OFF_QN", "l{l}_qn"), ("OFF_KN", "l{l}_kn"),
                ("OFF_LN_PA", "l{l}_ln_pa"), ("OFF_LN_PF", "l{l}_ln_pf"), ("OFF_LN_PO", "l{l}_ln_po"),
                ("OFF_Q", "l{l}_q"), ("OFF_K", "l{l}_k"), ("OFF_V", "l{l}_v"), ("OFF_O", "l{l}_o"),
                ("OFF_GATE", "l{l}_gate"), ("OFF_UP", "l{l}_up"), ("OFF_DOWN", "l{l}_down")]:
    o.append(f"static const unsigned {nm}[NBLK] = {arr(key)};")
o.append("#endif // GEMMA_LAYOUT_H")
hdr = os.environ.get("MX_HDR") or os.path.join(HERE, "..", "sdk", "baremetal", "examples", "gemma_layout_mx.h")
open(hdr, "w", encoding="utf-8", newline="\n").write("\n".join(o) + "\n")
print(f"header -> {os.path.normpath(hdr)}")
