# -*- coding: utf-8 -*-
"""compare_hf.py —— 三重对照(WSL 跑,需 transformers+torch):
①手拼 qwen_bpe 模板 ids vs HF apply_chat_template ids 逐 id 对比;
②HF 参考模型贪心生成 → 事实题的"官方答案"(板上若一致=部署忠实,0.5B 本身就这水平);
③裸问(无工具 system)对照 → 分离"模型不行"和"system 提示词带偏"。
"""
import os, sys
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.dirname(HERE))

from aivado_agent.tokenizer import Tokenizer
from aivado_agent.prompts import SYSTEM_PROMPT
from aivado_agent.tools import build_registry
from aivado_agent.config import Config

MODEL = os.path.join(os.path.dirname(HERE), "..", "models", "qwen")

from transformers import AutoTokenizer, AutoModelForCausalLM
import torch

hf_tok = AutoTokenizer.from_pretrained(MODEL)
cfg = Config()
reg = build_registry(cfg)
sys_content = "Tools:\n" + reg.schemas(exclude={"write_file"}) + "\n" + SYSTEM_PROMPT

Q = ["What is the capital of China?", "What is the capital of France?"]

# ---- ① 编码对照:手拼模板 vs HF 官方模板 ----
bpe_tok = Tokenizer.__new__(Tokenizer)
bpe_tok._impl = None
bpe_tok._model_dir = MODEL
import importlib
sys.path.insert(0, os.path.abspath(os.path.join(MODEL, "..")))
import qwen_bpe
bpe_tok._bpe = qwen_bpe.QwenBPE()

for q in Q[:1]:
    msgs = [{"role": "system", "content": sys_content}, {"role": "user", "content": q}]
    ours = bpe_tok.apply_chat_template(msgs)
    hf = hf_tok.apply_chat_template(msgs, add_generation_prompt=True, tokenize=True)
    if not isinstance(hf, list):          # transformers 5.x: BatchEncoding/dict
        hf = hf["input_ids"]
    if hf and isinstance(hf[0], list):    # [[ids]] 形态
        hf = hf[0]
    hf = list(hf)
    print(f"[encode] ours={len(ours)} hf={len(hf)} match={ours == hf}")
    if ours != hf:
        for i in range(max(len(ours), len(hf))):
            a = ours[i] if i < len(ours) else None
            b = hf[i] if i < len(hf) else None
            if a != b:
                da = repr(hf_tok.decode([a])) if a is not None else "-"
                db = repr(hf_tok.decode([b])) if b is not None else "-"
                print(f"  first diff @ {i}: ours={a}({da}) hf={b}({db})")
                print(f"  ours ctx: {ours[max(0,i-3):i+4]}")
                print(f"  hf   ctx: {hf[max(0,i-3):i+4]}")
                break

# ---- ②③ HF 参考生成(贪心) ----
model = AutoModelForCausalLM.from_pretrained(MODEL, torch_dtype=torch.float32)
model.eval()

def gen(msgs, n=8):
    enc = hf_tok.apply_chat_template(msgs, add_generation_prompt=True, return_tensors="pt")
    ids = enc if torch.is_tensor(enc) else enc["input_ids"]
    with torch.no_grad():
        out = model.generate(ids, max_new_tokens=n, do_sample=False,
                             pad_token_id=hf_tok.eos_token_id)
    return hf_tok.decode(out[0][ids.shape[1]:], skip_special_tokens=True)

for q in Q:
    with_sys = gen([{"role": "system", "content": sys_content}, {"role": "user", "content": q}])
    bare = gen([{"role": "user", "content": q}])
    print(f"[HF] {q}")
    print(f"     with tool-system: {with_sys!r}")
    print(f"     bare            : {bare!r}")
