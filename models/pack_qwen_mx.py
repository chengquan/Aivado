#!/usr/bin/env python3
# pack_qwen_mx.py [safetensors] [out.bin] -- Qwen2.5-0.5B-Instruct blob for the MX operator (mx_shell, ACC_MX_OP bit).
#   Same segment structure as the INT4 blob of pack_qwen.py (raw FP16 embed for the CPU token lookup, q/k/v bias
#   as separate FP16 segments, rope / silu tables, norms), but every projection and the tied lm_head are stored
#   as an MX weight stream (models/mx/mx_gemv_ref.py layout: per output row ceil(K/1024) scale beats + data beats).
#   Formats per matrix class (env, each mxint8 or mxfp4):  MX_ATTN (q/k/v/o)  MX_FFN (gate/up/down)  MX_HEAD (lm_head)
#   default all mxint8.  Writes <out>.bin, <out>_layout.json and sdk/baremetal/examples/qwen_layout_mx.h.
#   options added later (their defaults reproduce the original blob and header byte for byte):
#     MX_DOWN       format of down_proj only (default = MX_FFN, i.e. gate/up/down together as before)
#     MX_GPTQ_NPZ   .npz {safetensors weight name: float32 [out,in]} of already-quantized weights (GPTQ output of
#                   models/mx/qwen_mx4_gptq.py --dump); used instead of the checkpoint for those names. They already sit
#                   on the MX grid, so the packer's own rounding must reproduce them exactly -- asserted per matrix.
#     MX_HDR        where to write the layout header (default sdk/baremetal/examples/qwen_layout_mx.h)
#   NVFP4 (B6-2; needs the bit built with NVFP4, MX_WT_FMT_SET = 16'h3080): MX_FFN=nvfp4 with MX_DOWN set to mxint8 / mxfp4
#     -- gate/up only, the firmware path (acc_qwen.c -DMXW -DMXNV4) is written for them.  Each matrix gets its own FP32
#     tensor scale s2 (mx_formats.quant_nvfp4 over the whole matrix, so no row chunking); s2 goes to the layout header
#     (S2_GATE / S2_UP, FP32 bit patterns) and the firmware writes it to OUT_SCALE before the call.
#     MX_GPTQ_NPZ entries for NVFP4 are codes, not floats: <name> = E2M1 codes, <name>@nv_scode, <name>@nv_s2
#     (qwen_mx4_gptq.py --dump gu_nv_gptq); packed as they are.
import sys, os, json
import numpy as np
from st_load import SafeTensors
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "mx"))
from mx_quant import quant_mxfp4, quant_mxint8, dequant_mxfp4, dequant_mxint8
from mx_formats import quant_nvfp4
from mx_gemv_ref import pack_weights_fast

STP = sys.argv[1] if len(sys.argv) > 1 else os.path.join(HERE, "qwen", "model.safetensors")
MX_DW = int(os.environ.get("MX_DW", "256"))   # MX 读口一拍几位:256(交付)或 512(mx_shell RD_DW = 512,多 HP 口那颗研究 bit)
OUT = sys.argv[2] if len(sys.argv) > 2 else os.path.join(HERE, "qwen_mx.bin" if MX_DW == 256 else f"qwen_mx{MX_DW}.bin")
MAXTOK = int(os.environ.get("MAX_TOKEN", "256"))
FMT = dict(attn=os.environ.get("MX_ATTN", "mxint8"), ffn=os.environ.get("MX_FFN", "mxint8"),
           head=os.environ.get("MX_HEAD", "mxint8"))
FMT["down"] = os.environ.get("MX_DOWN", FMT["ffn"])
for k, v in FMT.items():
    assert v in (("mxint8", "mxfp4", "nvfp4") if k == "ffn" else ("mxint8", "mxfp4")), \
        f"{k}={v}: NVFP4 only for gate/up (MX_FFN, with MX_DOWN set separately)"
QF = dict(mxint8=quant_mxint8, mxfp4=quant_mxfp4)
S2 = {}                                   # NVFP4: segment name -> tensor scale s2 (FP32 value)

st = SafeTensors(STP)
def W(n): return st.get(n, np.float16)
PRE = dict(np.load(os.environ["MX_GPTQ_NPZ"])) if os.environ.get("MX_GPTQ_NPZ") else {}
DQ = dict(mxint8=dequant_mxint8, mxfp4=dequant_mxfp4)
cfg = json.load(open(os.path.join(os.path.dirname(STP), "config.json")))
NE, NL, NH, NKV = cfg["hidden_size"], cfg["num_hidden_layers"], cfg["num_attention_heads"], cfg["num_key_value_heads"]
HD, FF, VOCAB = NE // NH, cfg["intermediate_size"], cfg["vocab_size"]
NREP, THETA, EPS = NH // NKV, cfg["rope_theta"], cfg["rms_norm_eps"]
print(f"pack qwen MX: NE={NE} NL={NL} FF={FF} vocab={VOCAB} formats={FMT}")

