# hf_sweep_refs.py (WSL 跑) -- 长度/格式 sweep + HF 纯贪心参考 -> sweep_refs.json
# 对照必须纯贪心: repetition_penalty=1.0(Qwen generation_config 默认 1.1 不是纯贪心)
import torch, json, os
from transformers import AutoTokenizer, AutoModelForCausalLM

HERE = os.path.dirname(os.path.abspath(__file__))
# 按本文件位置解析仓库根(可用 QWEN_DIR 覆盖模型目录)。
import os as _os
_ROOT = _os.path.dirname(_os.path.dirname(_os.path.dirname(_os.path.abspath(__file__))))
MODEL = _os.environ.get("QWEN_DIR") or _os.path.join(_ROOT, "models", "qwen")
tok = AutoTokenizer.from_pretrained(MODEL)
model = AutoModelForCausalLM.from_pretrained(MODEL, dtype=torch.float32).eval()
IM_S, IM_E = 151644, 151645
q = "What is the capital of China?"

def tmpl(user):   # 手拼模板(无 system)
    return ([IM_S] + tok(f"user\n{user}").input_ids + [IM_E] + tok("\n").input_ids
            + [IM_S] + tok("assistant\n").input_ids)

cases = []
def add(tag, ids):
    x = torch.tensor([ids])
    with torch.no_grad():
        out = model.generate(x, max_new_tokens=8, do_sample=False, repetition_penalty=1.0,
                             temperature=None, top_p=None, top_k=None,
                             pad_token_id=tok.eos_token_id)
    cases.append({"tag": tag, "n": len(ids), "ids": ids,
                  "ref": out[0][len(ids):].tolist(),
                  "text": tok.decode(out[0][len(ids):], skip_special_tokens=True)})
    print(tag, len(ids), repr(cases[-1]["text"]))

add("T-bare", tmpl(q))
add("T-pad1", tmpl("Answer briefly. " + q))
add("T-pad2", tmpl("Answer briefly please. You are helpful. " + q))
add("T-pad3", tmpl("Answer briefly please. You are a helpful and honest assistant today. " + q))
add("P-short", tok("The capital of China is").input_ids)
add("P-mid",  tok("France is a country in Europe. Its capital is Paris. The capital of China is").input_ids)
add("P-long", tok("France is a country in Europe. Its capital city is Paris. Japan is a country in Asia. Its capital city is Tokyo. China is a large country in Asia. The capital of China is").input_ids)
json.dump(cases, open(os.path.join(HERE, "sweep_refs.json"), "w"))

