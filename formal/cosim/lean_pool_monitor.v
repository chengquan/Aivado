`timescale 1ns/1ps
//=================================================================
// lean_pool_monitor —— 池化算子(ops/pool)的监视器:只读,用层次路径接到被测设计内部。
//   由 tb_pool_lean.v 在定义 LEAN_POOL_MON 时例化。分三块:
//
//   1) ping-pong 缓冲写侧的握手(1D 一份、2D 一份,模块 lean_pp_lockstep):
//      把 formal/AivadoFormal/Pool.lean 的 ppStep(7 位状态)接在 RTL 旁边,用 RTL 的输入(上游 valid、读侧想不想读、
//      这一拍是不是一行 / 一个 tile 的最后一拍、这一次读是不是最后一次)逐拍推,再和 RTL 自己的状态比:
//        L0  模型的 wsel / m0 / m1 / rsel / 写使能 与 RTL 的 pingpong_wr_sel / 两个 wr_mode / pingpong_rd_sel / wr_dat_vld0/1 不同的拍数;
//        INV 不变式 ppInv 不成立的拍数(只数第一次丢数之前的);
//        V   「两个 wr_rdy 的或」≠「被选中那个的 wr_rdy」、却不是「最后一拍被收下的下一拍」的拍数(pp_rdy_mismatch 说应当是 0);
//      另外报告(是 RTL 的现象,不算监视器不通过):
//        drops   被握手、却没有写进任何缓冲的拍数(pp_drop_iff 说它只会发生在上面那种拍上);
//        hazard  「最后一拍被收下的下一拍」的拍数,其中上游有数据的拍数。
//   2) 三个深 8 的 FIFO(1D 计算级的输入、2D 入口、2D 计算级的输入):data_in_vld 时 FIFO 已满(这一拍数据被丢掉)的拍数,最大占用。
//   3) pool_2d_fsm 的计数器前进了、却没有发出读的拍数(它的推进条件用的是两个缓冲 rdy 的或)。
//
//   结束时:LEAN-MON pool: PASS = 两份 L0 / INV / V 都是 0(模型和 RTL 一致);
//           LEAN-MON pool events: 上面「报告」的那些数,全 0 时写 none。
//=================================================================
module lean_pp_lockstep (
    input clk, input rst_n,
    input vld, input rd, input wl, input rl,                 // 模型的输入(取自 RTL)
    input rtl_rdy, input rtl_wsel, input rtl_v0, input rtl_v1, input rtl_m0, input rtl_m1, input rtl_rsel,
    output integer nacc, output integer ndrop, output integer nhaz, output integer nhazvld,
    output integer nmis, output integer nV, output integer nL0, output integer nINV
);
    // 模型状态(Pool.lean 的 PP)
    reg wsel = 0, pv = 0, pb = 0, pl = 0, m0 = 1, m1 = 1, rsel = 0;
    reg acc, rlast, msel, mother, inv, nm0, nm1, rdy_or, dropped, mrdy;
`ifdef LEAN_POOL_FIX
    localparam FIX = 1;     // RTL 对上游的 ready = 被选中那个缓冲的 wr_rdy:模型用 ppStep 的 fix = true
