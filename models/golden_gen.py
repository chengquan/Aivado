# golden_gen.py -- 用 GPT-2 Python 参考(gpt2_ref)贪心生成 12 个 token,作为板上对照的 golden。
#   起始 ids = "The height of ..." 的前 5 个 token;逐步打印 next/decode。
#   用法(WSL+torch): python golden_gen.py
import numpy as np, gpt2_ref as R
ids=[464,3616,286,1204,318]
gen=[]
for _ in range(12):
    nt=int(np.argmax(R.forward(ids)[-1])); ids.append(nt); gen.append(nt)
    print(f"step: next={nt} tok={R.bpe.decode([nt])!r}")
print("golden generated ids:", gen)
