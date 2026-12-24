#!/usr/bin/env python3
# mx_real_cases.py <模型> <capture.npz> <权重包.bin> <输出目录> -- MX 单元台(tb_mx_acc)的真实用例:
#   权重 = 交付权重包里第 0 层(和 MX 的 lm_head)那几段的原样字节(按 MX 读口 512 位排的权重流,直接从包里切),
#   激活 = mx_golden.py MX_CAPTURE 存下的、golden 前向里这几个投影第一次调用的真实输入(FP16 位型;LLM 是提示词那几个 token,
#   ViT / DeiT 是 197 个 token),期望值 = mx_exact.mx_linear_bits(和硬件逐位相同的算法)对从包里解出的码和块缩放算。
#   每个用例写 <输出目录>/<段名>/mem.hex、cfg.hex、expect.hex,格式和 mx_tb_gen.py 一样(用 run_mx_acc.sh 编的同一个台跑、
#   mx_tb_gen.py check 比)。台的存储 4 MB:权重流太大时只取前若干行(一行 = 一个输出),激活 / 输出用特征图布局 [C/16][T][16]。
#   模型:gpt2 / gemma / qwen_base / deit / vit。2026-12-09 改进清单第 28 条。
import json
import os
import sys

import numpy as np

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
from mx_exact import mx_linear_bits                    # noqa: E402
from mx_gemv_ref import pack_weights_fast, scale_beats, data_bytes   # noqa: E402
from mx_tb_gen import CFG_FMT                          # noqa: E402

MEM_BYTES = 4 << 20
WT_BUDGET = 2560 << 10                                 # 权重流最多放 2.5 MB(其余给激活和输出)

#   capture 里的名字 → (权重包里的段名, 格式取自哪一类)
SEGS = {
    "gpt2": {"l0_qkv": ("l0_qkv", "qkv"), "l0_o": ("l0_proj", "o"), "l0_ffn_up": ("l0_fc1", "ffn_up"),
             "l0_ffn_down": ("l0_fc2", "ffn_down"), "head": ("wte_hw", "head")},
    "gemma": {"l0_q": ("l0_q", "attn"), "l0_k": ("l0_k", "attn"), "l0_v": ("l0_v", "attn"), "l0_o": ("l0_o", "attn"),
              "l0_gate": ("l0_gate", "ffn_gu"), "l0_up": ("l0_up", "ffn_gu"), "l0_down": ("l0_down", "ffn_down"),
              "head": ("lm_head_mx", "head")},
    "qwen_base": {"l0_q": ("l0_q", "attn"), "l0_k": ("l0_k", "attn"), "l0_v": ("l0_v", "attn"), "l0_o": ("l0_o", "attn"),
                  "l0_gate": ("l0_gate", "ffn"), "l0_up": ("l0_up", "ffn"), "l0_down": ("l0_down", "ffn"),
                  "head": ("lm_head", "head")},
    "deit": {"l0_qkv": ("l0_qkv", "attn"), "l0_proj": ("l0_proj", "attn"), "l0_fc1": ("l0_fc1", "ffn_up"),
             "l0_fc2": ("l0_fc2", "ffn_down")},
}
SEGS["vit"] = SEGS["deit"]


def load_layout(blob):
    d = json.load(open(blob[:-4] + "_layout.json"))
    if "layout" in d:                                  # {"meta": …, "layout": {段: {off, len}}}
        meta = d["meta"]
        offs = {k: v["off"] for k, v in d["layout"].items()}
        lens = {k: v["len"] for k, v in d["layout"].items()}
        fm = meta.get("formats") or meta.get("mx")
    else:                                              # gemma:{"off": {段: off}, …, "formats": …}(没记段长:到下一段为止)
        offs, fm = d["off"], d["formats"]
        order = sorted(offs.values())
        lens = {k: min([o for o in order if o > v] + [os.path.getsize(blob)]) - v for k, v in offs.items()}
    return offs, lens, fm


