#!/usr/bin/env python3
"""dwfetch_mutate.py <仓库根> <输出目录> <变异名> —— 深度可分卷积读写命令监视器(lean_dwfetch_monitor.v)的反向对照(run_dwfetch_neg.sh 调用;formal/README.md §2.33 / §5.32):
把 src/operator 整个拷到 <输出目录>/operator,对 ops/dw/dw_engine.v 做一处改动(必须恰好命中一次)。每一个都应当让 LEAN-MON dwfetch 报 FAIL。

  INGRP   输入基址不加组步长                          → R2
  PARGRP  参数基址不加组步长                          → R2
  FROW    一笔取完 fetch_row 只加 1(不加 nrow_req)   → R2(合并的行又读一遍)
  SRCPY   读地址用含 padding 的行号                    → R2(Py ≠ 0)
  RPAGE   读不按 4 KB 页切                             → R1 / R3
  WPAGE   写不按 4 KB 页切                             → W1
  NPALL   每组最后一条写都标 nonposted                 → W3(多组)
  OUTGRP  输出基址不加组步长                          → W2
  BLCAP   读不封顶到 2^LOG2_BL 拍(只按页切,2026-12-10 之前的 RTL)   → R4(Tout 16,run_dwfetch_neg.sh 用 T=16 跑)
  WBLCAP  写不封顶到 2^LOG2_BL 拍                      → W5(Tout 16,集合 6 的一行输出 130 拍)
  (RPAGE / WPAGE 把页切和封顶一起去掉,在 Tout 32 上看的是页切。)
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
    "INGRP": ("in_base_g = in_base    + fetch_grp * ig_stride;", "in_base_g = in_base;"),
    "PARGRP": ("par_base_g = param_base + fetch_grp * pg_stride;", "par_base_g = param_base;"),
    "FROW": ("fetch_row  <= fetch_row + nrow_req;", "fetch_row  <= fetch_row + 1'b1;"),
    "SRCPY": ("rd_off   <= src_row * in_line_stride;", "rd_off   <= fetch_row * in_line_stride;"),
    "RPAGE": ("rd_len = (rd_rem < rd_room) ? rd_rem : rd_room;", "rd_len = rd_rem;"),
    "WPAGE": ("wr_len = (wr_rem < wr_room) ? wr_rem : wr_room;", "wr_len = wr_rem;"),
    "BLCAP": ("rd_room = (CAP_BURST && rd_beats_to_page > BURST_MAX) ? BURST_MAX : rd_beats_to_page;", "rd_room = rd_beats_to_page;"),
    "WBLCAP": ("wr_room = (CAP_BURST && wr_beats_to_page > BURST_MAX) ? BURST_MAX : wr_beats_to_page;", "wr_room = wr_beats_to_page;"),
    "NPALL": ("wcmd_np   <= (comp_grp == NG - 1) && ", "wcmd_np   <= "),
    "OUTGRP": ("out_base_g = out_base + comp_grp * og_stride;", "out_base_g = out_base;"),
}
if name not in M:
    sys.exit("unknown mutation " + name)
old, new = M[name]
p = os.path.join(dst, "ops", "dw", "dw_engine.v")
s = io.open(p, encoding="utf-8").read()
if s.count(old) != 1:
    sys.exit("mutation %s: pattern found %d times (need exactly 1): %r" % (name, s.count(old), old[:60]))
io.open(p, "w", encoding="utf-8", newline="\n").write(s.replace(old, new))
