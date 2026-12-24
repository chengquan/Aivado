#!/usr/bin/env python3
"""rsz_mutate.py <仓库根> <输出目录> <变异名> —— 位宽转换器对拍的反向对照(run_rsz_neg.sh 调用;formal/README.md §2.19 / §5.20):把 src/operator/common 拷到 <输出目录>/operator/common,
对 axi_width_resizer.v 做一处改动(每个变异必须恰好命中,否则报错退出),打印改动前后的那一行。
<输出目录> 当 SRCROOT 传给 formal/cosim/run_rsz.sh。

  OLDB     写响应只在 WB 态收:m_bready_o = (wr_state == WB)(两个分支)
  DNLEN    降宽:窄侧 AWLEN 少报一拍
  DNSLICE  降宽:吐窄拍时段号恒取 0
  DNSKID   降宽读(RD_PIPE=0):RREADY 不看输出寄存器能不能接
  DNSKID2  降宽读(RD_PIPE=1):同上
  DNFULL   降宽读(RD_PIPE=1):ARREADY 恒 1(不看队列满)
  DNRLAST  降宽读(RD_PIPE=0):给上游的 RLAST 恒 0
  UPSUB    升宽写:起始子格恒 0(不看地址)
  UPLEN    升宽写:宽侧 AWLEN 不加起始子格
  UPRSUB   升宽读:起始子格恒 0
  ---- 升宽读路的描述符队列(UP_RD_PIPE)----
  NONE      不改(正向对照)
  UPOVR     升宽读:当前宽拍还在用就收下一个宽拍(覆盖)
  UPSAMEID  升宽读:不同 ID 的读也叠加在途(下游乱序返回时数据错位;要 +reorder 的从机才抓得到)
  UPNEXTSUB 升宽读:队头出队时下一笔的起始子格取成 0
  UPQOVF    升宽读:最多在途笔数 5 > 队列深度 4(溢出)
  UPWACC   升宽写:宽拍没满就吐(sub 到顶的判断改成恒真)
  WEARLY   降宽写:WA 态也给 s_wready(W 可以抢在 AW 前面被收下)
  ---- 降宽拆段(2026-12-09)----
  SPLITB    中间段的 B 也交给上游
  SPLITADDR 第二段起地址不顺延
  OLDSPLIT  换回拆段之前的转换器(git d301d714)
"""
import io, os, shutil, sys

root, out, name = sys.argv[1], sys.argv[2], sys.argv[3]
src = os.path.join(root, "src", "operator", "common")
dst = os.path.join(out, "operator", "common")
if os.path.exists(out):
    shutil.rmtree(out)
shutil.copytree(src, dst)
p = os.path.join(dst, "axi", "axi_width_resizer.v")
s = io.open(p, encoding="utf-8").read()

