# check_align.py -- 抽查 qwen_hw_layout.json 里几个关键张量的偏移/对齐是否合规。
#   只看头两个 + down/gate/lm_head + 末三个(最容易踩对齐的位置),不是全量校验。
#   用法(在 models/ 下): python check_align.py
import json
L = json.load(open("qwen_hw_layout.json"))["layout"]
ks = list(L.keys())
show = ks[:2] + [k for k in ks if ("down" in k or "gate" in k or "lm_head" in k)][:3] + ks[-3:]
for n in show:
    o = L[n]["off"]
    print("  %-22s off=%11d  %%4096=%d" % (n, o, o % 4096))
bad = sum(1 for d in L.values() if d["off"] % 4096)
mx = max(d["off"] + d["len"] for d in L.values())
print("  segs NOT 4KB-aligned: %d/%d" % (bad, len(L)))
verdict = "OK <1GB" if mx < 1073741824 else "OVER 1GB!"
print("  max off+len = %d (%.3f of 1GB) -> %s" % (mx, mx / 1073741824, verdict))
