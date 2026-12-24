`timescale 1ns/1ps
//=================================================================
// lean_mcif_monitor —— 公共访存接口 common/mcif 的监视器(formal/README.md §2.16)。只读。文件末尾用 bind 挂到设计里【每一个】
//   mcif_wr_1w / mcif_rd_1r / mcif_rd_2r / mcif_rd_4r 实例上,所以哪个台带上这个文件,哪个台里所有的 MCIF 就都被看着
//   (池化也用 mcif_wr_1w / mcif_rd_1r,一起被看着)。每个实例结束时打一行,行首 LEAN-MON mcifw / mcifr,带层次路径。
//
// 写侧(lean_mcifw_monitor;对应 formal/AivadoFormal/Mcif.lean 的 mwStep / MwInv):
//     U1  使用方在一笔突发中间又发了命令包;U2 不在一笔中间时发了数据包 —— 定理的前提 (U);
//     D1  下游在某一笔 AW 握手之前就收了它的 W —— 定理的前提 (D);
//     WL  WLAST 与「按使用方发的命令数出来的最后一拍」不一致;CP 完成脉冲与「nonposted 那一笔的最后一拍」不一致;
//     LC  命令 FIFO 弹了而 AW 没有握手(丢一笔写;RTL 只在 AW 真握手时弹,这一条防回归);
//     UF  wlen FIFO 空的时候被弹、同拍又没有压(⚠ ②);EM wlen FIFO 的空标志与「AW 握手数 − WLAST 握手数 = 0」不一致;
//     另报 wlen FIFO 里最多几项(mw_safe:数据 FIFO 4 深、守 (U)(D) 时 ≤ 5;参数 WMAX,超过算 FAIL)。
//     数据 FIFO 8 深的实例(池化)wlen FIFO 能满到 8(这时 AW 停下,命令不会被弹掉),bind 时按 DAT_FIFO_DEPTH 给 WMAX = 8。
// 读侧(lean_mcifr_monitor,每个口一个):
//     CR  credit 计数器 ≠ 上限 −(已发 AR 的拍数 − 已归还的拍数);LN  AR 握手时 len ≥ credit;
//     SAT 归还时计数器已经在上限(多还的被饱和吃掉,只计数);另报在途(已发 AR、还没归还)最多几拍。
//     上限取复位后第一拍计数器的值(复位值 = 上限),不依赖宏。
//=================================================================
module lean_mcifw_monitor #(parameter PW = 300, parameter LW = 7, parameter integer WMAX = 5) (
    input clk, input rst_n,
    input req_vld, input req_rdy, input [PW-1:0] req_pkt, input complete,
    input awvalid, input awready,
    input wvalid, input wready, input wlast,
    input bvalid, input bready,
    input cmd_pop, input wlen_empty
);
    localparam QN = 256;
    reg [LW-1:0] q_len [0:QN-1];
    reg          q_np  [0:QN-1];
    integer q_wp = 0, q_rp = 0, q_n = 0;
    integer rem = 0, scnt = 0, occ = 0, occ_aw = 0, occ_wl = 0, n_rst = 0;
    reg     was_rst = 1;
    reg     mid = 0, exp_last = 0;
    integer n_cmd = 0, n_dat = 0, n_aw = 0, n_w = 0, n_wl = 0, n_b = 0, max_wlen = 0, max_q = 0;
    integer U1 = 0, U2 = 0, D1 = 0, WL = 0, CP = 0, LC = 0, UF = 0, EM = 0;
    wire          is_cmd  = req_pkt[PW-1];
    wire [LW-1:0] cmd_len = req_pkt[LW+31:32];
    wire          cmd_np  = req_pkt[LW+32];

    always @(posedge clk) begin
        if (!rst_n) begin
            // 复位(包括台在超时之后对被测设计的复位):影子和占用数清掉,累计的统计留着
            q_wp = 0; q_rp = 0; q_n = 0; rem = 0; scnt = 0; mid = 0; occ_aw = 0; occ_wl = 0;
            if (!was_rst) n_rst = n_rst + 1;
            was_rst = 1;
        end else begin
            was_rst = 0;
            // ---- AXI 一侧(看这一拍开始时的状态;这一拍刚收下的包最早下一拍才到 FIFO 出口)----
            occ = occ_aw - occ_wl;
            if ((occ == 0) != (wlen_empty === 1'b1)) EM = EM + 1;
            if (wvalid && wready) begin
                n_w = n_w + 1;
                if (!(occ > 0 || (awvalid && awready))) D1 = D1 + 1;
                if (q_n == 0) begin
                    U2 = U2 + 1;                          // 没有对应的命令
                    if (complete) CP = CP + 1;
                end else begin
                    exp_last = (scnt == q_len[q_rp]);
                    if (wlast !== exp_last) WL = WL + 1;
                    if (complete !== (exp_last && q_np[q_rp])) CP = CP + 1;
                    if (exp_last) begin q_rp = (q_rp + 1) % QN; q_n = q_n - 1; scnt = 0; end
                    else scnt = scnt + 1;
                end
                if (wlast) begin
                    if (occ == 0 && !(awvalid && awready)) UF = UF + 1;
                    n_wl = n_wl + 1; occ_wl = occ_wl + 1;
                end
            end else if (complete) CP = CP + 1;
            if (awvalid && awready) begin n_aw = n_aw + 1; occ_aw = occ_aw + 1; end
            if (cmd_pop && !(awvalid && awready)) LC = LC + 1;
            if (occ_aw - occ_wl > max_wlen) max_wlen = occ_aw - occ_wl;
            if (bvalid && bready) n_b = n_b + 1;
            // ---- 使用方一侧 ----
            if (req_vld && req_rdy) begin
                if (is_cmd) begin
                    n_cmd = n_cmd + 1;
                    if (mid) U1 = U1 + 1;
                    mid = 1; rem = cmd_len + 1;
                    q_len[q_wp] = cmd_len; q_np[q_wp] = cmd_np; q_wp = (q_wp + 1) % QN; q_n = q_n + 1;
                    if (q_n > max_q) max_q = q_n;
                end else begin
                    n_dat = n_dat + 1;
                    if (!mid) U2 = U2 + 1;
                    else begin rem = rem - 1; if (rem == 0) mid = 0; end
                end
            end
        end
    end

    final if (n_cmd > 0) begin
        $display("LEAN-MON mcifw %m: cmds=%0d data=%0d | AW=%0d W=%0d WLAST=%0d B=%0d | most in wlen FIFO %0d (depth 8), most bursts pending %0d | U1=%0d U2=%0d D1=%0d WL=%0d CP=%0d LC=%0d UF=%0d EM=%0d | left at end: %0d bursts, mid-burst %0d | DUT resets seen mid-run: %0d",
                 n_cmd, n_dat, n_aw, n_w, n_wl, n_b, max_wlen, max_q, U1, U2, D1, WL, CP, LC, UF, EM, q_n, mid, n_rst);
        if (U1 == 0 && U2 == 0 && D1 == 0 && WL == 0 && CP == 0 && LC == 0 && UF == 0 && EM == 0 && max_wlen <= WMAX) $display("LEAN-MON mcifw %m: PASS");
        else $display("LEAN-MON mcifw %m: FAIL");
    end
endmodule

module lean_mcifr_monitor #(parameter CW = 9, parameter LW = 7, parameter integer PORT = 0) (
    input clk, input rst_n,
    input [CW-1:0] credit, input ar_hs, input [LW-1:0] len, input pop, input resp_hs
);
    integer cmax = -1, issued = 0, returned = 0, recv = 0, n_ar = 0, max_out = 0, tot_issued = 0, tot_recv = 0, tot_ret = 0;
    integer CR = 0, LN = 0, SAT = 0, RX = 0;
    always @(posedge clk) begin
        if (!rst_n) begin cmax = -1; tot_issued = tot_issued + issued; tot_recv = tot_recv + recv; tot_ret = tot_ret + returned; issued = 0; returned = 0; recv = 0; end
        else begin
            if (cmax < 0) cmax = credit;
            if (credit != cmax - (issued - returned)) CR = CR + 1;
            if (ar_hs && !(len < credit)) LN = LN + 1;
            if (resp_hs) begin recv = recv + 1; if (recv > issued) RX = RX + 1; end
            if (pop) begin
                if (credit == cmax && !ar_hs) SAT = SAT + 1;       // 已经在上限:多还的这一个被饱和吃掉
                else returned = returned + 1;
            end
            if (ar_hs) begin issued = issued + len + 1; n_ar = n_ar + 1; end
            if (issued - returned > max_out) max_out = issued - returned;
        end
    end
    final if (n_ar > 0) begin
        $display("LEAN-MON mcifr %m: AR=%0d beats asked=%0d received=%0d credits returned=%0d | credit limit %0d, most outstanding %0d | CR=%0d LN=%0d RX=%0d SAT=%0d",
                 n_ar, tot_issued + issued, tot_recv + recv, tot_ret + returned, cmax, max_out, CR, LN, RX, SAT);
        if (CR == 0 && LN == 0 && RX == 0) $display("LEAN-MON mcifr %m: PASS");
        else $display("LEAN-MON mcifr %m: FAIL");
    end
endmodule

`ifndef LEAN_MCIF_NO_1W
bind mcif_wr_1w lean_mcifw_monitor #(.PW($bits(wr_req_pkt0)), .LW($bits(M_AXI_AWLEN)), .WMAX(DAT_FIFO_DEPTH >= 8 ? 8 : 5)) u_lean_mcifw (
    .clk(clk), .rst_n(rst_n), .req_vld(wr_req_vld0), .req_rdy(wr_req_rdy0), .req_pkt(wr_req_pkt0), .complete(wr_rsp_complete0),
    .awvalid(M_AXI_AWVALID), .awready(M_AXI_AWREADY), .wvalid(M_AXI_WVALID), .wready(M_AXI_WREADY), .wlast(M_AXI_WLAST),
    .bvalid(M_AXI_BVALID), .bready(M_AXI_BREADY),
    .cmd_pop(wr_cmd_fifo_0_data_out_vld & wr_cmd_fifo_0_data_out_rdy), .wlen_empty(wlen_nonposted_fifo_empty));
