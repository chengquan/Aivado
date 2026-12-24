#!/usr/bin/env python3
# mx_layer_check.py prep|check <gpt2|gemma|deit|vit> <工作目录> -- 混合精度固件的整层仿真(SoC 级,tb/tb_soc_mvm)
#   的镜像和检查。2026-12-09 改进清单第 28 条。
#   流程(全在 WSL 里跑,要 torch / transformers;模型目录 AIVADO_MODELS,缺省 <仓库>/models):
#     1. 整层仿真权重包:MX_DW=256 MX_NL=1 MX_SIM_BASE=0x8A000000,0x85000000 MX_HDR=<工作目录>/<模型>_sim.h
#        python3 models/pack_<模型>_mx.py ... <工作目录>/<模型>_sim.bin(仿真台的 MX 读口是 256 位:memx 的 512 位口没接进台)
#     2. 固件:交付变体的同一组宏 + -DSIM_LAYER -DMX_TRACE -DMX_LAYOUT=<模型>_sim.h(gen_llm_firmware.py --build-cmd 给出交付宏)
#     3. prep:把第 0 层的输入和权重包写成仿真台 DRAM 的 +DISK 镜像(<工作目录>/<模型>_disk.hex),参考输出存 <模型>_ref.npz
#     4. 仿真:tb_soc_mvm 以 +define+TB_DRAM_256M 和交付 bit 的宏编,
#        +IMAGE=固件.hex +DISK=<模型>_disk.hex +DUMP=<模型>_dump.hex +DUMP_BASE=85000000 +DUMP_WORDS=8388608
#     5. check:(a) 固件 -DMX_TRACE 抄下的每次 MX 调用:输入副本 + 权重包里那几行权重流,用 mx_exact.mx_linear_bits 重算,
#        和硬件的原始输出逐位比;(b) 第 0 层输出(prefill 的 T 个 token、decode 的 1 个 token;ViT / DeiT 是 197 个 token)
#        和 PyTorch 参考比相对误差(参考里 MX 投影也是 mx_exact,其余 FP32;板上 LN / softmax / GELU 是 FP16,不逐位)。
#   仿真台的 DRAM 地址:固件 0x80000000、激活 A_BASE 0x85000000(1 MB 一槽)、MX 记录 0x86800000(mx_trace.h)、
#     KV 缓存 0x88000000、权重包 0x8A000000;退出魔术写 0x84000000。
import json
import os
import sys

import numpy as np
import torch

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(os.path.dirname(HERE))
sys.path.insert(0, HERE)
from mx_exact import mx_linear_bits                    # noqa: E402
from mx_real_cases import decode_rows                  # noqa: E402

torch.set_grad_enabled(False)
MODELS = os.environ.get("AIVADO_MODELS", os.path.join(ROOT, "models"))
MEM_BASE, A_BASE, A_STRIDE = 0x80000000, 0x85000000, 0x100000
TRACE, WT = 0x86800000, 0x8A000000
DUMP_BASE, DUMP_WORDS = 0x85000000, (0x87000000 - 0x85000000) // 4
SIM_T = 5                                              # LLM:prefill 的 token 数(固件 SIM_T 缺省值)
XDEC = {"gpt2": A_BASE + 15 * A_STRIDE, "gemma": A_BASE + 16 * A_STRIDE}   # 和固件的 SIM_XDEC 一致
TOL = 2e-2                                             # 第 0 层输出的相对 L2 误差上限(FP16 的 LN / softmax / GELU)


