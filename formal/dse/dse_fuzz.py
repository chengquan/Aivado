#!/usr/bin/env python3
"""formal/dse/dse_fuzz.py <输出文件> [种子] —— 造一批随机形状的层(层表里没有的形状),导成和 dse_dump.py 同样格式的层延迟,
给 `i8ref dse-check` 逐项比。交付的层表只覆盖少数几种形状;浮点取整那类问题(式子的值恰好是整数)要换形状才碰得到,
第四十三轮就是这样查出 `_compute_conv` 的少 1 拍(docs/Lean查出并解决的问题.md 第 7 节 D5)。

每个种子 400 个卷积一族的层 + 400 个 transformer 一族的层,网格同 dse_dump.py 的全量(约 23.7 万项)。种子固定,结果可复现。
"""
import os
import random
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import dse_dump as D  # noqa: E402

CH = [1, 3, 8, 16, 24, 32, 48, 64, 96, 128, 192, 256, 320, 384, 512, 640, 768, 896, 1024, 1280, 2048, 2304, 3072, 4096, 4864]
HW = [1, 2, 3, 4, 7, 8, 12, 14, 16, 28, 32, 56, 64, 112, 197, 224]
TOK = [1, 2, 5, 16, 17, 64, 197, 256, 1024]


def cnn_layers(rnd, n):
    out = []
    for _ in range(n):
        k = rnd.choice(["conv", "convres", "fc", "pool", "dw", "im2col"])
        if k == "fc":
            out.append({"type": "fc", "cin": rnd.choice(CH), "cout": rnd.choice(CH), "avoid_lone_tail": rnd.random() < 0.3})
        elif k == "pool":
            out.append({"type": "pool", "cin": rnd.choice(CH), "h": rnd.choice(HW), "w": rnd.choice(HW), "stride": 2})
        elif k == "dw":
            out.append({"type": "conv", "depthwise": True, "cin": rnd.choice(CH), "cout": rnd.choice(CH), "h": rnd.choice(HW),
                        "w": rnd.choice(HW), "ky": 3, "kx": 3, "stride": rnd.choice([1, 2])})
        else:
            kk = rnd.choice([1, 3, 5, 7])
            l = {"type": "convres" if k == "convres" else "conv", "cin": 3 if k == "im2col" else rnd.choice(CH),
                 "cout": rnd.choice(CH), "h": rnd.choice(HW), "w": rnd.choice(HW), "ky": kk, "kx": kk, "stride": rnd.choice([1, 2])}
            if k == "im2col":
                l["im2col"] = True
            if rnd.random() < 0.1:
                l["pack"] = 2
            if rnd.random() < 0.3:
                l["avoid_lone_tail"] = True          # 交付的 VGG-16 手写固件的切批法(2026-12-07 起 DSE 照它算批数)
            out.append(l)
    return out


def tf_layers(rnd, n):
    out = []
    for i in range(n):
        k = rnd.choice(["proj", "mvm", "attn", "softmax", "ln", "elem"])
        tok = rnd.choice(TOK)
        if k == "proj":
            out.append({"type": "proj", "cin": rnd.choice(CH), "cout": rnd.choice(CH), "token": tok,
                        "red_max": rnd.choice([320, 512, 100000])})
        elif k == "mvm":
            out.append({"type": "mvm", "token": tok, "width_in": rnd.choice(CH), "width_out": rnd.choice([8, 16, 64]),
                        "variant": rnd.choice(["f2w", "trp"])})
        elif k == "attn":
            out.append({"type": "mvm", "token": tok, "width_in": 64, "width_out": tok, "heads": rnd.choice([1, 6, 12, 14]),
                        "head_dim": rnd.choice([64, 128]), "q_rows": rnd.choice([1, tok]), "calls_per_head": rnd.choice([1, 4])})
        elif k == "softmax":
            out.append({"type": "softmax", "token": tok, "heads": rnd.choice([1, 6, 12]), "q_rows": rnd.choice([1, tok])})
        elif k == "ln":
            out.append({"type": "ln", "token": tok, "chin": rnd.choice(CH)})
        else:
            out.append({"type": "elementwise", "cin": rnd.choice(CH), "h": tok, "w": 1,
                        "op": rnd.choice(["add", "mul", "gelu", "silu_mul"]), "name": "e%d" % i})
    return out


def main(out, seed):
    rnd = random.Random(seed)
    L, T = cnn_layers(rnd, 400), tf_layers(rnd, 400)
    rows = ["B 274080 2520 912", "M fuzz%d_cnn 0 1 1 %d 0" % (seed, len(L))] + [D.layer_row(l) for l in L]
    D.y_rows(L, True, False, rows)
    rows += ["M fuzz%d_tf 1 0 0 %d 0" % (seed, len(T))] + [D.layer_row(l) for l in T]
    D.y_rows(T, False, False, rows)
    with open(out, "w", encoding="utf-8", newline="\n") as fh:
        fh.write("\n".join(rows) + "\n")
    print("dse_fuzz: 种子 %d,%d 行 -> %s" % (seed, len(rows), out))


if __name__ == "__main__":
    if len(sys.argv) not in (2, 3):
        sys.exit(__doc__)
    main(sys.argv[1], int(sys.argv[2]) if len(sys.argv) == 3 else 1)
