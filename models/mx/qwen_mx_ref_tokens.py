# qwen_mx_ref_tokens.py -- greedy tokens of Qwen2.5-0.5B-Instruct for the board's golden prompt, under
#   FP32 / FP16 weights / MX (weights as packed by pack_qwen_mx.py: FP16 -> MX; activations FP16 -> MXINT8 per
#   Linear input).  The board MX run should be compared with the "mx" row, not with the FP16 golden.
#   usage (WSL): python3 qwen_mx_ref_tokens.py [model_dir] [ngen] [attn ffn head formats]
import sys, os
import numpy as np
import torch
from transformers import AutoModelForCausalLM

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from mx_quant import fake_quant

MODEL = sys.argv[1] if len(sys.argv) > 1 else '/mnt/c/Projects/ruichen/Aivado/models/qwen'
NGEN = int(sys.argv[2]) if len(sys.argv) > 2 else 16
FA, FF, FH = (sys.argv[3:6] if len(sys.argv) > 5 else ('mxint8', 'mxint8', 'mxint8'))
IDS = [785, 6722, 315, 9625, 374]          # acc_qwen.c PROMPT_IDS ("The capital of France is")
torch.set_grad_enabled(False)


def load():
    m = AutoModelForCausalLM.from_pretrained(MODEL, dtype=torch.float32).eval()
    m.lm_head.weight = torch.nn.Parameter(m.lm_head.weight.detach().clone())
    return m


def act_hook(mod, args):
    x = args[0]
    sh = x.shape
    x16 = x.detach().to(torch.float16).to(torch.float64).reshape(-1, sh[-1]).numpy()
    return (torch.from_numpy(fake_quant(x16, 'mxint8').astype(np.float32)).reshape(sh),)


def mx(m):
    for name, mod in m.named_modules():
        if isinstance(mod, torch.nn.Linear):
            f = FH if name == 'lm_head' else FF if '.mlp.' in name else FA
            w16 = mod.weight.detach().to(torch.float16).to(torch.float64).numpy()     # blob is packed from FP16
            mod.weight.data = torch.from_numpy(fake_quant(w16, f).astype(np.float32))
            mod.register_forward_pre_hook(act_hook)
    return m


def fp16w(m):
    for mod in m.modules():
        if isinstance(mod, torch.nn.Linear):
            mod.weight.data = mod.weight.data.to(torch.float16).to(torch.float32)
    return m


def greedy(m):
    ids = list(IDS); margins = []
    for _ in range(NGEN):
        lg = m(torch.tensor([ids])).logits[0, -1]
        top = torch.topk(lg, 2)
        margins.append(float(top.values[0] - top.values[1]))
        ids.append(int(top.indices[0]))
    return ids[len(IDS):], margins


for tag, f in (('fp32', lambda m: m), ('fp16w', fp16w), ('mx %s/%s/%s' % (FA, FF, FH), mx)):
    toks, mg = greedy(f(load()))
    print('%-28s %s' % (tag, ' '.join(map(str, toks))))
    print('%-28s %s' % ('  top1-top2 margin', ' '.join('%.2f' % v for v in mg)))