def feat(x):
    """[T, C] FP16 → 特征图 [C/16][T][16] 的字节。"""
    T, C = x.shape
    return np.ascontiguousarray(x.reshape(T, C // 16, 16).transpose(1, 0, 2)).astype(np.float16).tobytes()


def unfeat(b, T, C):
    return np.frombuffer(b, np.uint16)[:T * C].reshape(C // 16, T, 16).transpose(1, 0, 2).reshape(T, C)


# ------------------------------------------------------------------------- 参考:第 0 层的输入 / 输出
def ref_llm(kind):
    """→ (x0 [SIM_T+1, D] FP16, y [SIM_T+1, D] FP32):提示词前 SIM_T+1 个 token 过第 0 层(因果),输入先舍入到 FP16。"""
    import mx_golden as G
    from transformers import AutoModelForCausalLM, GPT2LMHeadModel
    if kind == "gpt2":
        m = GPT2LMHeadModel.from_pretrained(os.path.join(MODELS, "gpt2"), dtype=torch.float32).eval()
        G.round_params_fp16(m)
        A = G.precision_assign("models/nets/gpt2_small.json")
        blk = m.transformer.h[0]
        for owner, attr, cls in ((blk.attn, "c_attn", "qkv"), (blk.attn, "c_proj", "o"),
                                 (blk.mlp, "c_fc", "ffn_up"), (blk.mlp, "c_proj", "ffn_down")):
            c = getattr(owner, attr)
            if A[cls] != "fp16":
                setattr(owner, attr, G.MXLinear(c.weight.t(), c.bias, A[cls]))
        sp = G.spec("acc_gpt2.json")
        ids = (sp["prompt_ids"] + sp["golden"]["ids"])[:SIM_T + 1]      # 提示 5 个 token + golden 第 1 个(decode 那一步)
        layer = blk
    else:
        m = AutoModelForCausalLM.from_pretrained(os.path.join(MODELS, "gemma"), dtype=torch.float32).eval()
        G.round_params_fp16(m)
        A = G.precision_assign("models/nets/gemma3_270m.json")
        layer = m.model.layers[0]
        at, ml = layer.self_attn, layer.mlp
        for owner, attr, cls in ((at, "q_proj", "attn"), (at, "k_proj", "attn"), (at, "v_proj", "attn"), (at, "o_proj", "attn"),
                                 (ml, "gate_proj", "ffn_gu"), (ml, "up_proj", "ffn_gu"), (ml, "down_proj", "ffn_down")):
            c = getattr(owner, attr)
            if A[cls] != "fp16":
                setattr(owner, attr, G.MXLinear(c.weight, c.bias, A[cls]))
        ids = G.spec("acc_gemma.json")["prompts"][0]["ids"][:SIM_T + 1]   # 「France」提示的 6 个 token
    got = {}

    def pre(mod, args, kwargs):
        x = args[0] if args else kwargs["hidden_states"]
        x16 = x.to(torch.float16)
        got["x"] = x16[0].numpy().copy()
        x16 = x16.to(torch.float32)
        if args:
            return (x16,) + tuple(args[1:]), kwargs
        kwargs = dict(kwargs); kwargs["hidden_states"] = x16
        return args, kwargs

    def post(mod, args, kwargs, out):
        got["y"] = (out[0] if isinstance(out, tuple) else out)[0].float().numpy().copy()
    layer.register_forward_pre_hook(pre, with_kwargs=True)
    layer.register_forward_hook(post, with_kwargs=True)
    if kind == "gpt2":
        m.transformer(torch.tensor([ids]))
    else:
        m.model(torch.tensor([ids]))
    return got["x"], got["y"]


def ref_vit(kind):
    """→ (x0 [197, 384] FP16, y [197, 384]):mx_golden.run_vit 的第 0 层(同一套 lin / ln / 注意力)。"""
    import mx_golden as G
    return G.vit_layer0(kind)


GELU_LUT, QSCALE_LUT = 0x87000000, 0x87020000   # vit_encoder.c.tmpl 的 GELU_LUT_ADDR / QSCALE_LUT_ADDR


def _f2h_trunc(f):
    """固件的 f2h:截断尾数,指数 <= 0 冲成 ±0,>= 31 成 ±inf(NaN 也成 inf)。"""
    b = f.astype(np.float32).view(np.uint32)
    s = (b >> 16) & 0x8000
    e = ((b >> 23) & 0xFF).astype(np.int64) - 127 + 15
    m = b & 0x7FFFFF
    h = s | (np.clip(e, 0, 31).astype(np.uint32) << 10) | (m >> 13)
    h = np.where(e <= 0, s, np.where(e >= 31, s | 0x7C00, h))
    return h.astype(np.uint16)


def vit_luts():
    """vit_encoder.c.tmpl gelu_lut_init 的两张表(固件加 -DSIM_LUT_PRELOADED 时不自己建):逐步 float32,运算顺序同 C 源码
    (RV32 软浮点每步 IEEE 就近舍入、无 FMA,和 numpy float32 每步一致)。h2f 用 float16 → float32(精确)。"""
    f = np.float32
    x = np.arange(65536, dtype=np.uint32).astype(np.uint16).view(np.float16).astype(np.float32)
    with np.errstate(all="ignore"):
        z = x * f(0.70710678)
        az = np.abs(z)
        sgn = np.where(z < 0, f(-1.0), f(1.0)).astype(np.float32)
        az = np.where(az > f(1.769), f(1.769), az).astype(np.float32)
        u = (az - f(1.769)).astype(np.float32)
        L = (sgn * ((f(-0.2888) * u) * u + f(1.0))).astype(np.float32)
        g = (f(0.5) * (f(1.0) + L)).astype(np.float32)
        gelu = _f2h_trunc(x * g)
        qs = _f2h_trunc(x * f(0.125))   # SCALE_F = 1/sqrt(HD) = 0.125(deit_layout_mx.h;ViT-S 同)
    return gelu, qs


# ------------------------------------------------------------------------- 镜像
def hexlines(addr, data):
    w = np.frombuffer(data + b"\0" * (-len(data) % 4), "<u4")
    return ["@%x" % ((addr - MEM_BASE) // 4)] + ["%08x" % v for v in w]


def prep(kind, wd):
    blob = open(os.path.join(wd, kind + "_sim.bin"), "rb").read()
    if kind in ("gpt2", "gemma"):
        x, y = ref_llm(kind)
        lines = hexlines(A_BASE, feat(x[:SIM_T])) + hexlines(XDEC[kind], feat(x[SIM_T:SIM_T + 1]))
    else:
        x, y = ref_vit(kind)
        lines = hexlines(A_BASE, feat(x))
        gelu, qs = vit_luts()
        lines += hexlines(GELU_LUT, gelu.tobytes()) + hexlines(QSCALE_LUT, qs.tobytes())
    lines += hexlines(WT, blob)
    open(os.path.join(wd, kind + "_disk.hex"), "w").write("\n".join(lines) + "\n")
    np.savez(os.path.join(wd, kind + "_ref.npz"), x=x, y=y)
    print("%s: x %s, 权重包 %.2f MB -> %s_disk.hex" % (kind, x.shape, len(blob) / 1e6, kind))


# ------------------------------------------------------------------------- 检查
def check(kind, wd):
    words = np.array([int(t, 16) for t in open(os.path.join(wd, kind + "_dump.hex")).read().split() if not t.startswith("@")],
                     dtype="<u4")
    mem = words.tobytes()

    def rd(addr, n):
        o = addr - DUMP_BASE
        return mem[o:o + n]
    blob = open(os.path.join(wd, kind + "_sim.bin"), "rb").read()
    ok = True
    n = int(np.frombuffer(rd(TRACE + 0xFFC, 4), "<u4")[0])
    print("%s: MX 调用 %d 次" % (kind, n))
    for i in range(n):
        ia, oa, wa, K, N, NT, fmt, _ = np.frombuffer(rd(TRACE + 32 * i, 32), "<u4").tolist()
        f = "mxint8" if fmt == 1 else "mxfp4"
        X = unfeat(rd(ia, K * NT * 2), NT, K)
        Y = unfeat(rd(oa, N * NT * 2), NT, N)
        from mx_gemv_ref import scale_beats, data_bytes
        rb = scale_beats(K, f) * 32 + data_bytes(K, f)
        codes, scales, _ = decode_rows(blob[wa - WT:wa - WT + N * rb], K, f, dw=256)
        E = mx_linear_bits(X, codes, scales, f)
        bad = int((E != Y).sum())
        ok &= bad == 0
        print("  #%d %-6s K=%-5d N=%-5d NT=%-3d wt=+0x%07x  不一致 %d / %d%s" % (
            i, f, K, N, NT, wa - WT, bad, E.size, "" if bad == 0 else "   <-- 不逐位"))
    r = np.load(os.path.join(wd, kind + "_ref.npz"))
    y = r["y"]
    D = y.shape[1]
    if kind in ("gpt2", "gemma"):
        outs = [("prefill", unfeat(rd(A_BASE, SIM_T * D * 2), SIM_T, D), y[:SIM_T]),
                ("decode", unfeat(rd(XDEC[kind], D * 2), 1, D), y[SIM_T:SIM_T + 1])]
    else:
        T = y.shape[0]
        outs = [("encoder", unfeat(rd(A_BASE, T * D * 2), T, D), y)]
    for tag, hw, ref in outs:
        h = hw.view(np.float16).astype(np.float64)
        e = np.linalg.norm(h - ref) / np.linalg.norm(ref)
        mx = float(np.abs(h - ref).max())
        good = bool(np.isfinite(h).all() and e < TOL)
        ok &= good
        print("  第 0 层输出(%s):相对 L2 误差 %.2e、最大绝对误差 %.3g(|参考| 最大 %.3g)%s" % (
            tag, e, mx, float(np.abs(ref).max()), "" if good else "   <-- 超差"))
    print("%s: %s" % (kind, "PASS" if ok else "FAIL"))
    return ok


if __name__ == "__main__":
    if len(sys.argv) != 4 or sys.argv[1] not in ("prep", "check"):
        sys.exit(__doc__ if __doc__ else "用法:mx_layer_check.py prep|check <模型> <工作目录>")
    os.chdir(ROOT)
    if sys.argv[1] == "prep":
        prep(sys.argv[2], sys.argv[3])
    else:
        sys.exit(0 if check(sys.argv[2], sys.argv[3]) else 1)
