#!/usr/bin/env python3
# golden_gen_qwen.py -- freeze FP32 golden for the Qwen2.5-0.5B baremetal port (like gpt2 first-token=407).
#   Two fixed prompts: a RAW completion (simplest first-silicon test, no chat tokens) and the CHAT
#   template (the real target). Records input ids, first-step top-5 logits, and the greedy sequence.
import numpy as np
import qwen_ref as R

CASES = [
    ("raw",  "The capital of France is",            True,  12),
    ("chat", "What is the capital of France?",       False, 16),
]

lines = []
def emit(s=""):
    print(s); lines.append(s)

emit(f"# Qwen2.5-0.5B-Instruct FP32 golden  (NE={R.NE} NL={R.NL} NH={R.NH} NKV={R.NKV} vocab={R.VOCAB})")
for name, prompt, raw, ngen in CASES:
    ids0 = R.bpe.encode(prompt if raw else R.bpe.apply_chat(prompt))
    logits = R.forward(ids0)[-1]
    top = np.argsort(logits)[::-1][:5]
    emit()
    emit(f"## case={name}  raw={raw}  prompt={prompt!r}")
    emit(f"input_ids[{len(ids0)}] = {ids0}")
    emit(f"first_argmax = {int(top[0])}  {R.bpe.decode([int(top[0])])!r}")
    emit("first_top5 = " + ", ".join(f"{int(t)}:{logits[t]:.4f}" for t in top))
    _, gen = R.generate(prompt, ngen, raw=raw, verbose=False)
    emit(f"greedy[{len(gen)}] = {gen}")
    emit(f"greedy_text = {R.bpe.decode(gen)!r}")

open("qwen_golden.txt", "w", encoding="utf-8").write("\n".join(lines) + "\n")
emit()
emit("# wrote qwen_golden.txt")
