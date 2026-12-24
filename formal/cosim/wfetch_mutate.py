#!/usr/bin/env python3
"""wfetch_mutate.py <仓库根> <输出目录> <变异名> —— 卷积权重取数监视器(lean_wfetch_monitor.v)的反向对照(run_wfetch_neg.sh 调用;formal/README.md §2.29 / §5.28):
把 src/operator 整个拷到 <输出目录>/operator,对 ops/conv/fsm/conv_fsm_wt.v 做一处改动(必须恰好命中一次),打印改动。
<输出目录> 当 SRCROOT 传给 formal/cosim/run_convfp.sh。每一个都应当让 LEAN-MON wfetch 报 FAIL。

  NOREWIND  换条时地址不回 0(接着往后读)                  → W1
  LASTFULL  最后一组也按 T 个通道读                        → W1 / W2 / W3
  NOBIAS    组号前进时 chout_bias 不加 T(最后一组长度算错) → W1 / W2
  TAPS      tap 计数多走一步(Ky·Kx·C 个 tap 读成 + 1 个)    → W1 / W3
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
    "NOREWIND": ("                    addr <= addr_bias;", "                    addr <= addr + 1;"),
    "LASTFULL": ("assign max_num_of_chout_now = chout_is_max_now ? (chout_max_chan_in - chout_bias) : (TOUT - 1);",
                 "assign max_num_of_chout_now = TOUT - 1;"),
    "NOBIAS": ("                chout_bias <= chout_bias + TOUT;", "                chout_bias <= chout_bias;"),
    "TAPS": ("(KyKxCHin_div_Tin == Ky_mul_Kx_mul_CHin_div_Tin - 1)", "(KyKxCHin_div_Tin == Ky_mul_Kx_mul_CHin_div_Tin)"),
}
if name not in M:
    sys.exit("unknown mutation " + name)
old, new = M[name]
p = os.path.join(dst, "ops", "conv", "fsm", "conv_fsm_wt.v")
s = io.open(p, encoding="utf-8").read()
if s.count(old) != 1:
    sys.exit("mutation %s: pattern found %d times (need exactly 1): %r" % (name, s.count(old), old[:60]))
io.open(p, "w", encoding="utf-8", newline="\n").write(s.replace(old, new))
sys.stdout.buffer.write(("  - %s\n  + %s\n" % (old.strip()[:120], new.strip()[:120])).encode("utf-8"))
