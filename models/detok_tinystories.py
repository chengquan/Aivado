#!/usr/bin/env python3
"""detok_tinystories.py —— 把板上打印的 token id 转回文字(看生成的小故事)。

  用法: python detok_tinystories.py 7454 2402 257 640 ...
        (数字 = 串口 "生成 ids:" 那行,或逐 [tok] 行的 id)
"""
import sys, os
HERE = os.path.dirname(os.path.abspath(__file__))
def main():
    ids = [int(x) for x in sys.argv[1:] if x.lstrip("-").isdigit()]
    if not ids:
        sys.exit("用法: detok_tinystories.py <id1> <id2> ...(板上打印的 token id)")
    from transformers import AutoTokenizer
    tok = AutoTokenizer.from_pretrained(os.path.join(HERE, "tinystories8m_tok"))
    print("=== 生成的小故事 ===")
    print(tok.decode(ids))
if __name__ == "__main__":
    main()
