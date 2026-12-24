# verify_prune.py —— host 校验:裁词表 lm_head 的 argmax 与全词表一致(对模型真实生成路径)。
#   对每个 prompt 逐 token 生成,每步同时算 full-vocab argmax 和 pruned argmax(kept_ids 映射后),
#   确认两者产生【相同的 token】。不一致 = 裁词表删掉了模型会选的词(边界不够),需扩大保留集。
import torch, numpy as np, os
from transformers import AutoModelForCausalLM, AutoTokenizer

tok=AutoTokenizer.from_pretrained('roneneldan/TinyStories-8M')
m=AutoModelForCausalLM.from_pretrained('roneneldan/TinyStories-8M'); m.eval()
SP=os.path.dirname(os.path.abspath(__file__))
kept=np.unique(np.load(os.path.join(SP,'used_tokens.npy')).astype(np.int64))
kept_set=set(kept.tolist())
kept_t=torch.tensor(kept)

prompts=[
 "Once upon a time, there was a little",
 "The dragon flew over the",
 "Lily and Tom went to the park to",
 "One day, a cat found a",
 "The little boy was very happy because",
 "Sara had a red ball and she",
]
mism=0; total=0
with torch.no_grad():
    for p in prompts:
        ids=tok(p, return_tensors='pt').input_ids
        for step in range(40):
            logits=m(ids).logits[0,-1]              # [V]
            full_arg=int(torch.argmax(logits))     # 全词表 argmax
            # 裁词表:只在 kept 上取 argmax,再映射回真 id
            pruned_logits=logits[kept_t]
            pk=int(torch.argmax(pruned_logits))
            pruned_arg=int(kept[pk])
            total+=1
            if full_arg!=pruned_arg:
                mism+=1
                if mism<=8:
                    print(f"  MISMATCH @'{p[:20]}..' step{step}: full={full_arg}({tok.decode([full_arg])!r}) "
                          f"pruned={pruned_arg}({tok.decode([pruned_arg])!r}) full_in_kept={full_arg in kept_set}")
            ids=torch.cat([ids, torch.tensor([[full_arg]])], dim=1)  # 用 full 续(基准路径)
            if ids.shape[1]>80: break
print(f"\n校验:{total} 步,裁词表 argmax 与全词表不一致 = {mism}")
print("✅ 裁词表安全(生成路径逐字一致)" if mism==0 else "★裁词表会改生成!需扩大保留集")
