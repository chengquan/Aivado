#!/usr/bin/env python3
"""cfetch_mutate.py <仓库根> <输出目录> <变异名> —— 卷积激活取数监视器(lean_cfetch_monitor.v)的反向对照(run_cfetch_neg.sh 调用;formal/README.md §2.28 / §5.27):
把 src/operator 整个拷到 <输出目录>/operator,对 ops/conv/fsm/conv_fsm_dat.v 做一处改动(必须恰好命中一次),打印改动。
<输出目录> 当 SRCROOT 传给 formal/cosim/run_convfp.sh。每一个都应当让 LEAN-MON cfetch 报 FAIL。

  RESTART  一个 tap 扫完不回条首(接着往后走)                         → F1
  ROWWRAP  到行尾的判断差一(wout == Wout 才换行)                      → F1
  LASTLEN  最后一条的长度按 T 算(不看 Hout_x_Wout 的余数)            → F1 / F2
  PADY     读的行号忘了减 Py                                          → F1
  KXKY     kx、ky 进位次序换了(ky 在内)                              → F1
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
    "RESTART": ("                    wout <= wout_stripe_start;\n                    hout <= hout_stripe_start;",
                "                    wout <= wout_next;\n                    hout <= hout_next;"),
    "ROWWRAP": ("    if (wout == Wout - 1)", "    if (wout == Wout)"),
    "LASTLEN": ("assign stripe_len_now = stripe_cnt_is_max_now ? (Hout_x_Wout[LOG2_TOUT-1:0] - 1) : (TOUT - 1);",
                "assign stripe_len_now = TOUT - 1;"),
    "PADY": ("assign rd_feature_hin = hout * Sy - Py + ky; // signed", "assign rd_feature_hin = hout * Sy + ky; // signed"),
    "KXKY": ("assign rd_feature_win = wout * Sx - Px + kx; // signed", "assign rd_feature_win = wout * Sx - Px + ky; // signed"),
}
if name not in M:
    sys.exit("unknown mutation " + name)
old, new = M[name]
p = os.path.join(dst, "ops", "conv", "fsm", "conv_fsm_dat.v")
s = io.open(p, encoding="utf-8").read()
if s.count(old) != 1:
    sys.exit("mutation %s: pattern found %d times (need exactly 1): %r" % (name, s.count(old), old[:60]))
io.open(p, "w", encoding="utf-8", newline="\n").write(s.replace(old, new))
sys.stdout.buffer.write(("  - %s\n  + %s\n" % (old.strip()[:120], new.strip()[:120])).encode("utf-8"))
