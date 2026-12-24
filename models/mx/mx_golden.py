#!/usr/bin/env python3
# mx_golden.py <gpt2|gemma|qwen_base|deit|vit> [权重路径] -- 混合精度(MX + FP16)交付版的 golden:
#   模型里走 MX 算子的投影换成 mx_exact.mx_linear_bits(和硬件 MX 档逐位相同的算法:输入 FP16 → 激活 MXINT8、
#   48 位累加、FP16 输出),偏置照硬件在 FP16 里加(逐元素引擎,FP16 + FP16 → FP16);其余部分 FP32 计算、参数先舍入到 FP16
#   (板上权重是 FP16)。哪类投影走 MX、用哪种格式:DSE 的精度搜索(mx_pack.precision_assign,和打包器、固件同一个结果)。
#   打印 golden 和每一步 top-1 与 top-2 的差(差很小的步,板上 FP16 的 LN / softmax / GELU 舍入就可能翻,上板时先看这几步)。
#   2026-12-09 改进清单第 28 条。
#   用法(WSL,要 torch;LLM 还要 transformers):
#     python3 models/mx/mx_golden.py gpt2       [<模型目录>/gpt2]                 # 提示 = acc_gpt2.json 的 prompt_ids,20 个 token
#     python3 models/mx/mx_golden.py gemma      [<模型目录>/gemma]                # 「Count」那个提示,8 个 token
#     python3 models/mx/mx_golden.py qwen_base  [<HF 目录>/Qwen2.5-0.5B]          # 「The capital of France is」,8 个 token
#     python3 models/mx/mx_golden.py deit|vit   [<模型目录>]                      # x0(主机算好的 patch embed + cls + pos)→ top-5
#   --fp16 只跑 FP16 参考(对照用,不换 MX)。
#   MX_CAPTURE=<文件.npz>:把第 0 层每个 MX 投影(和 MX 的 lm_head)第一次调用的输入(FP16 位型 [T, K])存下来,
#     给 mx_real_cases.py 做单元台的真实用例(真实权重 + 真实激活)。
import json
import os
import sys

import numpy as np
import torch

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(os.path.dirname(HERE))
sys.path.insert(0, HERE)
from mx_exact import mx_linear_bits, quantize       # noqa: E402
from mx_pack import precision_assign                # noqa: E402

torch.set_grad_enabled(False)
CAPTURE = {}
MODELS = os.environ.get("AIVADO_MODELS", os.path.join(ROOT, "models"))


def h16(t):
    return t.to(torch.float16).to(torch.float32)


class MXLinear(torch.nn.Module):
    """y = MX(W)·FP16(x) [+ b,FP16 加]:w [out, in](FP16 舍入过),格式 mxint8 / mxfp4。"""

    def __init__(self, w, b, fmt, name=""):
        super().__init__()
        self.name = name
        w16 = w.detach().to(torch.float16).to(torch.float64).numpy()
        self.codes, self.scales = quantize(w16, fmt)
        self.fmt, self.n = fmt, w16.shape[0]
        self.b = None if b is None else b.detach().to(torch.float16)

    def forward(self, x):
        sh = x.shape
        xb = x.detach().reshape(-1, sh[-1]).to(torch.float16).numpy().view(np.uint16)
        if os.environ.get("MX_CAPTURE") and self.name and self.name not in CAPTURE:
            CAPTURE[self.name] = xb.copy()
        y = mx_linear_bits(xb, self.codes, self.scales, self.fmt).view(np.float16)
        y = torch.from_numpy(y.copy())
        if self.b is not None:
            y = y + self.b                                    # FP16 + FP16 → FP16(逐元素引擎的加)
        return y.to(torch.float32).reshape(*sh[:-1], self.n)


def round_params_fp16(m):
    for p in m.parameters():
        p.data = h16(p.data)


def spec(name):
    return json.load(open(os.path.join(ROOT, "models", "fw_specs", "llm", name), encoding="utf-8"))


def greedy(m, ids, ngen):
    ids = list(ids)
    out, margins = [], []
    for _ in range(ngen):
        lg = m(torch.tensor([ids])).logits[0, -1].float()
        top = torch.topk(lg, 2)
        margins.append(float(top.values[0] - top.values[1]))
        out.append(int(top.indices[0]))
        ids.append(out[-1])
    return out, margins


def report(tag, toks, margins):
    print("%-10s %s" % (tag, ",".join(map(str, toks))))
    print("%-10s %s" % ("  margin", " ".join("%.3f" % v for v in margins)))
    low = [i for i, v in enumerate(margins) if v < 0.2]
    print("  top-1 与 top-2 差 < 0.2 的步:%s" % (low if low else "无"))


