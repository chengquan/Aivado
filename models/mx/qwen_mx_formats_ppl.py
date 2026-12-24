"""qwen_mx_formats_ppl.py -- WikiText-2 perplexity of Qwen2.5-0.5B with its Linear weights in each weight format
of the shared format library (models/mx/mx_formats.py), measured the same way as the MXFP4 study of the paper:

  * every Linear input is quantized to MXINT8 after an FP16 round (what the operator does on load),
  * weights are fake-quantized with round-to-nearest (no GPTQ), the token embedding stays FP32,
  * perplexity over the first NW windows of 512 tokens of the WikiText-2 test split (the paper uses NW = 128).

Configurations, for every format F:
  all:F   every Linear (q/k/v/o, gate/up/down, lm_head) in F
  gu:F    only gate_proj / up_proj in F, everything else MXINT8
plus 'fp32' (no quantization at all, activations included).  F is a weight spec of mx_formats.py: a format name
(MXFP4, NVFP4, FP8_E4M3, ...) or NAME/SCALE for the per-tensor FP8 variants (FP8_E4M3/TENSOR).

usage (WSL): python3 qwen_mx_formats_ppl.py [config,config,...|all] [nw]
  env QWEN_DIR (model directory), WT2_DIR (wt2_test.txt), NTHREADS.
prints one 'RESULT <config> ppl <value> wbytes <bytes>' line per configuration; wbytes is the total weight
storage of the Linear layers in DRAM (elements + block scales + row / tensor scales).
"""
import math
import os
import sys
import time

import numpy as np
import torch
from transformers import AutoModelForCausalLM, AutoTokenizer

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from mx_formats import FORMATS, elem_bits, fake_quant, split_spec  # noqa: E402

MODEL = os.environ.get('QWEN_DIR', '/mnt/c/Projects/ruichen/Aivado/models/qwen')
DATA = os.environ.get('WT2_DIR', os.path.join(os.path.dirname(os.path.abspath(__file__)), 'data'))
SEQ = 512
SPECS = list(FORMATS) + ['FP8_E4M3/TENSOR', 'FP8_E5M2/TENSOR']
torch.set_grad_enabled(False)
torch.set_num_threads(int(os.environ.get('NTHREADS', os.cpu_count())))


def all_configs():
    """fp32, then all:F and gu:F for every format."""
    return ['fp32'] + ['all:' + f for f in SPECS] + ['gu:' + f for f in SPECS if f != 'MXINT8']


def act_q(x):
    """MXINT8 activation quantization along the last dim after an FP16 round (OCP floor rule, RNE, clamp)."""
    sh = x.shape
    v = x.to(torch.float16).to(torch.float64).reshape(-1, sh[-1] // 32, 32)
    amax = v.abs().amax(-1)
    e = torch.floor(torch.log2(torch.where(amax > 0, amax, torch.ones_like(amax))))
    s = torch.exp2(torch.where(amax > 0, e, torch.full_like(e, -127.0)))[..., None] / 64.0
    return (torch.round(v / s).clamp(-128, 127) * s).reshape(sh).to(x.dtype)


def load_model():
    """Fresh FP32 model with an untied lm_head (so quantizing it leaves the embedding alone)."""
    m = AutoModelForCausalLM.from_pretrained(MODEL, dtype=torch.float32).eval()
    m.lm_head.weight = torch.nn.Parameter(m.lm_head.weight.detach().clone())
    return m


def weight_bytes(n, k, spec):
    """DRAM bytes of an N x K weight: elements + block scales + per-row / per-tensor FP32 scale."""
    fmt, scale = split_spec(spec)
    elems = n * k * elem_bits(fmt) // 8
    extra = {'BLK32': n * k // 32, 'BLK16': n * k // 16 + 4, 'CHANNEL': 4 * n, 'TENSOR': 4}
    return elems + extra[scale]


def quantize(m, cfg):
    """Apply a configuration in place; returns the total Linear weight bytes."""
    scope, _, fmt = cfg.partition(':')
    total = 0
    for name, mod in m.named_modules():
        if not isinstance(mod, torch.nn.Linear):
            continue
        is_gu = name.endswith(('gate_proj', 'up_proj'))
        f = fmt if (scope == 'all' or is_gu) else 'MXINT8'
        w = mod.weight.detach().numpy().astype(np.float64)
        mod.weight.data = torch.from_numpy(fake_quant(w, f).astype(np.float32))
        mod.register_forward_pre_hook(lambda mod, args: (act_q(args[0]),))
        total += weight_bytes(*w.shape, f)
    return total


def ppl(m, ids, nw, bs=8):
    """Perplexity over the first nw non-overlapping SEQ-token windows of ids."""
    nwin = min(nw, len(ids) // SEQ)
    nll, cnt = 0.0, 0
    for i in range(0, nwin, bs):
        batch = torch.stack([ids[k * SEQ:(k + 1) * SEQ] for k in range(i, min(i + bs, nwin))])
        lp = torch.log_softmax(m(batch, use_cache=False).logits[:, :-1].float(), -1)
        nll -= lp.gather(-1, batch[:, 1:, None]).sum().item()
        cnt += batch[:, 1:].numel()
    return math.exp(nll / cnt)


def main():
    """Run the configurations named on the command line (or all of them)."""
    cfgs = all_configs() if len(sys.argv) < 2 or sys.argv[1] == 'all' else sys.argv[1].split(',')
    nw = int(sys.argv[2]) if len(sys.argv) > 2 else 128
    tok = AutoTokenizer.from_pretrained(MODEL)
    text = open(os.path.join(DATA, 'wt2_test.txt'), encoding='utf-8').read()
    ids = tok(text, return_tensors='pt').input_ids[0]
    print('wikitext-2 test tokens %d, ppl on %d x %d' % (len(ids), nw, SEQ), flush=True)
    for cfg in cfgs:
        t0 = time.time()
        m = load_model()
        wb = 0 if cfg == 'fp32' else quantize(m, cfg)
        print('RESULT %-16s ppl %8.3f  wbytes %d  (%.0f s)' % (cfg, ppl(m, ids, nw), wb, time.time() - t0),
              flush=True)


if __name__ == '__main__':
    main()
