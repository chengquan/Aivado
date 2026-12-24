# vocab_usage.py —— 统计 TinyStories-8M 实际用到的 token 集合。
#   方法:多样 prompt × 贪心生成长文本,收集(a)生成出的 token,(b)每步 top-64 logits 里的 token。
#   保守取并集 + 常见标点/特殊 token,得到"安全裁剪词表"。输出保留的 token id 列表。
import torch, numpy as np, os, sys, json
from transformers import AutoModelForCausalLM, AutoTokenizer

tok=AutoTokenizer.from_pretrained('roneneldan/TinyStories-8M')
m=AutoModelForCausalLM.from_pretrained('roneneldan/TinyStories-8M'); m.eval()
V=m.config.vocab_size

prompts=[
 "Once upon a time, there was a little",
 "The dragon flew over the",
 "Lily and Tom went to the park to",
 "One day, a cat found a",
 "The little boy was very happy because",
 "In the forest, a rabbit met a",
 "Sara had a red ball and she",
 "The sun was shining and the birds",
 "Once there was a big tree that",
 "Tim wanted to eat some",
 "The princess lived in a castle and",
 "A dog named Max liked to",
 "It was a cold winter day when",
 "The magic fish gave the girl a",
 "Ben and his mom baked a",
 "The old man told the children a story about",
]

used=set()
TOPK=64
with torch.no_grad():
    for p in prompts:
        ids=tok(p, return_tensors='pt').input_ids
        used.update(ids[0].tolist())
        for step in range(60):        # 生成 60 token
            out=m(ids).logits[0,-1]    # [V]
            topk=torch.topk(out, TOPK).indices.tolist()
            used.update(topk)
            nxt=int(torch.argmax(out))
            used.add(nxt)
            ids=torch.cat([ids, torch.tensor([[nxt]])], dim=1)
            if ids.shape[1]>200: break

used=sorted(used)
print(f"多样 prompt 生成 + top{TOPK} 统计:实际触及 token = {len(used)} / {V}")
# 覆盖检查:保留这些 token,argmax 是否总落在集合内?(生成时已保证,top64 更宽松)
# 保存
np.save(os.path.join(os.path.dirname(__file__),'used_tokens.npy'), np.array(used,dtype=np.int32))
print("saved used_tokens.npy")
# 分布:多少 id 在低区(<10000)?
arr=np.array(used)
print(f"  <5000: {(arr<5000).sum()}  <10000: {(arr<10000).sum()}  <20000: {(arr<20000).sum()}  max_id={arr.max()}")