`endif

`define LEAN_MCIFR(N) lean_mcifr_monitor #(.CW($bits(port``N``_rd_credit_cnt)), .LW($bits(M_AXI_ARLEN)), .PORT(N)) u_lean_mcifr``N ( \
    .clk(clk), .rst_n(rst_n), .credit(port``N``_rd_credit_cnt), .ar_hs(rd_cmd_fifo_``N``_dout_vld & rd_cmd_fifo_``N``_dout_rdy), \
    .len(rd_cmd_fifo_``N``_dout[$bits(rd_cmd_fifo_``N``_dout)-1:64]), .pop(rd_fifo_pop``N), .resp_hs(rd_resp_vld``N & rd_resp_rdy``N))

`ifndef LEAN_MCIF_NO_1R
bind mcif_rd_1r `LEAN_MCIFR(0);
`endif
`ifndef LEAN_MCIF_NO_2R
bind mcif_rd_2r `LEAN_MCIFR(0);
bind mcif_rd_2r `LEAN_MCIFR(1);
`endif
`ifndef LEAN_MCIF_NO_4R
bind mcif_rd_4r `LEAN_MCIFR(0);
bind mcif_rd_4r `LEAN_MCIFR(1);
bind mcif_rd_4r `LEAN_MCIFR(2);
bind mcif_rd_4r `LEAN_MCIFR(3);
`endif