# ---------------------------------------------------------------------------------------------------- LLM
def load_gpt2(path, fp16_only):
    """MX 参考模型(未跑);mx_teacher_force.py 也用它。"""
    from transformers import GPT2LMHeadModel
    m = GPT2LMHeadModel.from_pretrained(path, dtype=torch.float32).eval()
    round_params_fp16(m)
    if not fp16_only:
        A = precision_assign("models/nets/gpt2_small.json")
        for i, blk in enumerate(m.transformer.h):
            for owner, attr, cls in ((blk.attn, "c_attn", "qkv"), (blk.attn, "c_proj", "o"),
                                     (blk.mlp, "c_fc", "ffn_up"), (blk.mlp, "c_proj", "ffn_down")):
                c = getattr(owner, attr)                       # Conv1D:weight [in, out]
                if A[cls] != "fp16":
                    setattr(owner, attr, MXLinear(c.weight.t(), c.bias, A[cls], "l%d_%s" % (i, cls) if i == 0 else ""))
        if A["head"] != "fp16":
            m.lm_head = MXLinear(m.lm_head.weight, None, A["head"], "head")
    return m


def run_gpt2(path, fp16_only):
    sp = spec("acc_gpt2.json")
    return greedy(load_gpt2(path, fp16_only), sp["prompt_ids"], sp["ngen"])


EOS_GEMMA = 1                                           # gemma config.json 的 eos_token_id(固件 EOS_ID)


def load_gemma(path, fp16_only):
    from transformers import AutoModelForCausalLM
    m = AutoModelForCausalLM.from_pretrained(path, dtype=torch.float32).eval()
    m.lm_head.weight = torch.nn.Parameter(m.lm_head.weight.detach().clone())   # 拆开 tie:嵌入表留 FP16
    round_params_fp16(m)
    if not fp16_only:
        A = precision_assign("models/nets/gemma3_270m.json")
        for i, layer in enumerate(m.model.layers):
            for owner, attr, cls in ((layer.self_attn, "q_proj", "attn"), (layer.self_attn, "k_proj", "attn"),
                                     (layer.self_attn, "v_proj", "attn"), (layer.self_attn, "o_proj", "attn"),
                                     (layer.mlp, "gate_proj", "ffn_gu"), (layer.mlp, "up_proj", "ffn_gu"),
                                     (layer.mlp, "down_proj", "ffn_down")):
                lin = getattr(owner, attr)
                if A[cls] != "fp16":
                    setattr(owner, attr, MXLinear(lin.weight, lin.bias, A[cls], "l%d_%s" % (i, attr[:-5]) if i == 0 else ""))
        if A["head"] != "fp16":
            m.lm_head = MXLinear(m.lm_head.weight, None, A["head"], "head")
    return m


def run_gemma(path, fp16_only):
    m = load_gemma(path, fp16_only)
    sp = spec("acc_gemma.json")
    #   固件把三个提示词都跑一遍(acc_gemma.json 的 prompts);清单的 expect 要每个提示词一行,所以三个都打出来。
    #   固件遇到 EOS 就停,这里照样截断。返回带 golden 的那个(「Count」)给 report。
    res = None
    for q in sp["prompts"]:
        toks, margins = greedy(m, q["ids"], sp["ngen"])
        if EOS_GEMMA in toks:
            n = toks.index(EOS_GEMMA) + 1
            toks, margins = toks[:n], margins[:n]
        report("[%s]" % q["tag"], toks, margins)
        if q.get("golden"):
            res = (toks, margins)
    return res


def load_qwen_base(path, fp16_only):
    from transformers import AutoModelForCausalLM
    m = AutoModelForCausalLM.from_pretrained(path, dtype=torch.float32).eval()
    m.lm_head.weight = torch.nn.Parameter(m.lm_head.weight.detach().clone())
    round_params_fp16(m)
    if not fp16_only:
        n = json.load(open(os.path.join(ROOT, "models", "nets", "qwen05b_base.json"), encoding="utf-8"))
        n["weight_format"] = "dse"
        sys.path.insert(0, os.path.join(ROOT, "models"))
        import dse_to_build
        A = dse_to_build.dse_precision_assign(n)
        print("precision (DSE(models/nets/qwen05b_base.json)): %s" % A)
        for i, layer in enumerate(m.model.layers):
            for owner, attr, cls in ((layer.self_attn, "q_proj", "attn"), (layer.self_attn, "k_proj", "attn"),
                                     (layer.self_attn, "v_proj", "attn"), (layer.self_attn, "o_proj", "attn"),
                                     (layer.mlp, "gate_proj", "ffn_gu"), (layer.mlp, "up_proj", "ffn_gu"),
                                     (layer.mlp, "down_proj", "ffn_down")):
                lin = getattr(owner, attr)
                if A[cls] != "fp16":
                    setattr(owner, attr, MXLinear(lin.weight, lin.bias, A[cls], "l%d_%s" % (i, attr[:-5]) if i == 0 else ""))
        if A["head"] != "fp16":
            m.lm_head = MXLinear(m.lm_head.weight, None, A["head"], "head")
    return m


def run_qwen_base(path, fp16_only):
    sp = spec("acc_qwen.json")
    return greedy(load_qwen_base(path, fp16_only), sp["prompt_ids"], 8)