segs = []
def add(name, arr): segs.append((name, np.frombuffer(np.ascontiguousarray(arr).tobytes(), np.uint8)))
def h16(x): return np.ascontiguousarray(x, np.float16).view(np.uint16)

def mx_stream(w16, fmt, chunk=8192):
    """w16: [out, in] FP16 (HF Linear layout = MX row-major).  Quantize in row chunks to bound memory."""
    parts = []
    for r0 in range(0, w16.shape[0], chunk):
        codes, sc = QF[fmt](w16[r0:r0 + chunk].astype(np.float64))
        parts.append(pack_weights_fast(codes, sc, fmt, dw=MX_DW))
    return np.frombuffer(b"".join(parts), np.uint8)

def add_proj(name, wname, cls, bname=None):
    if FMT[cls] == "nvfp4":
        if wname in PRE:
            codes, scodes, s2 = PRE[wname].astype(np.int64), PRE[wname + "@nv_scode"], float(PRE[wname + "@nv_s2"])
        else:
            codes, scodes, s2 = quant_nvfp4(W(wname).astype(np.float64))
        S2[name] = s2
        add(name, np.frombuffer(pack_weights_fast(codes, scodes, "nvfp4", dw=MX_DW), np.uint8))
    elif wname in PRE:
        w = PRE[wname].astype(np.float64)
        codes, sc = QF[FMT[cls]](w)
        assert np.array_equal(DQ[FMT[cls]](codes, sc), w), f"{wname}: pre-quantized weights are not on the {FMT[cls]} grid"
        add(name, np.frombuffer(pack_weights_fast(codes, sc, FMT[cls], dw=MX_DW), np.uint8))
    else:
        add(name, mx_stream(W(wname), FMT[cls]))
    if bname is not None:
        add(name + "_b", h16(W(bname)))

inv_freq = 1.0 / (THETA ** (np.arange(0, HD, 2, dtype=np.float64) / HD))
freqs = np.outer(np.arange(MAXTOK, dtype=np.float64), inv_freq)
emb = np.concatenate([freqs, freqs], axis=-1)
add("rope_cos", h16(np.cos(emb).reshape(-1)))
add("rope_sin", h16(np.sin(emb).reshape(-1)))
xf = np.arange(65536, dtype=np.uint16).view(np.float16).astype(np.float32)
with np.errstate(over="ignore", invalid="ignore"):
    silu = xf / (1.0 + np.exp(-xf))
add("silu_lut", h16(np.nan_to_num(silu, nan=0.0).reshape(-1)))
add("embed", h16(W("model.embed_tokens.weight")))
for l in range(NL):
    p = f"model.layers.{l}."
    add(f"l{l}_ln1", h16(W(p + "input_layernorm.weight")))
    add_proj(f"l{l}_q", p + "self_attn.q_proj.weight", "attn", p + "self_attn.q_proj.bias")
    add_proj(f"l{l}_k", p + "self_attn.k_proj.weight", "attn", p + "self_attn.k_proj.bias")
    add_proj(f"l{l}_v", p + "self_attn.v_proj.weight", "attn", p + "self_attn.v_proj.bias")
    add_proj(f"l{l}_o", p + "self_attn.o_proj.weight", "attn")
    add(f"l{l}_ln2", h16(W(p + "post_attention_layernorm.weight")))
    add_proj(f"l{l}_gate", p + "mlp.gate_proj.weight", "ffn")
    add_proj(f"l{l}_up", p + "mlp.up_proj.weight", "ffn")
    add_proj(f"l{l}_down", p + "mlp.down_proj.weight", "down")
    print(f"  layer {l} done", flush=True)
add("lnf", h16(W("model.norm.weight")))
add_proj("lm_head", "model.embed_tokens.weight", "head")      # tied classifier

def pad4k(n): return (n + 4095) & ~4095
off = 0; layout = {}
with open(OUT, "wb") as fh:
    for name, arr in segs:
        b = arr.tobytes(); layout[name] = dict(off=off, len=len(b))
        fh.write(b); fh.write(b"\x00" * (pad4k(off + len(b)) - (off + len(b)))); off = pad4k(off + len(b))