`else
    localparam FIX = 0;
`endif
    initial begin nacc = 0; ndrop = 0; nhaz = 0; nhazvld = 0; nmis = 0; nV = 0; nL0 = 0; nINV = 0; dropped = 0; end

    always @(posedge clk) begin
        if (!rst_n) begin
            wsel = 0; pv = 0; pb = 0; pl = 0; m0 = 1; m1 = 1; rsel = 0; dropped = 0;
        end else begin
            // ---- 先比这一拍的状态 ----
            msel   = wsel ? m1 : m0;
            mother = wsel ? m0 : m1;
            mrdy   = FIX ? msel : (m0 | m1);
            if (wsel !== rtl_wsel || m0 !== rtl_m0 || m1 !== rtl_m1 || rsel !== rtl_rsel ||
                (pv & ~pb) !== rtl_v0 || (pv & pb) !== rtl_v1 || mrdy !== rtl_rdy) nL0 = nL0 + 1;
            // ppInv
            inv = (!pv || (pb ? m1 : m0)) && (!(pv && pl) || (pb == !wsel)) &&
                  ((pv && pl) ? (rsel == (msel ? !wsel : wsel))
                              : (msel ? (rsel == (mother ? wsel : !wsel)) : (!mother && (rsel == wsel))));
            if (!inv && !dropped) nINV = nINV + 1;
            rdy_or = rtl_m0 | rtl_m1;
            if (rdy_or != (rtl_wsel ? rtl_m1 : rtl_m0)) begin
                nmis = nmis + 1;
                if (!(pv && pl) && !dropped) nV = nV + 1;
            end
            if (pv && pl) begin nhaz = nhaz + 1; if (vld) nhazvld = nhazvld + 1; end
            if (vld && rtl_rdy) begin
                nacc = nacc + 1;
                if (!(rtl_wsel ? rtl_m1 : rtl_m0)) begin ndrop = ndrop + 1; dropped = 1; end
            end
            // ---- ppStep ----
            acc   = vld && mrdy;
            rlast = rd && !(rsel ? m1 : m0) && rl;
            nm0 = (rlast && (rsel == 1'b0)) ? 1'b1 : ((pv && (pb == 1'b0) && pl && m0) ? 1'b0 : m0);
            nm1 = (rlast && (rsel == 1'b1)) ? 1'b1 : ((pv && (pb == 1'b1) && pl && m1) ? 1'b0 : m1);
            pv = acc && msel;
            pb = wsel;
            pl = wl;
            if (acc && wl) wsel = !wsel;
            if (rlast) rsel = !rsel;
            m0 = nm0; m1 = nm1;
        end
    end
endmodule

module lean_fifo_watch (input clk, input rst_n, input in_vld, input in_rdy, input out_vld, input out_rdy,
                        output integer nover, output integer maxocc);
    integer occ = 0;
    initial begin nover = 0; maxocc = 0; end
    always @(posedge clk) begin
        if (!rst_n) occ = 0;
        else begin
            if (in_vld && !in_rdy) nover = nover + 1;
            occ = occ + ((in_vld && in_rdy) ? 1 : 0) - ((out_vld && out_rdy) ? 1 : 0);
            if (occ > maxocc) maxocc = occ;
        end
    end
endmodule

`include "monitor_paths.vh"   // 层次路径都写在那个文件里:改实例名只改它,本文件不动
module lean_pool_monitor (input clk, input rst_n);
`define PL1 `MP_POOL1D
`define PL2 `MP_POOL2D
    integer a_acc, a_drop, a_haz, a_hazv, a_mis, a_V, a_L0, a_INV;
    integer b_acc, b_drop, b_haz, b_hazv, b_mis, b_V, b_L0, b_INV;
    integer q1_over, q1_max, q2_over, q2_max, q3_over, q3_max;

    wire a_rsel = `MP_POOL1D_FSM.pingpong_rd_sel;
    wire a_rl = a_rsel ? (`MP_POOL1D_PP1.raddr_cnt == `MP_POOL1D_PP1.raddr_max - 1)
                       : (`MP_POOL1D_PP0.raddr_cnt == `MP_POOL1D_PP0.raddr_max - 1);
    lean_pp_lockstep u_pp1 (.clk(clk), .rst_n(rst_n),
        .vld(`MP_POOL1D_DAT2BUF.mcif2pool_rd_resp_vld), .rd(`MP_POOL1D_FSM.buf_rd_dat_vld),
        .wl(`MP_POOL1D_DAT2BUF.col_dat_cnt_is_max_now & `MP_POOL1D_DAT2BUF.col_burst_cnt_is_max_now), .rl(a_rl),
        .rtl_rdy(`MP_POOL1D_DAT2BUF.mcif2pool_rd_resp_rdy), .rtl_wsel(`MP_POOL1D_DAT2BUF.pingpong_wr_sel),
        .rtl_v0(`MP_POOL1D_DAT2BUF.wr_dat_vld0), .rtl_v1(`MP_POOL1D_DAT2BUF.wr_dat_vld1),
        .rtl_m0(`MP_POOL1D_PP0.wr_mode), .rtl_m1(`MP_POOL1D_PP1.wr_mode), .rtl_rsel(a_rsel),
        .nacc(a_acc), .ndrop(a_drop), .nhaz(a_haz), .nhazvld(a_hazv), .nmis(a_mis), .nV(a_V), .nL0(a_L0), .nINV(a_INV));

    wire b_rsel = `MP_POOL2D_FSM.pingpong_rd_sel;
    wire b_rl = b_rsel ? (`MP_POOL2D_PP1.raddr_cnt == `MP_POOL2D_PP1.raddr_max - 1)
                       : (`MP_POOL2D_PP0.raddr_cnt == `MP_POOL2D_PP0.raddr_max - 1);
    lean_pp_lockstep u_pp2 (.clk(clk), .rst_n(rst_n),
        .vld(`MP_POOL2D_DAT2BUF.pool_2D_in_vld), .rd(`MP_POOL2D_FSM.buf_rd_dat_vld),
        .wl(`MP_POOL2D_DAT2BUF.out_w_per_split_cnt_is_max_now & `MP_POOL2D_DAT2BUF.h_ky_cnt_is_max_now), .rl(b_rl),
        .rtl_rdy(`MP_POOL2D_DAT2BUF.pool_2D_in_rdy), .rtl_wsel(`MP_POOL2D_DAT2BUF.pingpong_wr_sel),
        .rtl_v0(`MP_POOL2D_DAT2BUF.wr_dat_vld0), .rtl_v1(`MP_POOL2D_DAT2BUF.wr_dat_vld1),
        .rtl_m0(`MP_POOL2D_PP0.wr_mode), .rtl_m1(`MP_POOL2D_PP1.wr_mode), .rtl_rsel(b_rsel),
        .nacc(b_acc), .ndrop(b_drop), .nhaz(b_haz), .nhazvld(b_hazv), .nmis(b_mis), .nV(b_V), .nL0(b_L0), .nINV(b_INV));

    lean_fifo_watch u_q1 (.clk(clk), .rst_n(rst_n),
        .in_vld(`MP_POOL1D_CAL_FIFO.data_in_vld), .in_rdy(`MP_POOL1D_CAL_FIFO.data_in_rdy),
        .out_vld(`MP_POOL1D_CAL_FIFO.data_out_vld), .out_rdy(`MP_POOL1D_CAL_FIFO.data_out_rdy),
        .nover(q1_over), .maxocc(q1_max));
    lean_fifo_watch u_q2 (.clk(clk), .rst_n(rst_n),
        .in_vld(`MP_POOL2D_OUT_FIFO.data_in_vld), .in_rdy(`MP_POOL2D_OUT_FIFO.data_in_rdy),
        .out_vld(`MP_POOL2D_OUT_FIFO.data_out_vld), .out_rdy(`MP_POOL2D_OUT_FIFO.data_out_rdy),
        .nover(q2_over), .maxocc(q2_max));
    lean_fifo_watch u_q3 (.clk(clk), .rst_n(rst_n),
        .in_vld(`MP_POOL2D_CAL_FIFO.data_in_vld), .in_rdy(`MP_POOL2D_CAL_FIFO.data_in_rdy),
        .out_vld(`MP_POOL2D_CAL_FIFO.data_out_vld), .out_rdy(`MP_POOL2D_CAL_FIFO.data_out_rdy),
        .nover(q3_over), .maxocc(q3_max));

    integer nH1 = 0;
    always @(posedge clk) if (rst_n) begin
        if (`MP_POOL2D_FSM.h_ky_cnt_will_update_now && !(`MP_POOL2D_FSM.buf_rd_dat_vld0 || `MP_POOL2D_FSM.buf_rd_dat_vld1)) nH1 = nH1 + 1;
    end

    final begin
        $display("LEAN-MON pool 1D: accepts=%0d | cycles right after a row's last beat: %0d (upstream valid in %0d of them) | drops=%0d | rdy-or != rdy-of-selected: %0d cycles (V=%0d outside those) | L0=%0d INV=%0d",
                 a_acc, a_haz, a_hazv, a_drop, a_mis, a_V, a_L0, a_INV);
        $display("LEAN-MON pool 2D: accepts=%0d | cycles right after a tile's last beat: %0d (upstream valid in %0d of them) | drops=%0d | rdy-or != rdy-of-selected: %0d cycles (V=%0d outside those) | L0=%0d INV=%0d",
                 b_acc, b_haz, b_hazv, b_drop, b_mis, b_V, b_L0, b_INV);
        $display("LEAN-MON pool fifo: 1D-calc-in dropped=%0d max=%0d | 2D-entry dropped=%0d max=%0d | 2D-calc-in dropped=%0d max=%0d (depth 8 each) | 2D fsm counted without a read: %0d",
                 q1_over, q1_max, q2_over, q2_max, q3_over, q3_max, nH1);
        if (a_L0 == 0 && a_INV == 0 && a_V == 0 && b_L0 == 0 && b_INV == 0 && b_V == 0) $display("LEAN-MON pool: PASS");
        else $display("LEAN-MON pool: FAIL");
        if (a_drop == 0 && b_drop == 0 && q1_over == 0 && q2_over == 0 && q3_over == 0 && nH1 == 0) $display("LEAN-MON pool events: none");
        else $display("LEAN-MON pool events: 1D-drops=%0d 2D-drops=%0d fifo-dropped=%0d/%0d/%0d fsm2D-count-without-read=%0d",
                      a_drop, b_drop, q1_over, q2_over, q3_over, nH1);
    end
endmodule
