# -*- coding: utf-8 -*-
"""probe_len.py —— 找长 prompt 碎裂点:同一段文本截不同 token 长度,看输出何时变乱码。
跑法:python tests/probe_len.py [COM12] [len1 len2 ...]
"""
import os, sys, time
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.dirname(HERE))
try:
    sys.stdout.reconfigure(encoding="utf-8")
except Exception:
    pass
from aivado_agent.tokenizer import Tokenizer
from aivado_agent.backends.fpga_serial import FpgaSerialBackend
from aivado_agent.backends.base import Prompt

PORT = sys.argv[1] if len(sys.argv) > 1 else "COM12"
LENS = [int(x) for x in sys.argv[2:]] or [20, 50, 80, 110]
tok = Tokenizer(os.path.join(os.path.dirname(HERE), "..", "models", "qwen"))
assert tok.real

base = (
    "The Eiffel Tower is a wrought-iron lattice tower on the Champ de Mars in Paris, France. "
    "It is named after the engineer Gustave Eiffel, whose company designed and built the tower "
    "from 1887 to 1889 as the centerpiece of the 1889 World's Fair. It was initially criticised "
    "by some of France's leading artists and intellectuals for its design, but it has since become "
    "a global cultural icon of France. The tower is 330 metres tall."
)
all_ids = tok.encode(base)
be = FpgaSerialBackend(port=PORT, ctx_limit=256, detok=tok.decode)
for L in LENS:
    ids = all_ids[:L]
    t0 = time.time()
    out = "".join(be.generate(Prompt(text="", ids=ids), n_gen=10))
    dt = time.time() - t0
    st = be.last_stats
    print(f"[T={L:3d}] {dt:5.1f}s n_gen={st.n_gen} -> {out!r}")
be.close()
