#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""fetch_qwen_tokenizer.py —— 下载 Qwen2.5-0.5B-Instruct 的分词文件(Hugging Face 公开仓库,不需要登录)。

models/qwen_bpe.py(tools/chat_qwen.py、agent 的降级分词)读 vocab.json / merges.txt / tokenizer.json;
这三个文件不进 git(.gitignore 的 models/qwen/),新 clone 上用本脚本取回。只下分词文件,不下权重。

用法:  python tools/fetch_qwen_tokenizer.py              # -> models/qwen/
        python tools/fetch_qwen_tokenizer.py --dir D:/tok
"""
import argparse
import os
import sys
import urllib.request

HF_REPO = "Qwen/Qwen2.5-0.5B-Instruct"
FILES = ("vocab.json", "merges.txt", "tokenizer.json")
ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


def main():
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--dir", default=os.path.join(ROOT, "models", "qwen"), help="目标目录(默认 models/qwen)")
    ap.add_argument("--force", action="store_true", help="已有的文件也重新下载")
    a = ap.parse_args()
    os.makedirs(a.dir, exist_ok=True)
    for f in FILES:
        dst = os.path.join(a.dir, f)
        if os.path.isfile(dst) and not a.force:
            print("  已有 %s" % dst)
            continue
        url = "https://huggingface.co/%s/resolve/main/%s" % (HF_REPO, f)
        tmp = dst + ".part"
        try:
            with urllib.request.urlopen(url, timeout=60) as r, open(tmp, "wb") as out:
                out.write(r.read())
        except Exception as e:
            if os.path.exists(tmp):
                os.remove(tmp)
            sys.exit("  下载失败 %s:%s\n  (也可以手动:huggingface-cli download %s %s --local-dir %s)"
                     % (url, e, HF_REPO, " ".join(FILES), a.dir))
        os.replace(tmp, dst)
        print("  %s  %d 字节" % (dst, os.path.getsize(dst)))
    sys.path.insert(0, os.path.join(ROOT, "models"))
    import qwen_bpe
    ids = qwen_bpe.QwenBPE(a.dir).encode("The capital of France is")
    ok = ids == [785, 6722, 315, 9625, 374]
    print("  自检 'The capital of France is' -> %s %s" % (ids, "OK" if ok else "不对(应为 [785, 6722, 315, 9625, 374])"))
    sys.exit(0 if ok else 1)


if __name__ == "__main__":
    main()