assert off <= 0x40000000, "blob must fit the 1 GB weight window at 0xC0000000"
meta = dict(NE=NE, NH=NH, NKV=NKV, HD=HD, NREP=NREP, NL=NL, FF=FF, VOCAB=VOCAB, MAXTOK=MAXTOK, eps=EPS,
            theta=THETA, scale=float(HD ** -0.5), eos=cfg["eos_token_id"], bos=cfg["bos_token_id"],
            mx={k: v for k, v in FMT.items() if k != "down" or v != FMT["ffn"]},
            **({"gptq": os.path.basename(os.environ["MX_GPTQ_NPZ"])} if PRE else {}),
            **({"nvfp4_s2": S2} if S2 else {}))
json.dump(dict(meta=meta, layout=layout), open(OUT.replace(".bin", "_layout.json"), "w"), indent=0)

# ---- layout header for acc_qwen.c -DMXW ----
FC = dict(mxfp4=0, mxint8=1, nvfp4=2)    # mxv_run 的 fmt 参数;nvfp4 不经 mxv_run(固件走 MX_NV_GU 那一支),写 2 只为在头文件里看得出来
o = ["// AUTO-GENERATED by models/pack_qwen_mx.py -- MX blob offsets + dims for acc_qwen.c -DMXW",
     "#ifndef QWEN_LAYOUT_H\n#define QWEN_LAYOUT_H",
     f"#define D      {NE}", f"#define NBLK   {NL}", f"#define NH     {NH}", f"#define NKV    {NKV}",
     f"#define NREP   {NREP}", f"#define HD     {HD}", f"#define KVD    {NKV * HD}", f"#define FFN    {FF}",
     f"#define VOCAB  {VOCAB}", f"#define MAXTOK {MAXTOK}", f"#define EOS_ID {cfg['eos_token_id']}",
     f"#define RMS_EPS {EPS:.1e}f", f"#define ROPE_THETA {THETA:.1f}f", f"#define SCALE_F {HD ** -0.5:.6f}f",
     f"#define MX_FMT_ATTN {FC[FMT['attn']]}   // {FMT['attn']}", f"#define MX_FMT_FFN  {FC[FMT['ffn']]}   // {FMT['ffn']}",
     f"#define MX_FMT_HEAD {FC[FMT['head']]}   // {FMT['head']}",
     *([f"#define MX_FMT_GU   {FC[FMT['ffn']]}   // {FMT['ffn']}  (gate/up)",
        f"#define MX_FMT_DOWN {FC[FMT['down']]}   // {FMT['down']}  (down)"] if FMT["down"] != FMT["ffn"] else []),
     "", "#define WT_BLOB_BASE 0xC0000000u", "#define A_BASE   0x85000000u", "#define A_STRIDE 0x100000u", ""]
for nm, key in [("ROPE_COS", "rope_cos"), ("ROPE_SIN", "rope_sin"), ("SILU_LUT", "silu_lut"),
                ("EMBED", "embed"), ("LNF", "lnf"), ("LM_HEAD", "lm_head")]:
    o.append(f"#define OFF_{nm:<10} {layout[key]['off']}u")
o.append("")
for nm, key in [("LN1", "ln1"), ("Q", "q"), ("QB", "q_b"), ("K", "k"), ("KB", "k_b"), ("V", "v"), ("VB", "v_b"),
                ("O", "o"), ("LN2", "ln2"), ("GATE", "gate"), ("UP", "up"), ("DOWN", "down")]:
    vals = ", ".join(f"{layout[f'l{l}_{key}']['off']}u" for l in range(NL))
    o.append(f"static const unsigned OFF_{nm}[NBLK] = {{ {vals} }};")
if S2:   # NVFP4 的 gate/up:每个矩阵一个 FP32 张量缩放(位型),固件按权重地址找到层号再写 OUT_SCALE
    s2bits = lambda key: ", ".join("0x%08Xu" % int(np.float32(S2[f"l{l}_{key}"]).view(np.uint32)) for l in range(NL))
    o += ["", "#define MX_NV_GU 1   // gate/up are NVFP4: mxv_run_fmt(MX_FMT_NVFP4, S2_*); needs the bit built with NVFP4",
          f"static const unsigned S2_GATE[NBLK] = {{ {s2bits('gate')} }};",
          f"static const unsigned S2_UP[NBLK] = {{ {s2bits('up')} }};"]
o.append("#endif // QWEN_LAYOUT_H")
hdr = os.environ.get("MX_HDR") or os.path.join(HERE, "..", "sdk", "baremetal", "examples",
                                             "qwen_layout_mx.h" if MX_DW == 256 else f"qwen_layout_mx{MX_DW}.h")
#   LF:Windows 上跑也不写出 CRLF 的头(2026-12-09 踩过:CRLF 的头和入库的 LF 版逐字节不同,git 里整文件都算改动)
open(hdr, "w", encoding="utf-8", newline="\n").write("\n".join(o) + "\n")
print(f"{OUT}: {off / 1e6:.2f} MB, {len(segs)} segs; header -> {os.path.normpath(hdr)}")
