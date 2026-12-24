#!/usr/bin/env python3
# pack_vit_mx.py <deit|vit> [<model>.pth] [out.bin] -- DeiT-Small / ViT-Small 的混合精度权重包(MX 档 + FP16 GEMM),
#   给 acc_deit.c -DMXW(bit:zcu102_deit_mx_pso.bit,build_deit_mx_pso.tcl)。2026-12-09 改进清单第 28 条。
#   每类投影的格式来自 DSE 的精度搜索(models/nets/deit_small.json / vit_small.json 的 precision 段;mx_pack.precision_assign):
#     DeiT 四类(qkv / o、fc1、fc2)全 MXINT8;ViT 注意力 MXINT8、FFN(fc1、fc2)MXFP4。
#   段的结构照 pack_deit.py(TS_TOUT=16 的 *_hw16.bin),区别:
#     · MX 的那些投影存成 MX 权重流([out, in] 行优先 = timm Linear 的排法)。偏置单独一段,而且**打包时就铺成特征图**
#       [C/16][NTOK][16](每个 token 一份):编码器一次前向 197 个 token 全在,逐元素引擎的两个操作数步长相同、不能广播,
#       铺好了偏置加法就是一次逐元素加(固件里不用 CPU 每次铺,197 × 1536 个数一次要十几毫秒)。偏置段合计约 16 MB。
#     · FP16 的投影、patch embed(固件不用,主机算 x0)、分类头照旧 F2W(偏置折成一行)。分类头不在精度搜索的类别里,留 FP16。
#     · 每段 4 KB 对齐(MX 读口 512 位要权重流 64 字节对齐);整包要在 AV_VSCRATCH(WT_BLOB + 48 MB)之下。
#   环境:MX_DW(缺省 512)、MX_PREC(覆盖 DSE 的格式,研究用)、MX_HDR(版图头写到哪,缺省 sdk/baremetal/examples/<deit|vit>_layout_mx.h)、
#        MX_NL(只打前几层,整层仿真用;这时不打 patch embed / 头)、MX_SIM_BASE="权重基址,激活基址"(整层仿真用)。
#   出:<out>.bin、<out>_layout.json、版图头。
import sys, os, json
import numpy as np
import torch
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "mx"))
from mx_pack import precision_assign, mx_stream, wf_lines

KIND = sys.argv[1] if len(sys.argv) > 1 else "deit"
assert KIND in ("deit", "vit"), KIND
PTH = sys.argv[2] if len(sys.argv) > 2 else os.path.join(HERE, "%s_small_patch16_224.pth" % KIND)
OUT = sys.argv[3] if len(sys.argv) > 3 else os.path.join(HERE, "%s_small_mx512.bin" % KIND)
MX_DW = int(os.environ.get("MX_DW", "512"))
TOUT = 16
AV_VSCRATCH_OFF = 0x3000000                                # acc_deit.c 的 AV_VSCRATCH - WT_BLOB_BASE
A = precision_assign("models/nets/%s_small.json" % KIND)
CLS = {"qkv": "attn", "proj": "attn", "fc1": "ffn_up", "fc2": "ffn_down"}

