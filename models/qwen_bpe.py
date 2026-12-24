#!/usr/bin/env python3
# qwen_bpe.py -- Qwen2 byte-level BPE (from qwen/vocab.json + merges.txt + tokenizer.json), no `transformers`.
#   Same byte-level BPE algorithm as GPT-2, but with Qwen's cl100k-style pre-tokenization regex
#   (digits split individually) and Qwen's chat special tokens (<|im_start|> etc.) injected by id.
#   `regex` (\p{L}/\p{N}) isn't installed -> ASCII approximation (exact for typical English prompts).
import json, os, re
from functools import lru_cache
HERE = os.path.dirname(os.path.abspath(__file__))

@lru_cache()
def bytes_to_unicode():
    bs = list(range(ord("!"), ord("~")+1))+list(range(ord("¡"), ord("¬")+1))+list(range(ord("®"), ord("ÿ")+1))
    cs = bs[:]; n = 0
    for b in range(256):
        if b not in bs: bs.append(b); cs.append(256+n); n += 1
    return dict(zip(bs, [chr(c) for c in cs]))

def get_pairs(word):
    return set(zip(word[:-1], word[1:]))

class QwenBPE:
    def __init__(self, d=None):
        d = d or os.path.join(HERE, "qwen")
        self.encoder = json.load(open(os.path.join(d, "vocab.json"), encoding="utf-8"))
        self.decoder = {v: k for k, v in self.encoder.items()}
        merges = [l for l in open(os.path.join(d, "merges.txt"), encoding="utf-8").read().split("\n")
                  if l and not l.startswith("#")]
        self.bpe_ranks = dict(zip([tuple(m.split()) for m in merges], range(len(merges))))
        self.byte_encoder = bytes_to_unicode()
        self.byte_decoder = {v: k for k, v in self.byte_encoder.items()}
        # cl100k-style split; ASCII stand-ins for \p{L}=A-Za-z, \p{N}=0-9 (single digit)
        self.pat = re.compile(r"""(?i:'s|'t|'re|'ve|'m|'ll|'d)|[^\r\nA-Za-z0-9]?[A-Za-z]+|[0-9]| ?[^\sA-Za-z0-9]+[\r\n]*|\s*[\r\n]+|\s+(?!\S)|\s+""")
        # special (added) tokens -> id, from tokenizer.json
        tj = json.load(open(os.path.join(d, "tokenizer.json"), encoding="utf-8"))
        self.special = {t["content"]: t["id"] for t in tj.get("added_tokens", [])}
        self.special_dec = {i: c for c, i in self.special.items()}
        if self.special:
            self.special_pat = re.compile("(" + "|".join(re.escape(s) for s in
                                          sorted(self.special, key=len, reverse=True)) + ")")
        else:
            self.special_pat = None
        self.cache = {}

    def bpe(self, token):
        if token in self.cache: return self.cache[token]
        word = tuple(token); pairs = get_pairs(word)
        if not pairs: return token
        while True:
            bigram = min(pairs, key=lambda p: self.bpe_ranks.get(p, float("inf")))
            if bigram not in self.bpe_ranks: break
            first, second = bigram; new = []; i = 0
            while i < len(word):
                try:
                    j = word.index(first, i); new.extend(word[i:j]); i = j
                except ValueError:
                    new.extend(word[i:]); break
                if word[i] == first and i < len(word)-1 and word[i+1] == second:
                    new.append(first+second); i += 2
                else:
                    new.append(word[i]); i += 1
            word = tuple(new)
            if len(word) == 1: break
            pairs = get_pairs(word)
        word = " ".join(word); self.cache[token] = word; return word

    def _encode_ordinary(self, text):
        ids = []
        for tok in re.findall(self.pat, text):
            btok = "".join(self.byte_encoder[b] for b in tok.encode("utf-8"))
            ids.extend(self.encoder[t] for t in self.bpe(btok).split(" "))
        return ids

    def encode(self, text):
        if not self.special_pat:
            return self._encode_ordinary(text)
        ids = []
        for part in self.special_pat.split(text):
            if part in self.special:
                ids.append(self.special[part])
            elif part:
                ids.extend(self._encode_ordinary(part))
        return ids

    def decode(self, ids):
        out = []
        buf = []  # accumulate ordinary (byte-encoded) chars, flush on special
        for i in ids:
            if i in self.special_dec:
                if buf:
                    out.append(bytearray([self.byte_decoder[c] for c in "".join(buf)]).decode("utf-8", "replace"))
                    buf = []
                out.append(self.special_dec[i])
            else:
                buf.append(self.decoder[i])
        if buf:
            out.append(bytearray([self.byte_decoder[c] for c in "".join(buf)]).decode("utf-8", "replace"))
        return "".join(out)

    def apply_chat(self, user, system="You are Qwen, created by Alibaba Cloud. You are a helpful assistant."):
        return (f"<|im_start|>system\n{system}<|im_end|>\n"
                f"<|im_start|>user\n{user}<|im_end|>\n"
                f"<|im_start|>assistant\n")

if __name__ == "__main__":
    import sys
    b = QwenBPE()
    print("specials:", {k: b.special[k] for k in list(b.special)[:5]})
    t = sys.argv[1] if len(sys.argv) > 1 else "The capital of France is"
    ids = b.encode(t)
    print("ids:", ids)
    print("roundtrip:", repr(b.decode(ids)))
    chat = b.apply_chat("What is the capital of France?")
    cids = b.encode(chat)
    print(f"chat ids ({len(cids)}):", cids)
    print("chat roundtrip:", repr(b.decode(cids)))
