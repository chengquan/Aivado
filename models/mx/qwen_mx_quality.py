# qwen_mx_quality.py -- how much does Qwen2.5-0.5B-Instruct change when its matmul weights are stored as
#   fp16 / mxint8 / mxfp4 / int4g128 (the existing board INT4 format)?   FP32 activations everywhere,
#   only the weights of every nn.Linear (q/k/v/o, gate/up/down, lm_head) are fake-quantized; the token
#   embedding table stays FP32 (on the board the CPU looks it up from an FP16 table).
#
#   usage (WSL): python3 qwen_mx_quality.py [model_dir] [fmt,fmt,...]
#   prints per prompt: greedy tokens agreeing with FP32 before the first divergence, and, teacher-forced on
#   the FP32 continuation, top-1 agreement and mean KL(FP32 || quantized).
import sys, os, time
import numpy as np
import torch
from transformers import AutoModelForCausalLM, AutoTokenizer

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from mx_quant import fake_quant

MODEL = sys.argv[1] if len(sys.argv) > 1 else '/mnt/c/Projects/ruichen/Aivado/models/qwen'
FMTS = (sys.argv[2] if len(sys.argv) > 2 else 'fp16,mxint8,mxfp4,int4g128').split(',')
NGEN = 48
PROMPTS = [
    'The capital of France is',
    'Once upon a time, there was a little robot who',
    'The main difference between a CPU and a GPU is',
    '中国的首都是',
    'def fibonacci(n):',
]

torch.set_grad_enabled(False)
tok = AutoTokenizer.from_pretrained(MODEL)


def load():
    m = AutoModelForCausalLM.from_pretrained(MODEL, torch_dtype=torch.float32)
    m.eval()
    # untie lm_head from the embedding so quantizing it does not touch the embedding lookup
    m.lm_head.weight = torch.nn.Parameter(m.lm_head.weight.detach().clone())
    return m


def act_hook(afmt):
    # quantize the input of a Linear along its last dim (= K, blocks of 32), like the MX operator does on load
    def pre(mod, args):
        x = args[0]
        sh = x.shape
        x16 = x.detach().to(torch.float16).to(torch.float64).reshape(-1, sh[-1]).numpy()   # activations are FP16 in DDR
        q = fake_quant(x16, afmt)
        return (torch.from_numpy(q.astype(np.float32)).reshape(sh),)
    return pre


def quantize(m, fmt):
    # fmt = "W" or "W/A"; W is one weight format for every Linear, or "attn+ffn+head" (three formats for
    # q/k/v/o, gate/up/down and lm_head); A is an optional activation format for every Linear input
    wf, _, af = fmt.partition('/')
    parts = wf.split('+')
    if len(parts) == 1:
        parts = parts * 3
    n = 0
    for name, mod in m.named_modules():
        if isinstance(mod, torch.nn.Linear):
            f = parts[2] if name == 'lm_head' else parts[1] if '.mlp.' in name else parts[0]
            w = mod.weight.detach().numpy()
            mod.weight.data = torch.from_numpy(fake_quant(w, f).astype(np.float32))
            if af:
                mod.register_forward_pre_hook(act_hook(af))
            n += 1
    return n


def greedy(m, ids):
    out = m.generate(ids, max_new_tokens=NGEN, do_sample=False, repetition_penalty=1.0,
                     pad_token_id=tok.eos_token_id)
    return out[0, ids.shape[1]:]


ref = load()
enc = [tok(p, return_tensors='pt').input_ids for p in PROMPTS]
ref_gen, ref_logp = [], []
for ids in enc:
    g = greedy(ref, ids)
    ref_gen.append(g)
    full = torch.cat([ids[0], g]).unsqueeze(0)
    ref_logp.append(torch.log_softmax(ref(full).logits[0, ids.shape[1] - 1:-1], -1))
print('FP32 reference:')
for p, g in zip(PROMPTS, ref_gen):
    print('  %-48s -> %r' % (p, tok.decode(g[:24])))
del ref

for fmt in FMTS:
    t0 = time.time()
    m = load()
    nl = quantize(m, fmt)
    print('\n== %s  (%d linear layers quantized)' % (fmt, nl))
    tot_agree = tot_n = 0
    kls = []
    for p, ids, g_ref, lp_ref in zip(PROMPTS, enc, ref_gen, ref_logp):
        g = greedy(m, ids)
        L = min(len(g), len(g_ref))
        same = 0
        while same < L and int(g[same]) == int(g_ref[same]):
            same += 1
        full = torch.cat([ids[0], g_ref]).unsqueeze(0)
        lp = torch.log_softmax(m(full).logits[0, ids.shape[1] - 1:-1], -1)
        top1 = (lp.argmax(-1) == lp_ref.argmax(-1)).float()
        kl = (lp_ref.exp() * (lp_ref - lp)).sum(-1)
        tot_agree += int(top1.sum()); tot_n += len(top1); kls.append(kl)
        print('  first-diverge %2d/%d  top1 %5.1f%%  KL %.4f   %r'
              % (same, L, 100 * top1.mean(), kl.mean(), tok.decode(g[:24])))
    print('  overall: teacher-forced top1 %.1f%%, mean KL %.4f  (%.0fs)'
          % (100.0 * tot_agree / tot_n, torch.cat(kls).mean(), time.time() - t0))
    del m
