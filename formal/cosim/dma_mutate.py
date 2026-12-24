#!/usr/bin/env python3
"""dma_mutate.py <仓库根> <输出目录> <变异名> —— 公共 DMA 地址循环监视器(lean_dma_monitor.v)的反向对照(run_dma_neg.sh 调用):
把 src/operator 整个拷到 <输出目录>/operator,对 common/dma/common_dma_nest.v 做一处改动(必须恰好命中一次),打印改动。
<输出目录> 当 SRCROOT 传给 formal/cosim/run_mvm.sh / run_elem.sh。每一个都应当让 LEAN-MON dma 报 FAIL。

  NOCLR    一层回 0 时 bias 不清(偏移带着上一行的累计)                          → E1
  CARRY    进位不看内层是否走了一步(外层只要内层到了最后一次就走)                → E1 / E2
  TAIL     一行最后一条的拍数 − 1 用错掩码(& BURST_LEN 而不是 & (BURST_LEN − 1)) → E4
  LASTALL  last_all 只看最外层                                                 → E2
  BRAD     突发层的最后一次按 W >> log2 BL 算(W 是 BL 的整数倍时多发一条)     → E2 / E3
"""
import io
import os
import shutil
import sys

root, out, name = sys.argv[1], sys.argv[2], sys.argv[3]
src = os.path.join(root, "src", "operator")
dst = os.path.join(out, "operator")
if os.path.exists(out):
    shutil.rmtree(out)
shutil.copytree(src, dst)
M = {
    "NOCLR": ("                if (last[i]) begin\n                    cnt <= {CW{1'b0}};\n                    b   <= 32'd0;",
              "                if (last[i]) begin\n                    cnt <= {CW{1'b0}};\n                    b   <= b;"),
    "CARRY": ("assign carry[i+1]  = carry[i] & last[i];", "assign carry[i+1]  = last[i];"),
    "TAIL": ("wire [CW-1:0] w_tail   = w_minus1 & (BURST_LEN - 1);", "wire [CW-1:0] w_tail   = w_minus1 & BURST_LEN;"),
    "LASTALL": ("assign last_all = &last;", "assign last_all = last[NLVL-1];"),
    "BRAD": ("((n_i - 1'b1) >> LOG2_BURST)", "((n_i) >> LOG2_BURST)"),
}
if name not in M:
    sys.exit("unknown mutation " + name)
old, new = M[name]
p = os.path.join(dst, "common", "dma", "common_dma_nest.v")
s = io.open(p, encoding="utf-8").read()
if s.count(old) != 1:
    sys.exit("mutation %s: pattern found %d times (need exactly 1): %r" % (name, s.count(old), old[:60]))
io.open(p, "w", encoding="utf-8", newline="\n").write(s.replace(old, new))
sys.stdout.buffer.write(("  - %s\n  + %s\n" % (old.strip()[:120], new.strip()[:120])).encode("utf-8"))
