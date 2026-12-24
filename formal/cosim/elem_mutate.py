#!/usr/bin/env python3
"""elem_mutate.py <仓库根> <输出目录> <变异名> —— 逐元素部件 ELEM_VLA 对拍的反向对照(run_elem_vla_neg.sh 调用;formal/README.md §2.23 / §5.23):
把 src/operator 整个拷到 <输出目录>/operator,对 ops/elem/elem_dat2buf.v 做一处改动
(必须恰好命中一次),打印改动。<输出目录> 当 SRCROOT 传给 formal/cosim/run_elem.sh。

  M5A     mode 5 的加数用当拍的 A(应当是握手那一拍锁下来的 a_lane_d1)
  M7VLD   mode 7 的输出 vld 不多延一拍
  M4ONE   mode 4 的 1 + s 少了那个 1
  M6RELU  mode 6 不截负数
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
    "M5A": (": (elem_mode == 3'd7) ? {MAX_DAT_DW{1'b0}} : a_lane_d1;", ": (elem_mode == 3'd7) ? {MAX_DAT_DW{1'b0}} : a_lane[i];"),
    "M7VLD": ("wire mode_is_2cyc = (elem_mode == 3'd4) || (elem_mode == 3'd5) || (elem_mode == 3'd7);",
              "wire mode_is_2cyc = (elem_mode == 3'd4) || (elem_mode == 3'd5);"),
    "M4ONE": ("u_1ps (.clk(clk), .A(16'h3C00), .B(bc_s_lane), .out(one_plus_s));", "u_1ps (.clk(clk), .A(16'h0000), .B(bc_s_lane), .out(one_plus_s));"),
    "M6RELU": ("relu_out <= a_lane[i][MAX_DAT_DW-1] ? {MAX_DAT_DW{1'b0}} : a_lane[i];", "relu_out <= a_lane[i];"),
}
if name not in M:
    sys.exit("unknown mutation " + name)
old, new = M[name]
p = os.path.join(dst, "ops", "elem", "elem_dat2buf.v")
s = io.open(p, encoding="utf-8").read()
if s.count(old) != 1:
    sys.exit("mutation %s: pattern found %d times (need exactly 1): %r" % (name, s.count(old), old[:60]))
io.open(p, "w", encoding="utf-8", newline="\n").write(s.replace(old, new))
sys.stdout.buffer.write(("  - %s\n  + %s\n" % (old.strip()[:120], new.strip()[:120])).encode("utf-8"))