M = {
    "OLDB": [("assign m_wlast_o = w_seg_last; assign m_bready_o = (wr_state == WB) && (!w_final || s_bready_i);",
              "assign m_wlast_o = w_seg_last; assign m_bready_o = (wr_state == WB);"),
             ("assign m_wlast_o = (wr_state == WEMIT) && w_last_narrow; assign m_bready_o = (wr_state == WB) && s_bready_i;",
              "assign m_wlast_o = (wr_state == WEMIT) && w_last_narrow; assign m_bready_o = (wr_state == WB);")],
    "DNLEN": [("assign m_awlen_o = w_cur[7:0] - 8'd1;", "assign m_awlen_o = w_cur[7:0] - 8'd2;")],
    #   拆段(2026-12-09):中间段的 B 也交给上游(上游多收 B,Z1);第二段起地址不顺延(写回第一段的地方,数据错)
    "SPLITB": [("assign s_bvalid_o = (wr_state == WB) && w_final && m_bvalid_i;", "assign s_bvalid_o = (wr_state == WB) && m_bvalid_i;")],
    "SPLITADDR": [("                        w_addr_base_q <= w_addr_base_q + SEG_BEATS * M_BYTES;\n", "")],
    "DNSLICE": [("assign m_wdata_o = w_data[w_sub*M_DW +: M_DW];", "assign m_wdata_o = w_data[0 +: M_DW];")],
    "DNSKID": [("assign m_rready_o = (rd_state == RD) && (r_sub != RATIO - 1 || rout_loadable);",
                "assign m_rready_o = (rd_state == RD);")],
    "DNSKID2": [("assign m_rready_o = arp_inflight && (r_sub != RATIO - 1 || rout_loadable);",
                 "assign m_rready_o = arp_inflight;")],
    "DNFULL": [("assign s_arready_o = !arp_full;", "assign s_arready_o = 1'b1;")],
    "DNRLAST": [("    assign s_rlast_o = rout_last; assign s_rvalid_o = rout_vld;\n\n    // DBG_PROBE:u_dma_wide",
                 "    assign s_rlast_o = 1'b0; assign s_rvalid_o = rout_vld;\n\n    // DBG_PROBE:u_dma_wide")],
    "UPSUB": [("                    w_sub <= w_start_sub_w;", "                    w_sub <= 0;")],
    "UPLEN": [("wire [15:0]      w_wide_beats = (w_total_narrow + {{(16-SUB_W){1'b0}}, w_start_sub_w} + RATIO[15:0] - 16'd1) >> SUB_W;",
               "wire [15:0]      w_wide_beats = (w_total_narrow + RATIO[15:0] - 16'd1) >> SUB_W;")],
    #   升宽读路走描述符队列,起始子格在两处装:队列空时收下 AR、唯一一笔出队的同一拍收下 AR。
    "UPRSUB": [("if (s_ar_hs && uq_cnt == 3'd0) begin r_sub <= r_start_sub_w; r_narrow_cnt <= 0; end",
                "if (s_ar_hs && uq_cnt == 3'd0) begin r_sub <= 0; r_narrow_cnt <= 0; end"),
               ("else if (s_ar_hs)   r_sub <= r_start_sub_w;", "else if (s_ar_hs)   r_sub <= 0;")],
    #   ---- 升宽读路的描述符队列 ----
    "NONE": [],   # 不改:正向对照(比如 +reorder 下真设计应当全部 PASS)
    "UPOVR": [("assign m_rready_o  = (uq_icnt != 3'd0) && (!r_data_vld || r_beat_done);",
               "assign m_rready_o  = (uq_icnt != 3'd0);")],                       # 宽拍还在用就收下一个(覆盖)
    "UPSAMEID": [("assign s_arready_o = (uq_cnt < UQ_MAX) && ((uq_cnt == 3'd0) || (s_arid_i == uq_id[uq_rp]));",
                  "assign s_arready_o = (uq_cnt < UQ_MAX);")],                    # 不同 ID 也叠加在途
    "UPNEXTSUB": [("if (uq_cnt > 3'd1)  r_sub <= uq_sub0[uq_rp1];",
                   "if (uq_cnt > 3'd1)  r_sub <= 0;")],                           # 换笔时下一笔的起始子格取错
    "UPQOVF": [("localparam integer UQ_MAX   = (UP_RD_PIPE != 0) ? 4 : 1;",
                "localparam integer UQ_MAX   = (UP_RD_PIPE != 0) ? 5 : 1;")],     # 队列满了还收(深度 4)
    "UPWACC": [("if ((w_sub == SUB_MAX) || s_wlast_i) wr_state <= WEMIT;", "if (1'b1 || s_wlast_i) wr_state <= WEMIT;")],
    "WEARLY": [("    assign s_wready_o = (wr_state == WLATCH);", "    assign s_wready_o = (wr_state == WLATCH) || (wr_state == WA);")],
}
#   OLDSPLIT:换回拆段之前的转换器(git 里 d301d714 那一版):折算超过 256 拍的突发截低 8 位 → 挂死 / 数据错。+ovf=1 下应当 FAIL
if name == "OLDSPLIT":
    import subprocess
    #   取法:RSZ_OLD_FILE(先在 Windows 那边 git show 出来的文件)→ 本机 git。WSL 里跑而工作树是 Windows 的 git worktree 时,
    #     .git 文件指的是 C:/… 的路径,WSL 的 git 认不出来,要走 RSZ_OLD_FILE。
    old = ""
    if os.environ.get("RSZ_OLD_FILE") and os.path.exists(os.environ["RSZ_OLD_FILE"]):
        old = io.open(os.environ["RSZ_OLD_FILE"], encoding="utf-8").read()
    if "narrow_arlen" not in old:
        old = subprocess.run(["git", "-C", root, "show", "d301d714:src/operator/common/axi/axi_width_resizer.v"],
                             capture_output=True, text=True, encoding="utf-8").stdout
    if "narrow_arlen" not in old:
        sys.exit("OLDSPLIT: 取不到拆段之前的转换器(给 RSZ_OLD_FILE,或在能认这个 git 仓库的地方跑)")
    io.open(p, "w", encoding="utf-8", newline="\n").write(old)
    sys.stdout.buffer.write("  - (拆段的转换器)\n  + (d301d714 那一版:不拆段)\n".encode("utf-8"))
    sys.exit(0)
if name not in M:
    sys.exit("unknown mutation " + name)
for old, new in M[name]:
    if s.count(old) != 1:
        sys.exit("mutation %s: pattern found %d times (need exactly 1): %r" % (name, s.count(old), old[:60]))
    s = s.replace(old, new)
    sys.stdout.buffer.write(("  - %s\n  + %s\n" % (old.strip()[:110], new.strip()[:110])).encode("utf-8"))
io.open(p, "w", encoding="utf-8", newline="\n").write(s)