# ---------------------------------------------------------------------------------------------------- ViT / DeiT
def hw_gelu(x):
    """DeiT bit 的 GELU(逐元素算子的二次多项式,= acc_deit.c cpu_gelu / gemm_gelu.v)。"""
    z = x * 0.70710678
    az = torch.clamp(z.abs(), max=1.769)
    u = az - 1.769
    L = torch.sign(z) * (-0.2888 * u * u + 1.0)
    return x * (0.5 * (1.0 + L))


def run_vit(kind, path, fp16_only, stop_after=None):
    """stop_after = n:只跑前 n 个 block,返回 (x0 FP16 [197, D], 第 n 个 block 的输出);整层仿真(mx_layer_check.py)用。"""
    pth = os.path.join(path, "%s_small_patch16_224.pth" % kind)
    sd = torch.load(pth, map_location="cpu")
    sd = sd.get("model", sd)
    sd = {k: h16(v.float()) for k, v in sd.items()}
    D = sd["cls_token"].shape[-1]
    NH, HD = 6, D // 6
    nblk = 1 + max(int(k.split(".")[1]) for k in sd if k.startswith("blocks."))
    A = precision_assign("models/nets/%s_small.json" % kind) if not fp16_only else None
    x0f = os.path.join(path, "%s_small_x0_t16.bin" % kind)     # 清单灌到 A_X 的那份(特征图 [C/16][197][16])
    b = np.fromfile(x0f, dtype=np.float16).reshape(D // 16, 197, 16)
    x = torch.from_numpy(b.transpose(1, 0, 2).reshape(197, D).astype(np.float32))

    def lin(name, cls, inp):
        w, bb = sd[name + ".weight"], sd[name + ".bias"]
        if A is not None and A[cls] != "fp16":
            nm = name.replace("blocks.", "l").replace(".attn.", "_").replace(".mlp.", "_")
            return MXLinear(w, bb, A[cls], nm if nm.startswith("l0_") else "")(inp)
        return inp @ w.t() + bb

    def ln(inp, name):
        return torch.nn.functional.layer_norm(inp, (D,), sd[name + ".weight"], sd[name + ".bias"], 1e-6)

    x0 = b.transpose(1, 0, 2).reshape(197, D).copy()
    for i in range(nblk if stop_after is None else stop_after):
        p = "blocks.%d." % i
        qkv = lin(p + "attn.qkv", "attn", ln(x, p + "norm1")).reshape(197, 3, NH, HD).permute(1, 2, 0, 3)
        q, k, v = qkv[0], qkv[1], qkv[2]
        att = torch.softmax((q * HD ** -0.5) @ k.transpose(-1, -2), dim=-1)
        o = (att @ v).permute(1, 0, 2).reshape(197, D)
        x = x + lin(p + "attn.proj", "attn", o)
        x = x + lin(p + "mlp.fc2", "ffn_down", hw_gelu(lin(p + "mlp.fc1", "ffn_up", ln(x, p + "norm2"))))
    if stop_after is not None:
        return x0, x.numpy()
    cls = ln(x, "norm")[0]
    logits = cls @ sd["head.weight"].t() + sd["head.bias"]          # 分类头留 FP16
    top = torch.topk(logits, 6)
    return [int(i) for i in top.indices[:5]], [float(v) for v in top.values]


def vit_layer0(kind):
    return run_vit(kind, MODELS, False, stop_after=1)


def main():
    try:
        _main()
    finally:
        if os.environ.get("MX_CAPTURE") and CAPTURE:
            np.savez(os.environ["MX_CAPTURE"], **CAPTURE)
            print("captured %s -> %s" % (sorted(CAPTURE), os.environ["MX_CAPTURE"]))


def _main():
    args = [a for a in sys.argv[1:] if not a.startswith("--")]
    fp16_only = "--fp16" in sys.argv
    kind = args[0] if args else "gpt2"
    tag = "fp16" if fp16_only else "mx"
    if kind in ("deit", "vit"):
        top5, vals = run_vit(kind, args[1] if len(args) > 1 else MODELS, fp16_only)
        print("%-10s top-5 %s" % (tag, ",".join(map(str, top5))))
        print("  logits    %s" % " ".join("%.3f" % v for v in vals))
        print("  top-1 与 top-2 差 %.3f;第 5 与第 6 差 %.3f" % (vals[0] - vals[1], vals[4] - vals[5]))
        return
    default = {"gpt2": os.path.join(MODELS, "gpt2"), "gemma": os.path.join(MODELS, "gemma"),
               "qwen_base": os.path.join(MODELS, "Qwen2.5-0.5B")}[kind]
    fn = {"gpt2": run_gpt2, "gemma": run_gemma, "qwen_base": run_qwen_base}[kind]
    toks, margins = fn(args[1] if len(args) > 1 else default, fp16_only)
    report(tag, toks, margins)


if __name__ == "__main__":
    main()
