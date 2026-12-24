#!/usr/bin/env python3
"""mxrd_mutate.py <仓库根> <输出目录> <变异名> —— MX 读 DMA 监视器(lean_mxrd_monitor.v)的反向对照(run_mxrd_neg.sh 调用;formal/README.md §2.26 / §5.25):
把 src/operator 整个拷到 <输出目录>/operator,对 ops/mx/mx_dma_rd.v 做一处改动(必须恰好命中一次),打印改动。
<输出目录> 当 SRCROOT 传给 formal/cosim/run_mx.sh。每一个都应当让 LEAN-MON mxrd 报 FAIL。

  PAGE    到 4 KB 边界的拍数少算一拍(127 − a[11:5]):多切一刀              → R1
  TSTRIDE 换 token 时不加 token 距(下一个 token 还从上一个的首地址读)      → R1
  GROUP   组满的判断差一(组里 ROWS + 1 个 token 才发权重流)               → R1(ROWS > 1)
  GSTRIDE 组距不是 32 时也按连续读                                        → R1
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
    "PAGE": (": 8'd128 - {1'b0, rq_addr[11:5]};", ": 8'd127 - {1'b0, rq_addr[11:5]};"),   # 256 位那一支(12-08 加了 512 位分支)
    "TSTRIDE": ("                rq_addr  <= rq_tbase + act_tstride;", "                rq_addr  <= rq_tbase;"),
    "GROUP": ("== ROWS - 1) | ~rq_more;", "== ROWS) | ~rq_more;"),
    "GSTRIDE": ("wire       rq_contig   = (rq_st == RQ_WT) | ((RD_DW == 256) & (act_gstride == 32'd32));", "wire       rq_contig   = 1'b1;"),
}
if name not in M:
    sys.exit("unknown mutation " + name)
old, new = M[name]
p = os.path.join(dst, "ops", "mx", "mx_dma_rd.v")
s = io.open(p, encoding="utf-8").read()
if s.count(old) != 1:
    sys.exit("mutation %s: pattern found %d times (need exactly 1): %r" % (name, s.count(old), old[:60]))
io.open(p, "w", encoding="utf-8", newline="\n").write(s.replace(old, new))
sys.stdout.buffer.write(("  - %s\n  + %s\n" % (old.strip()[:120], new.strip()[:120])).encode("utf-8"))