def reshape_f2w(Wt, bias=None):                            # = pack_deit.reshape_f2w(TS_TOUT=16)
    Wt = np.ascontiguousarray(Wt, dtype=np.float16); chin, chout = Wt.shape
    if bias is not None:
        b = np.asarray(bias, np.float16); Wt2 = np.zeros((chin + 1, chout), np.float16); Wt2[:chin] = Wt; Wt2[chin] = b; Wt = Wt2; chin += 1
    cout_pad = ((chout + TOUT - 1) // TOUT) * TOUT; chin_pad = ((chin + TOUT - 1) // TOUT) * TOUT
    Wp = np.zeros((chin_pad, cout_pad), np.float16); Wp[:Wt.shape[0], :chout] = Wt
    return Wp.reshape(chin_pad, cout_pad // TOUT, TOUT).transpose(1, 0, 2).reshape(-1, TOUT).view(np.uint16)
def h16(x): return np.ascontiguousarray(x, np.float16).view(np.uint16)

sd = torch.load(PTH, map_location="cpu"); sd = sd.get("model", sd)
def W(name): return sd[name].detach().numpy().astype(np.float16)
D = sd["cls_token"].shape[-1]; NBLK = max(int(k.split(".")[1]) for k in sd if k.startswith("blocks")) + 1
NH = {192: 3, 384: 6, 768: 12}.get(D, D // 64); HD = D // NH; NCLS = sd["head.weight"].shape[0]; PATCH = 16
NTOK = 1 + (224 // PATCH) ** 2
FFN = sd["blocks.0.mlp.fc1.weight"].shape[0]
NL_PACK = int(os.environ.get("MX_NL", NBLK))
print(f"pack {KIND} MX: D={D} heads={NH} blk={NL_PACK}/{NBLK} ffn={FFN} MX_DW={MX_DW} formats={A}")

segs = []
def add(name, arr): segs.append((name, np.frombuffer(np.ascontiguousarray(arr).tobytes(), np.uint8)))
def bias_feat(b):
    """偏置 [C] → 特征图 [C/16][NTOK][16](每个 token 一份)。"""
    b = np.asarray(b, np.float16); C = b.shape[0]
    g = b.reshape(C // TOUT, 1, TOUT)
    return np.ascontiguousarray(np.broadcast_to(g, (C // TOUT, NTOK, TOUT))).view(np.uint16)
def add_proj(name, key, w_out_in, bias):
    fmt = A[CLS[key]]
    if fmt == "fp16":
        add(name, reshape_f2w(w_out_in.T, bias=bias))
        return
    assert w_out_in.shape[0] % TOUT == 0, (name, w_out_in.shape)
    add(name, mx_stream(w_out_in, fmt, MX_DW))
    add(name + "_b", bias_feat(bias))

if NL_PACK == NBLK:
    pe = W("patch_embed.proj.weight").reshape(D, 3 * PATCH * PATCH)
    add("patch_w", reshape_f2w(pe.T, bias=W("patch_embed.proj.bias")))
    add("cls", h16(W("cls_token").reshape(-1)))
    add("pos", h16(W("pos_embed").reshape(-1)))
for l in range(NL_PACK):
    p = f"blocks.{l}."
    add(f"l{l}_ln1g", h16(W(p + "norm1.weight"))); add(f"l{l}_ln1b", h16(W(p + "norm1.bias")))
    add_proj(f"l{l}_qkv", "qkv", W(p + "attn.qkv.weight"), W(p + "attn.qkv.bias"))
    add_proj(f"l{l}_proj", "proj", W(p + "attn.proj.weight"), W(p + "attn.proj.bias"))
    add(f"l{l}_ln2g", h16(W(p + "norm2.weight"))); add(f"l{l}_ln2b", h16(W(p + "norm2.bias")))
    add_proj(f"l{l}_fc1", "fc1", W(p + "mlp.fc1.weight"), W(p + "mlp.fc1.bias"))
    add_proj(f"l{l}_fc2", "fc2", W(p + "mlp.fc2.weight"), W(p + "mlp.fc2.bias"))
if NL_PACK == NBLK:
    add("normg", h16(W("norm.weight"))); add("normb", h16(W("norm.bias")))
    add("head", reshape_f2w(W("head.weight").T, bias=W("head.bias")))

#   run_ln 的 β 紧跟在 γ 后面读(gb_base 一个地址):LN 的 γ 段只按 64 字节对齐、β 直接接上(和 pack_deit.py 一样连续),
#   其余段 4 KB 对齐。
def align_for(name): return 64 if name.endswith(("ln1g", "ln2g", "normg")) else 4096
off = 0; layout = {}
with open(OUT, "wb") as fh:
    for name, arr in segs:
        b = arr.tobytes(); layout[name] = dict(off=off, len=len(b))
        a = align_for(name)
        nxt = (off + len(b) + a - 1) & ~(a - 1)
        fh.write(b); fh.write(b"\x00" * (nxt - (off + len(b)))); off = nxt
for g in [k for k in layout if k.endswith(("ln1g", "ln2g", "normg"))]:
    assert layout[g[:-1] + "b"]["off"] == layout[g]["off"] + layout[g]["len"], g     # β 紧跟 γ
assert off <= AV_VSCRATCH_OFF, "MX 包 %d 字节,超过 AV_VSCRATCH(WT_BLOB + 48 MB)" % off
meta = dict(D=D, NBLK=NL_PACK, NH=NH, HD=HD, FFN=FFN, NCLS=NCLS, NTOK=NTOK, PATCH=PATCH, TOUT=TOUT, MX_DW=MX_DW, formats=A)
json.dump(dict(meta=meta, layout=layout), open(OUT.replace(".bin", "_layout.json"), "w"), indent=0)
print(f"{OUT}: {off / 1e6:.2f} MB, {len(segs)} segs")

# ---- 版图头(acc_deit.c -DMXW)----
wb, ab = (os.environ["MX_SIM_BASE"].split(",") if os.environ.get("MX_SIM_BASE") else ("0xC0000000", "0x85000000"))
o = [f"// AUTO-GENERATED by models/pack_vit_mx.py -- {KIND.upper()}-Small 混合精度(MX + FP16)权重包的偏移和维度,给 acc_deit.c -DMXW",
     "#ifndef DEIT_LAYOUT_H", "#define DEIT_LAYOUT_H",
     f"#define D      {D}", f"#define NBLK   {NL_PACK}", f"#define NH     {NH}", f"#define HD     {HD}",
     f"#define FFN    {FFN}", f"#define NCLS   {NCLS}", f"#define NTOK   {NTOK}", f"#define PATCH  {PATCH}",
     "#define SCALE_FP20 0x38000u   // FP20(1/sqrt(HD)) = 0.125",
     "#define SCALE_F 0.125f   // 1/sqrt(HD), folded into Q for the F2W QK^T",
     f"#define MX_DW  {MX_DW}   // 权重流按 MX 读口 {MX_DW} 位排",
     f"// 每类投影的格式(DSE 精度搜索选的,models/nets/{KIND}_small.json 的 precision 段):-1 = FP16 GEMM,0 = MXFP4,1 = MXINT8",
     *wf_lines(A, [("QKV", "attn"), ("O", "attn"), ("UP", "ffn_up"), ("DN", "ffn_down")]),
     "",
     f"#define WT_BLOB_BASE {wb}u   // PS-DDR (1 GB window), weights loaded here",
     f"#define A_BASE   {ab}u",
     "#define A_STRIDE 0x100000u", ""]
for nm, key in [("PATCH_W", "patch_w"), ("CLS", "cls"), ("POS", "pos"), ("NORMG", "normg"), ("NORMB", "normb"), ("HEAD", "head")]:
    if key in layout:
        o.append(f"#define OFF_{nm:<7} {layout[key]['off']}u")
    else:                                   # 整层仿真包(MX_NL)没有这段;固件的 SIM_LAYER main 不读它
        o.append(f"#define OFF_{nm:<7} 0u   // 整层仿真包没有这段")
o.append("")
for nm, key in [("LN1G", "ln1g"), ("LN1B", "ln1b"), ("QKV", "qkv"), ("QKV_B", "qkv_b"), ("PROJ", "proj"), ("PROJ_B", "proj_b"),
                ("LN2G", "ln2g"), ("LN2B", "ln2b"), ("FC1", "fc1"), ("FC1_B", "fc1_b"), ("FC2", "fc2"), ("FC2_B", "fc2_b")]:
    if f"l0_{key}" in layout:
        vals = ", ".join(f"{layout[f'l{l}_{key}']['off']}u" for l in range(NL_PACK))
        o.append(f"static const unsigned OFF_{nm}[NBLK] = {{ {vals} }};")
    elif key.endswith("_b"):                # 这一类留在 FP16:偏置折在权重里,没有单独的段(固件不读这个值)
        o.append(f"static const unsigned OFF_{nm}[NBLK] = {{ 0 }};   // FP16 类:偏置已折进权重")
o.append("#endif // DEIT_LAYOUT_H")
hdr = os.environ.get("MX_HDR") or os.path.join(HERE, "..", "sdk", "baremetal", "examples", "%s_layout_mx.h" % KIND)
open(hdr, "w", encoding="utf-8", newline="\n").write("\n".join(o) + "\n")
print(f"header -> {os.path.normpath(hdr)}")
