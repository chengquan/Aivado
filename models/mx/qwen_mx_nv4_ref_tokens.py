# qwen_mx_nv4_ref_tokens.py -- the board golden of qwen05b_mx_nv4: greedy tokens of Qwen2.5-0.5B-Instruct for the board's
#   prompt with the weights the blob holds -- gate/up NVFP4 exactly as packed (codes, E4M3 block scales and FP32 tensor
#   scales from the .npz that models/pack_qwen_mx.py packs, MX_GPTQ_NPZ), every other Linear MXINT8 (the packer's own
#   quantizer), every Linear input MXINT8 after an FP16 round (what the MX operator does on load).  Prints the tokens
#   and the top-1 / top-2 logit margin of each step: a small margin is a step where FP16 vs FP32 rounding in the rest of
#   the firmware could flip the board's choice.
#   usage (WSL): python3 qwen_mx_nv4_ref_tokens.py <gptq.npz | rtn> [model_dir] [ngen]
#     rtn: no .npz -- gate/up quantized here with mx_formats.quant_nvfp4 from the FP16 weights, as the packer does without MX_GPTQ_NPZ
import os
import sys

import numpy as np
import torch

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import mx_formats as MF                          # noqa: E402
from qwen_mx4_gptq import act_q, q_int8, load    # noqa: E402  same quantizers as the 4-bit study (checked against mx_quant.py)

NPZ = sys.argv[1]
NGEN = int(sys.argv[3]) if len(sys.argv) > 3 else 16
IDS = [785, 6722, 315, 9625, 374]                # acc_qwen.c PROMPT_IDS ("The capital of France is")
if len(sys.argv) > 2:
    import qwen_mx4_gptq
    qwen_mx4_gptq.MODEL = sys.argv[2]
torch.set_grad_enabled(False)

pre = {} if NPZ == 'rtn' else dict(np.load(NPZ))
m = load()
for name, mod in m.named_modules():
    if not isinstance(mod, torch.nn.Linear):
        continue
    key = 'model.embed_tokens.weight' if name == 'lm_head' else name + '.weight'
    if NPZ == 'rtn' and name.endswith(('gate_proj', 'up_proj')):
        c, sc, s2 = MF.quant_nvfp4(mod.weight.data.to(torch.float16).to(torch.float64).numpy())
        mod.weight.data = torch.from_numpy(MF.dequant_nvfp4(c, sc, s2)).to(torch.float32)
    elif key in pre:
        w = MF.dequant_nvfp4(pre[key].astype(np.int64), pre[key + '@nv_scode'].astype(np.int64), float(pre[key + '@nv_s2']))
        mod.weight.data = torch.from_numpy(w).to(torch.float32)
    else:
        mod.weight.data = q_int8(mod.weight.data.to(torch.float64)).to(torch.float32)
    mod.register_forward_pre_hook(lambda mod, args: (act_q(args[0]),))

ids = list(IDS)
margins = []
for _ in range(NGEN):
    lg = m(torch.tensor([ids])).logits[0, -1]
    top = torch.topk(lg, 2)
    margins.append(float(top.values[0] - top.values[1]))
    ids.append(int(top.indices[0]))
print('tokens ', ' '.join(map(str, ids[len(IDS):])))
print('margins', ' '.join('%.2f' % v for v in margins))
