#!/usr/bin/env python3
# golden_a15.py -- FP32 golden for a LONG (>128 token) prompt, validating A1.5 long-context prefill.
#   Prints the 139-token detail + a length-sweep table (the board test scratchpad/serve_a15.ps1
#   checks these exact ids at np=96/97/121/139). Run in the WSL torch env from this dir.
import qwen_ref as R
import numpy as np

# A ~140-token factual paragraph (deterministic). raw completion (no chat template).
TEXT = (
    "The Zynq UltraScale+ MPSoC integrates a quad-core Arm Cortex-A53 application processor, a "
    "dual-core Cortex-R5 real-time processor, and a Mali-400 GPU alongside a large FPGA fabric. "
    "The processing system connects to the programmable logic through multiple AXI ports, including "
    "high-performance ports that reach the DDR memory controller. On the ZCU102 evaluation board the "
    "device is an XCZU9EG in an FFVB1156 package, paired with four gigabytes of DDR4 memory. Engineers "
    "program the fabric over JTAG and boot the processors from an SD card, QSPI flash, or JTAG. The "
    "capital of France is"
)
ids0 = R.bpe.encode(TEXT)
print("PROMPT_NTOK = %d" % len(ids0))
print("INPUT_IDS = %s" % ",".join(str(i) for i in ids0))

def gen8(n):                                   # greedy 8-token continuation of ids0[:n]
    seq = list(ids0[:n]); out = []
    for _ in range(8):
        t = int(np.argmax(R.forward(seq)[-1])); out.append(t); seq.append(t)
    return out

# length sweep — the board test's discriminators:
#   96 normal path / 97 first attention_a1 / 121 first A1.5 projection-tile / 139 full
print("\n-- length sweep goldens (serve_a15.ps1 $GOLD) --")
for n in (96, 97, 100, 110, 121, 139):
    print("  %3d = %s" % (n, ",".join(str(x) for x in gen8(n))))

logits = R.forward(ids0)[-1]
top = np.argsort(logits)[::-1][:5]
print("\nFIRST_ARGMAX = %d  %r" % (int(top[0]), R.bpe.decode([int(top[0])])))
g = gen8(len(ids0))
print("GOLDEN_GEN8 = %s" % ",".join(str(i) for i in g))
print("GOLDEN_TEXT = %r" % R.bpe.decode(g))
