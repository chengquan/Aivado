#!/usr/bin/env python3
"""poolrd_mutate.py <仓库根> <输出目录> <变异名> —— 池化读命令监视器(lean_poolrd_monitor.v)的反向对照(run_poolrd_neg.sh 调用;formal/README.md §2.31 / §5.30):
把 src/operator 整个拷到 <输出目录>/operator,对 ops/pool/pool_rdma.v 做一处改动(必须恰好命中一次)。每一个都应当让 LEAN-MON poolrd 报 FAIL。

  OVX     宽度 tile 的起始列忘了减重叠                 → P1
  HKYCLR  一个 tile 读完 h_ky 的偏移不清 0             → P1
  LEN15   一行最后一条突发也按 16 拍                    → P1
  CHSTR   通道组的偏移用行步长                          → P1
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
    "OVX": ("(split_w_cnt - 1) * (middle_width_in - overlap_x) + first_width_in - overlap_x)",
            "(split_w_cnt - 1) * (middle_width_in - overlap_x) + first_width_in)"),
    "HKYCLR": ("                h_ky_cnt <= 0;\n                h_ky_cnt_bias <= 0;", "                h_ky_cnt <= 0;\n                h_ky_cnt_bias <= h_ky_cnt_bias;"),
    "LEN15": ("wire [`POOL_log2AXI_BURST_LEN-1:0] cmd_len = w_burst_cnt_is_max_now ?", "wire [`POOL_log2AXI_BURST_LEN-1:0] cmd_len = 1'b0 ?"),
    "CHSTR": ("ch_cnt_bias <= ch_cnt_bias + feature_in_surface_stride_in;", "ch_cnt_bias <= ch_cnt_bias + feature_in_line_stride_in;"),
}
if name not in M:
    sys.exit("unknown mutation " + name)
old, new = M[name]
p = os.path.join(dst, "ops", "pool", "pool_rdma.v")
s = io.open(p, encoding="utf-8").read()
if s.count(old) != 1:
    sys.exit("mutation %s: pattern found %d times (need exactly 1): %r" % (name, s.count(old), old[:60]))
io.open(p, "w", encoding="utf-8", newline="\n").write(s.replace(old, new))
