# -*- coding: utf-8 -*-
"""smoke_board.py —— fpga_serial 后端真机冒烟(非交互,golden 自验证)。

前置:板上 dat100.bit + FP16 权重 + acc_qwen_serve.bin 常驻(A5 5A)。
验证链:文本 → qwen_bpe encode → 串口 → 板 KV 生成 → id 流 → decode → 文本。
golden:prompt "The capital of France is"(ids [785,6722,315,9625,374])
       → ids [12095,13,1084,374,279,7772,3283,304]

跑法(原生 Windows python,要 COM12):
  python tests/smoke_board.py [COM12]
"""
import os, sys, time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.dirname(HERE))                      # agent/ 根
try:
    sys.stdout.reconfigure(encoding="utf-8")
except Exception:
    pass

from aivado_agent.tokenizer import Tokenizer
from aivado_agent.backends.fpga_serial import FpgaSerialBackend
from aivado_agent.backends.base import Prompt

PORT = sys.argv[1] if len(sys.argv) > 1 else "COM12"
GOLDEN = [12095, 13, 1084, 374, 279, 7772, 3283, 304]

tok = Tokenizer(os.path.join(os.path.dirname(HERE), "..", "models", "qwen"))
assert tok.real, "tokenizer 未加载(transformers 或 qwen_bpe 都不可用)"

text = "The capital of France is"
ids = tok.encode(text)
print(f"[encode] {text!r} -> {ids}")
assert ids == [785, 6722, 315, 9625, 374], f"encode 不匹配 golden prompt: {ids}"

be = FpgaSerialBackend(port=PORT, detok=tok.decode)
t0 = time.time()
out = "".join(be.generate(Prompt(text=text, ids=ids), n_gen=8))
dt = time.time() - t0
st = be.last_stats
print(f"[gen {dt:.1f}s] n_gen={st.n_gen} stop={st.stopped_reason} "
      f"prefill={st.prefill_s:.1f}s decode={st.decode_tok_s:.2f} tok/s")
print(f"[text] {out!r}")
print(f"[golden-decode] {tok.decode(GOLDEN)!r}")
ok = (out == tok.decode(GOLDEN)) and st.n_gen == len(GOLDEN)
print("GOLDEN-OK" if ok else "MISMATCH")
be.close()
sys.exit(0 if ok else 1)
