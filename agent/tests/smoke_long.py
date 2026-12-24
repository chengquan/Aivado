# -*- coding: utf-8 -*-
"""smoke_long.py —— TMAX=256 长上下文真机验证:~100 token prompt + 24 gen。
跑法:python tests/smoke_long.py [COM12]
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
tok = Tokenizer(os.path.join(os.path.dirname(HERE), "..", "models", "qwen"))
assert tok.real

text = (
    "The Eiffel Tower is a wrought-iron lattice tower on the Champ de Mars in Paris, France. "
    "It is named after the engineer Gustave Eiffel, whose company designed and built the tower "
    "from 1887 to 1889 as the centerpiece of the 1889 World's Fair. It was initially criticised "
    "by some of France's leading artists and intellectuals for its design, but it has since become "
    "a global cultural icon of France. The tower is 330 metres tall, and during its construction it "
    "surpassed the Washington Monument to become the tallest man-made structure in the world. "
    "In summary, the Eiffel Tower is"
)
ids = tok.encode(text)
print(f"[prompt] {len(ids)} tokens")
be = FpgaSerialBackend(port=PORT, ctx_limit=256, detok=tok.decode)
t0 = time.time()
out = "".join(be.generate(Prompt(text=text, ids=ids), n_gen=24))
dt = time.time() - t0
st = be.last_stats
print(f"[gen {dt:.1f}s] n_prompt={st.n_prompt} n_gen={st.n_gen} stop={st.stopped_reason}")
print(f"[text] {out!r}")
be.close()
ok = st.n_gen >= 20 and st.stopped_reason == "done" and len(out.strip()) > 10
print("LONG-OK" if ok else "LONG-FAIL")
sys.exit(0 if ok else 1)
