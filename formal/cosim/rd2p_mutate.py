#!/usr/bin/env python3
"""rd2p_mutate.py <仓库根> <输出目录> <变异名> —— 拆路模块监视器(lean_rd2p_monitor.v)的反向对照(run_rd2p_neg.sh 调用,第五十六轮):
把 src/operator 和 src/soc 拷到 <输出目录>/,对 soc/axi_rd_2path.v 做一处改动(必须恰好命中一次)。每一个都应当让 LEAN-MON rd2p 报违例。

  NOSEL    sel 不翻:全部给第 0 条路                    → A1
  ARLEN0   第 0 条路的 arlen 写成上游的 len(少一半拍)   → A1
  HALF0    第 0 条路拼拍高低半颠倒                       → D1
  NORSV0   第 0 条路收笔时不预留                         → F2
  LAST     RLAST 早一拍                                  → D1
  NOORD    不看次序 FIFO 满                              → F2(在途超过 8 笔)
  HEAD     出口按「哪条路有数」选,不按次序 FIFO          → D1
  RRESP0   上游 RRESP 恒 OKAY(2026-12-09 之前的行为)     → R1(要注入读错误:run_rd2p_neg.sh 给 +rerr_path / +rerr_beat)
  RRESPLO  只看高半那拍的 RRESP,低半的错误丢掉          → R1(同上,注入落在低半)
"""
import io
import os
import shutil
import sys

root, out, name = sys.argv[1], sys.argv[2], sys.argv[3]
if os.path.exists(out):
    shutil.rmtree(out)
for d in ("operator", "soc"):
    shutil.copytree(os.path.join(root, "src", d), os.path.join(out, d))
M = {
    "NOSEL": ("if (ar_hs) sel_q <= ~sel_q;", "if (1'b0) sel_q <= ~sel_q;"),
    "ARLEN0": ("m0_arlen_q <= {s_arlen_i[6:0], 1'b1};", "m0_arlen_q <= s_arlen_i;"),
    "HALF0": (".data_in({wr0, m0_rdata_i, lo0_q})", ".data_in({wr0, lo0_q, m0_rdata_i})"),
    "NORSV0": ("free0_q <= free0_q - ((ar_hs & ~sel_q) ? need[LOG2_FIFO_DEPTH:0] : 0) + (pop0 ? 1 : 0);",
               "free0_q <= free0_q;"),
    "LAST": ("assign s_rlast_o  = (beat_q == head_len);", "assign s_rlast_o  = (beat_q + 8'd1 == head_len);"),
    "NOORD": ("assign s_arready_o = rst_n & ord_in_rdy & (sel_q ? slot1 : slot0);",
              "assign s_arready_o = rst_n & (sel_q ? slot1 : slot0);"),
    "HEAD": ("wire [513:0] hd   = head ? f1_dout : f0_dout;", "wire [513:0] hd   = f1_vld ? f1_dout : f0_dout;"),
    "RRESP0": ("assign s_rresp_o  = hd[513:512];", "assign s_rresp_o  = 2'b00;"),
    "RRESPLO": ("wire [  1:0] wr0 = (m0_rresp_i > lr0_q) ? m0_rresp_i : lr0_q;", "wire [  1:0] wr0 = m0_rresp_i;"),
}
if name not in M:
    sys.exit("unknown mutation " + name)
old, new = M[name]
p = os.path.join(out, "soc", "axi_rd_2path.v")
s = io.open(p, encoding="utf-8").read()
if s.count(old) != 1:
    sys.exit("mutation %s: pattern found %d times (need exactly 1): %r" % (name, s.count(old), old[:60]))
io.open(p, "w", encoding="utf-8", newline="\n").write(s.replace(old, new))
