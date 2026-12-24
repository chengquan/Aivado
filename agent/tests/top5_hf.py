# -*- coding: utf-8 -*-
"""top5_hf.py —— 同一 prompt 下 HF float32 的首 token top-5 + margin(判定板上 FP16 翻转是否边缘)"""
import os, sys
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.dirname(HERE))
from aivado_agent.prompts import SYSTEM_PROMPT
from aivado_agent.tools import build_registry
from aivado_agent.config import Config
from transformers import AutoTokenizer, AutoModelForCausalLM
import torch

MODEL = os.path.join(os.path.dirname(HERE), "..", "models", "qwen")
tok = AutoTokenizer.from_pretrained(MODEL)
model = AutoModelForCausalLM.from_pretrained(MODEL, dtype=torch.float32).eval()
cfg = Config(); reg = build_registry(cfg)
sys_content = "Tools:\n" + reg.schemas(exclude={"write_file"}) + "\n" + SYSTEM_PROMPT

for q in ["What is the capital of China?", "What is the capital of France?"]:
    msgs = [{"role": "system", "content": sys_content}, {"role": "user", "content": q}]
    enc = tok.apply_chat_template(msgs, add_generation_prompt=True, return_tensors="pt")
    ids = enc if torch.is_tensor(enc) else enc["input_ids"]
    with torch.no_grad():
        logits = model(ids).logits[0, -1]
    top = torch.topk(logits, 5)
    print(f"[{q}]")
    for v, i in zip(top.values, top.indices):
        print(f"   {i.item():>7} {tok.decode([i.item()])!r:<14} logit={v.item():.3f}")
    print(f"   margin top1-top2 = {(top.values[0]-top.values[1]).item():.3f}")
