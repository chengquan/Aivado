#!/usr/bin/env python3
# pack_gpt2_mx.py [pytorch_model.bin] [out.bin] -- GPT-2 small 的混合精度权重包(MX 档 + FP16 GEMM),给 acc_gpt2.c -DMXW
#   (bit:zcu102_gpt2_mx_pso.bit,build_gpt2_mx_pso.tcl)。2026-12-09 改进清单第 28 条。
#   每类 proj 层的格式来自 DSE 的精度搜索(models/nets/gpt2_small.json 的 precision 段;models/mx/mx_pack.precision_assign):
#     交付的是 qkv / o / up / down 四类 MXINT8、lm_head 留 FP16。
#   段的结构照 pack_gpt2.py(TS_TOUT=16 的 gpt2_hw16.bin):wte / wpe 原样(CPU 查表)、每层 ln、ln_f、lm_head(wte_hw)。区别:
#     · MX 那几类:权重存成 MX 权重流([out, in] 行优先;Conv1D 的权重是 [in, out],所以先转置),偏置单独一段 FP16[out]
#       (l<i>_<名>_b),投影之后由逐元素引擎加上(MX 算子没有偏置;FP16 那条路是把偏置折成多出来的一个输入通道)。
#     · FP16 那几类:和 pack_gpt2.py 逐字节同一种 F2W 排法(偏置折成一行)。lm_head 是 FP16 时就是 wte_hw。
#     · 每段 4 KB 对齐(MX 读口 512 位要权重流 64 字节对齐);LN 的 β 紧跟 γ(run_ln 只给一个地址)。
#   环境:MX_DW = MX 读口位宽(缺省 512,和交付 bit 一致;256 = 仿真台 / 老 bit 的布局)、MX_PREC(覆盖 DSE 的格式,研究用)、
#        MX_HDR(版图头写到哪,缺省 sdk/baremetal/examples/gpt2_layout_mx.h)、MX_NL(只打前几层,整层仿真用;这时不打 wte / wpe / lm_head,头里这几个偏移写 0)、
#        MX_SIM_BASE="权重基址,激活基址"(整层仿真用)。
#   出:<out>.bin、<out>_layout.json、版图头。
import sys, os, json
import numpy as np
import torch
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "mx"))
from mx_pack import precision_assign, mx_stream, wf_lines, WF

BIN = sys.argv[1] if len(sys.argv) > 1 else os.path.join(HERE, "gpt2", "pytorch_model.bin")
OUT = sys.argv[2] if len(sys.argv) > 2 else os.path.join(HERE, "gpt2_mx512.bin")
MX_DW = int(os.environ.get("MX_DW", "512"))
TOUT = 16
A = precision_assign("models/nets/gpt2_small.json")
CLS = {"qkv": "qkv", "proj": "o", "fc1": "ffn_up", "fc2": "ffn_down", "lm_head": "head"}

