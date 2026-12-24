#!/usr/bin/env python3
"""i4dq_mutate.py <仓库根> <输出目录> <变异名> —— INT4 解压器握手监视器(lean_i4dq_monitor.v)的反向对照(run_i4dq_neg.sh 调用;formal/README.md §2.27 / §5.26):
把 src/operator 整个拷到 <输出目录>/operator,对 ops/gemm/dma/gemm_int4_dequant.v 做一处改动(必须恰好命中一次),打印改动。
<输出目录> 当 SRCROOT 传给 formal/cosim/run_i4dq.sh。每一个都应当让 LEAN-MON i4dq 或 TB-I4DQ 报 FAIL。

  SKIPSW   skid 里的新组首拍装进 hold 时不换 scale                  → 新组用旧 scale(Q1)
  DIRSW    hold 空时直接装进来的新组首拍不换 scale                   → Q1
  NGRP     skid 不记「新组首拍」                                   → Q1
  ONEPAIR  一个权重拍只吐一对(第一对吐完就停)                       → 少吐(TB / Q3)
  SOVER    scale 拍不看暂存位(新 scale 覆盖还没生效的那个)         → 一组用错 scale(Q1)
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
    "SKIPSW": ("                if (wt_next_ngrp) begin scale_reg <= scale_next; scale_next_vld <= 1'b0; end",
               "                if (1'b0) begin scale_reg <= scale_next; scale_next_vld <= 1'b0; end"),
    "DIRSW": ("                if (ngrp_pend & ~take_scale) begin", "                if (1'b0) begin"),
    "NGRP": ("wt_next_ngrp <= ngrp_pend;", "wt_next_ngrp <= 1'b0;"),
    "ONEPAIR": ("                if (emit == PIX_PER_BEAT - 2) emitting <= 1'b0;", "                emitting <= 1'b0;"),
    "SOVER": ("    wire take_scale = int4_en & in_vld &  in_is_scale & ~scale_next_vld;",
              "    wire take_scale = int4_en & in_vld &  in_is_scale;"),
}
if name not in M:
    sys.exit("unknown mutation " + name)
old, new = M[name]
p = os.path.join(dst, "ops", "gemm", "dma", "gemm_int4_dequant.v")
s = io.open(p, encoding="utf-8").read()
if s.count(old) != 1:
    sys.exit("mutation %s: pattern found %d times (need exactly 1): %r" % (name, s.count(old), old[:60]))
io.open(p, "w", encoding="utf-8", newline="\n").write(s.replace(old, new))
sys.stdout.buffer.write(("  - %s\n  + %s\n" % (old.strip()[:120], new.strip()[:120])).encode("utf-8"))
