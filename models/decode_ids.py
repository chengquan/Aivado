#!/usr/bin/env python3
# decode_ids.py -- decode a space/comma-separated list of GPT-2 token ids to text.
#   Also shows the golden expected generation for the "The meaning of life is" prompt.
#   usage: python3 decode_ids.py 407 262 976 ...
import sys, re
from gpt2_bpe import BPE
b=BPE()
raw=" ".join(sys.argv[1:])
ids=[int(x) for x in re.split(r"[,\s]+", raw.strip()) if x!=""]
print("ids   :", ids)
print("decode:", repr(b.decode(ids)))
GOLD=[407,262,976,355,262,3616,286,1918,13,198,198,464]
print("golden gen ids   :", GOLD)
print("golden gen decode:", repr(b.decode(GOLD)))
# per-position agreement (against golden generated tokens)
if ids:
    match=sum(1 for i,g in zip(ids,GOLD) if i==g)
    print(f"first-token match: {'YES (407 not)' if ids and ids[0]==407 else 'NO'};  positions matching golden: {match}/{min(len(ids),len(GOLD))}")
