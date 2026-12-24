#!/usr/bin/env python3
# gpt2_bpe.py -- GPT-2 byte-level BPE tokenizer (from vocab.json + merges.txt), no `transformers`.
#   Standard nanoGPT-style BPE; uses the `re`-compatible pre-tokenization pattern (ASCII letter/
#   digit classes instead of \p{L}/\p{N} since the `regex` module isn't installed) — exact for
#   typical English prompts.
import json, os, re
from functools import lru_cache
HERE=os.path.dirname(os.path.abspath(__file__))

@lru_cache()
def bytes_to_unicode():
    bs=list(range(ord("!"),ord("~")+1))+list(range(ord("¡"),ord("¬")+1))+list(range(ord("®"),ord("ÿ")+1))
    cs=bs[:]; n=0
    for b in range(256):
        if b not in bs: bs.append(b); cs.append(256+n); n+=1
    return dict(zip(bs,[chr(c) for c in cs]))

def get_pairs(word):
    return set(zip(word[:-1],word[1:]))

class BPE:
    def __init__(self, d=None):
        d=d or os.path.join(HERE,"gpt2")
        self.encoder=json.load(open(os.path.join(d,"vocab.json"),encoding="utf-8"))
        self.decoder={v:k for k,v in self.encoder.items()}
        merges=open(os.path.join(d,"merges.txt"),encoding="utf-8").read().split("\n")[1:-1]
        self.bpe_ranks=dict(zip([tuple(m.split()) for m in merges], range(len(merges))))
        self.byte_encoder=bytes_to_unicode()
        self.byte_decoder={v:k for k,v in self.byte_encoder.items()}
        self.pat=re.compile(r"""'s|'t|'re|'ve|'m|'ll|'d| ?[a-zA-Z]+| ?[0-9]+| ?[^\sa-zA-Z0-9]+|\s+(?!\S)|\s+""")
        self.cache={}

    def bpe(self, token):
        if token in self.cache: return self.cache[token]
        word=tuple(token); pairs=get_pairs(word)
        if not pairs: return token
        while True:
            bigram=min(pairs, key=lambda p: self.bpe_ranks.get(p, float("inf")))
            if bigram not in self.bpe_ranks: break
            first,second=bigram; new=[]; i=0
            while i<len(word):
                try:
                    j=word.index(first,i); new.extend(word[i:j]); i=j
                except ValueError:
                    new.extend(word[i:]); break
                if word[i]==first and i<len(word)-1 and word[i+1]==second:
                    new.append(first+second); i+=2
                else:
                    new.append(word[i]); i+=1
            word=tuple(new)
            if len(word)==1: break
            pairs=get_pairs(word)
        word=" ".join(word); self.cache[token]=word; return word

    def encode(self, text):
        ids=[]
        for tok in re.findall(self.pat, text):
            tok="".join(self.byte_encoder[b] for b in tok.encode("utf-8"))
            ids.extend(self.encoder[t] for t in self.bpe(tok).split(" "))
        return ids

    def decode(self, ids):
        text="".join(self.decoder[i] for i in ids)
        return bytearray([self.byte_decoder[c] for c in text]).decode("utf-8",errors="replace")

if __name__=="__main__":
    import sys
    b=BPE(); t=sys.argv[1] if len(sys.argv)>1 else "The quick brown fox"
    ids=b.encode(t); print("ids:",ids); print("roundtrip:",repr(b.decode(ids)))
