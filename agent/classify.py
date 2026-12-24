# -*- coding: utf-8 -*-
"""classify.py —— FPGA-Qwen 批量单选分类流水线(PC 泵数据/记分,板上模型逐条判断)。

设计取舍(0.5B 扬长避短):模型只【读】文本、吐 1 个标签词就被收卷(host-stop),
没有自由生成空间 = 没有跑偏空间。中文输入 OK(读中文是 Qwen 强项,炸的是"写")。

用法(原生 Windows python):
  python classify.py --port COM12                             # 跑内置 golden 集,报准确率
  python classify.py --port COM12 --file lines.txt --labels good,bad   # 每行一条,批量判
golden 集: tests/golden_cls.tsv(label<TAB>text,中英各半)
"""
import argparse
import os
import sys
import time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
try:
    sys.stdout.reconfigure(encoding="utf-8")
except Exception:
    pass

from aivado_agent.tokenizer import Tokenizer
from aivado_agent.backends.fpga_serial import FpgaSerialBackend
from aivado_agent.backends.base import Prompt
from aivado_agent.prompts import stop_scan


def build_prompt(text: str, labels: list[str]) -> str:
    # 极简英文包装 + 原文照塞(中文靠模型读);"Label:" 引出单词答案,首行即收卷
    return (f"Label the text as {' or '.join(labels)}.\n"
            f"Text: {text.strip()}\nLabel:")


def match_label(out: str, labels: list[str]) -> str:
    low = out.strip().lower()
    best, pos = "?", len(low) + 1
    for lb in labels:
        i = low.find(lb.lower())
        if 0 <= i < pos:
            best, pos = lb, i
    return best


def is_zh(s: str) -> bool:
    return any("一" <= c <= "鿿" for c in s)


def main() -> int:
    ap = argparse.ArgumentParser(description="FPGA-Qwen 批量分类")
    ap.add_argument("--port", default="COM12")
    ap.add_argument("--golden", default=os.path.join(HERE, "tests", "golden_cls.tsv"))
    ap.add_argument("--file", help="待分类文本(每行一条);缺省跑 golden 集")
    ap.add_argument("--labels", default="good,bad", help="逗号分隔标签集")
    ap.add_argument("--gen", type=int, default=4, help="每条生成上限(host-stop 通常 1-2 就停)")
    a = ap.parse_args()
    labels = [s.strip() for s in a.labels.split(",") if s.strip()]

    items = []          # (expect|None, text)
    if a.file:
        for ln in open(a.file, "r", encoding="utf-8"):
            if ln.strip():
                items.append((None, ln.strip()))
    else:
        for ln in open(a.golden, "r", encoding="utf-8"):
            if not ln.strip() or ln.startswith("#"):
                continue
            lab, txt = ln.rstrip("\n").split("\t", 1)
            items.append((lab.strip(), txt.strip()))

    tok = Tokenizer(os.path.join(HERE, "..", "models", "qwen"))
    assert tok.real, "tokenizer 未加载"
    be = FpgaSerialBackend(port=a.port, detok=tok.decode, stop_fn=stop_scan)

    n_ok = n_scored = 0
    zh_ok = zh_n = en_ok = en_n = 0
    t_all = time.time()
    for expect, text in items:
        p = build_prompt(text, labels)
        ids = tok.encode(p)
        t0 = time.time()
        out = "".join(be.generate(Prompt(text=p, ids=ids), n_gen=a.gen))
        dt = time.time() - t0
        pred = match_label(out, labels)
        mark = ""
        if expect is not None:
            ok = (pred == expect)
            n_scored += 1; n_ok += ok
            if is_zh(text):
                zh_n += 1; zh_ok += ok
            else:
                en_n += 1; en_ok += ok
            mark = "✓" if ok else f"✗(exp {expect})"
        head = text if len(text) <= 28 else text[:28] + "…"
        print(f"[{dt:4.1f}s] {pred:<8} {mark:<10} {head}")
    be.close()

    print(f"\n== {len(items)} items in {time.time()-t_all:.0f}s "
          f"({(time.time()-t_all)/max(1,len(items)):.1f}s/item) ==")
    if n_scored:
        print(f"accuracy: {n_ok}/{n_scored} = {100.0*n_ok/n_scored:.0f}%"
              f"   [zh {zh_ok}/{zh_n}  en {en_ok}/{en_n}]")
        return 0 if n_ok * 2 >= n_scored else 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