def reshape_f2w(Wt, bias=None):     # = pack_gpt2.reshape_f2w(TOUT 16)
    Wt = np.ascontiguousarray(Wt, np.float16); chin, chout = Wt.shape
    if bias is not None:
        b = np.asarray(bias, np.float16); W2 = np.zeros((chin + 1, chout), np.float16); W2[:chin] = Wt; W2[chin] = b; Wt = W2; chin += 1
    cout_pad = ((chout + TOUT - 1) // TOUT) * TOUT; chin_pad = ((chin + TOUT - 1) // TOUT) * TOUT
    Wp = np.zeros((chin_pad, cout_pad), np.float16); Wp[:Wt.shape[0], :chout] = Wt
    return Wp.reshape(chin_pad, cout_pad // TOUT, TOUT).transpose(1, 0, 2).reshape(-1, TOUT).view(np.uint16)
def h16(x): return np.ascontiguousarray(x, np.float16).view(np.uint16)

sd = torch.load(BIN, map_location="cpu")
def W(n):
    for k in (n, "transformer." + n):
        if k in sd: return sd[k].detach().numpy().astype(np.float16)
    raise KeyError(n)
NE, NH, NL = 768, 12, 12; HD = NE // NH; VOCAB = W("wte.weight").shape[0]; FFN = 4 * NE
NL_PACK = int(os.environ.get("MX_NL", NL))
print(f"pack gpt2 MX: NE={NE} NL={NL_PACK}/{NL} vocab={VOCAB} MX_DW={MX_DW} formats={A}")

segs = []
def add(name, arr): segs.append((name, np.frombuffer(np.ascontiguousarray(arr).tobytes(), np.uint8)))
def add_proj(name, key, wt_in_out, bias):
    """wt_in_out: Conv1D 的 [in, out];bias: [out] 或 None(lm_head)。"""
    fmt = A[CLS[key]]
    if fmt == "fp16":
        add(name, reshape_f2w(wt_in_out, bias=bias))
        return
    w = np.ascontiguousarray(wt_in_out.T)                       # [out, in]
    n = w.shape[0]
    npad = ((n + TOUT - 1) // TOUT) * TOUT                       # 输出按 16 路一组写回:行数补到 16 的倍数(补零行)
    if npad != n:
        w = np.concatenate([w, np.zeros((npad - n, w.shape[1]), np.float16)])
    add(name, mx_stream(w, fmt, MX_DW))
    if bias is not None:
        add(name + "_b", h16(bias))

if NL_PACK == NL:                                               # 整层仿真用不到嵌入表(仿真台直接放第 0 层的输入)
    add("wte", h16(W("wte.weight").reshape(-1)))
    add("wpe", h16(W("wpe.weight").reshape(-1)))
for l in range(NL_PACK):
    p = f"h.{l}."
    add(f"l{l}_ln1g", h16(W(p + "ln_1.weight"))); add(f"l{l}_ln1b", h16(W(p + "ln_1.bias")))
    add_proj(f"l{l}_qkv", "qkv", W(p + "attn.c_attn.weight"), W(p + "attn.c_attn.bias"))
    add_proj(f"l{l}_proj", "proj", W(p + "attn.c_proj.weight"), W(p + "attn.c_proj.bias"))
    add(f"l{l}_ln2g", h16(W(p + "ln_2.weight"))); add(f"l{l}_ln2b", h16(W(p + "ln_2.bias")))
    add_proj(f"l{l}_fc1", "fc1", W(p + "mlp.c_fc.weight"), W(p + "mlp.c_fc.bias"))
    add_proj(f"l{l}_fc2", "fc2", W(p + "mlp.c_proj.weight"), W(p + "mlp.c_proj.bias"))
add("lnfg", h16(W("ln_f.weight"))); add("lnfb", h16(W("ln_f.bias")))
if NL_PACK == NL:
    add_proj("wte_hw", "lm_head", W("wte.weight").T, None)       # lm_head = x @ wte^T(tied,无偏置)

#   run_ln 的 β 紧跟在 γ 后面读(gb_base 一个地址):LN 的 γ 段只按 64 字节对齐、β 直接接上(和 pack_gpt2.py 一样连续),
#   其余段 4 KB 对齐。
def align_for(name): return 64 if name.endswith(("ln1g", "ln2g", "lnfg")) else 4096
off = 0; layout = {}
with open(OUT, "wb") as fh:
    for name, arr in segs:
        b = arr.tobytes(); layout[name] = dict(off=off, len=len(b))
        a = align_for(name)
        nxt = (off + len(b) + a - 1) & ~(a - 1)
        fh.write(b); fh.write(b"\x00" * (nxt - (off + len(b)))); off = nxt
for g in [k for k in layout if k.endswith(("ln1g", "ln2g", "lnfg"))]:
    assert layout[g[:-1] + "b"]["off"] == layout[g]["off"] + layout[g]["len"], g     # β 紧跟 γ
assert off <= 0x40000000
meta = dict(NE=NE, NH=NH, HD=HD, NL=NL_PACK, FFN=FFN, VOCAB=VOCAB, NCTX=1024, TOUT=TOUT, MX_DW=MX_DW, formats=A)
json.dump(dict(meta=meta, layout=layout), open(OUT.replace(".bin", "_layout.json"), "w"), indent=0)

# ---- 版图头(acc_gpt2.c -DMXW)----
o = ["// AUTO-GENERATED by models/pack_gpt2_mx.py -- GPT-2 混合精度(MX + FP16)权重包的偏移和维度,给 acc_gpt2.c -DMXW",
     "#ifndef GPT2_LAYOUT_H", "#define GPT2_LAYOUT_H",
     f"#define D      {NE}", f"#define NBLK   {NL_PACK}", f"#define NH     {NH}", f"#define HD     {HD}",
     f"#define FFN    {FFN}", f"#define VOCAB  {VOCAB}", "#define NCTX   1024", "#define SCALE_F 0.125f   // 1/sqrt(HD)",
     f"#define MX_DW  {MX_DW}   // 权重流按 MX 读口 {MX_DW} 位排",
     "// 每类 proj 层的格式(DSE 精度搜索选的,models/nets/gpt2_small.json 的 precision 段):-1 = FP16 GEMM,0 = MXFP4,1 = MXINT8",
     *wf_lines(A, [("QKV", "qkv"), ("O", "o"), ("UP", "ffn_up"), ("DN", "ffn_down"), ("HEAD", "head")]),
     "",
     "#define WT_BLOB_BASE 0xC0000000u   // PS-DDR (4GB) window, weights loaded here",
     "#define A_BASE   0x85000000u       // PL-DDR activations",
     "#define A_STRIDE 0x100000u", ""]
if os.environ.get("MX_SIM_BASE"):          # 整层仿真:权重 / 激活放进仿真台 DRAM 模型的范围(tb/tb_soc_mvm 以 TB_DRAM_256M 编,0x80000000 起 256 MB)
    o = [x for x in o if not x.startswith(("#define WT_BLOB_BASE", "#define A_BASE"))]
    wb, ab = os.environ["MX_SIM_BASE"].split(",")
    o.insert(-2, f"#define WT_BLOB_BASE {wb}u")
    o.insert(-2, f"#define A_BASE   {ab}u")
for nm, key in [("WTE", "wte"), ("WPE", "wpe"), ("LNFG", "lnfg"), ("LNFB", "lnfb"), ("WTE_HW", "wte_hw")]:
    if key in layout:
        o.append(f"#define OFF_{nm:<6} {layout[key]['off']}u")
    else:                                   # 整层仿真包(MX_NL)没有这段;固件的 SIM_LAYER main 不读它
        o.append(f"#define OFF_{nm:<6} 0u   // 整层仿真包没有这段")
o.append("")
for nm, key in [("LN1G", "ln1g"), ("LN1B", "ln1b"), ("QKV", "qkv"), ("QKV_B", "qkv_b"), ("PROJ", "proj"), ("PROJ_B", "proj_b"),
                ("LN2G", "ln2g"), ("LN2B", "ln2b"), ("FC1", "fc1"), ("FC1_B", "fc1_b"), ("FC2", "fc2"), ("FC2_B", "fc2_b")]:
    if f"l0_{key}" in layout:
        vals = ", ".join(f"{layout[f'l{l}_{key}']['off']}u" for l in range(NL_PACK))
        o.append(f"static const unsigned OFF_{nm}[NBLK] = {{ {vals} }};")
    elif key.endswith("_b"):                # 这一类留在 FP16:偏置折在权重里,没有单独的段(固件不读这个值)
        o.append(f"static const unsigned OFF_{nm}[NBLK] = {{ 0 }};   // FP16 类:偏置已折进权重")
o.append("#endif // GPT2_LAYOUT_H")
hdr = os.environ.get("MX_HDR") or os.path.join(HERE, "..", "sdk", "baremetal", "examples", "gpt2_layout_mx.h")
open(hdr, "w", encoding="utf-8", newline="\n").write("\n".join(o) + "\n")
print(f"{OUT}: {off / 1e6:.2f} MB, {len(segs)} segs; header -> {os.path.normpath(hdr)}")