def decode_rows(raw, K, fmt, dw=512):
    """权重流字节(n 行)→ (codes [n, K], scales [n, K/32])。只认交付的两种格式;dw = MX 读口位宽 512 / 256
    (512 时每个 32 字节的缩放拍后面跟 32 个 0,见 mx_gemv_ref.pack_weights)。"""
    sb, db = scale_beats(K, fmt), data_bytes(K, fmt)
    bw = 64 if dw == 512 else 32
    rb = sb * bw + db
    rows = np.frombuffer(raw, np.uint8).reshape(-1, rb)
    sc = rows[:, :sb * bw].reshape(-1, sb, bw)[:, :, :32].reshape(len(rows), sb * 32)[:, :K // 32]
    d = rows[:, sb * bw:]
    if fmt == "mxint8":
        codes = d.view(np.int8)
    else:
        codes = np.empty((len(rows), K), np.uint8)
        codes[:, 0::2] = d & 15
        codes[:, 1::2] = d >> 4
    return np.ascontiguousarray(codes), np.ascontiguousarray(sc), rb


def put(mem, addr, data):
    w = np.frombuffer(data, dtype="<u4")
    a = addr // 4
    mem.append((a, w))


def write_case(d, acts, raw, K, n, fmt, NT):
    os.makedirs(d, exist_ok=True)
    codes, scales, rb = decode_rows(raw, K, fmt)
    assert pack_weights_fast(codes, scales, fmt, dw=512) == raw, "decode / re-pack mismatch"
    act_bytes, out_bytes = NT * K * 2, NT * n * 2
    a0 = 0x00010FA0                                    # 32 字节对齐、不 4 KB 对齐(同 mx_tb_gen)
    o0 = ((a0 + act_bytes + 4095) & ~4095) + 0x20
    w0 = ((o0 + out_bytes + 4095) & ~4095) + 0x40      # 读口 512 位:权重流首地址 64 字节对齐
    assert w0 + len(raw) <= MEM_BYTES, (d, w0 + len(raw))
    ag, at, og, ot = NT * 32, 32, NT * 32, 32          # 特征图布局 [C/16][T][16]
    mem = []
    x = acts[:NT]
    feat = x.reshape(NT, K // 16, 16).transpose(1, 0, 2).astype("<u2")      # [K/16][NT][16]
    put(mem, a0, feat.tobytes())
    put(mem, w0, raw)
    y = mx_linear_bits(x, codes, scales, fmt)          # [NT, n]
    expect = y.reshape(NT, n // 16, 16).transpose(1, 0, 2).astype("<u2")   # 输出同样是特征图布局
    cfg = [a0, w0, o0, K, n, CFG_FMT[fmt], NT, ag, at, og, ot, o0, out_bytes // 4, 0, 0]
    with open(os.path.join(d, "cfg.hex"), "w") as fh:
        fh.write("\n".join("%08x" % v for v in cfg) + "\n")
    with open(os.path.join(d, "mem.hex"), "w") as fh:
        for a, w in mem:
            fh.write("@%x\n" % a)
            fh.write("\n".join("%08x" % v for v in w) + "\n")
    np.savetxt(os.path.join(d, "expect.hex"), expect.reshape(-1).view("<u4"), fmt="%08x")
    return codes


def main():
    model, cap, blob, out = sys.argv[1:5]
    acts = dict(np.load(cap))
    offs, lens, fm = load_layout(blob)
    with open(blob, "rb") as fh:
        for name, x in sorted(acts.items()):
            seg, cls = SEGS[model][name]
            fmt = fm[cls]
            if fmt == "fp16":
                continue
            K = x.shape[1]
            rb = scale_beats(K, fmt) * 64 + data_bytes(K, fmt)
            N = lens[seg] // rb                         # gemma 的段长含到下一段的 4 KB 补零:按 16 行取整去掉
            N -= N % 16
            NT = min(x.shape[0], 197)
            n = min(N, max(16, (WT_BUDGET // rb) // 16 * 16))
            while NT * (K + n) * 2 > (MEM_BYTES - n * rb - 0x30000):
                n -= 16
            fh.seek(offs[seg])
            raw = fh.read(n * rb)
            write_case(os.path.join(out, "%s_%s" % (model, seg)), x, raw, K, n, fmt, NT)
            print("case %s_%s: %s K=%d N=%d (of %d rows) NT=%d" % (model, seg, fmt, K, n, N, NT))


if __name__ == "__main__":
    main()
