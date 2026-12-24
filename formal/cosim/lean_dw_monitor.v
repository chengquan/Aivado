`timescale 1ns/1ps
//=================================================================
// lean_dw_monitor —— 深度可分卷积引擎(ops/dw/dw_engine.v)的监视器:只读,用层次路径接到被测设计内部。
//   由 tb_pool_lean.v 在定义 LEAN_DW_MON 时例化(被测设计是 dw_shell,引擎的实例名 u_eng)。
//
//     K1  skid FIFO 里的拍数 + 已发射还没出 MAC 的拍数 + 这一拍正在发射的 ≤ 8(formal/AivadoFormal/Depthwise.lean 的 dw_skid_inv);
//     K2  MAC 吐出一拍时 skid FIFO 没有满(8 拍);
//     K3  发射(comp_vld)之后正好 3 拍 MAC 吐出这一拍(发射数 = 吐出数,次序上每个吐出都对应 3 拍前的一次发射);
//     B1  计算侧正在算一行(C_WCMD / C_COMP)时,落进行缓冲的数据不落在窗口正在用的 K 个槽上(dw_slot_inj 说取数领先不超过 8 行时不会);
//     B2  窗口开算(rows_ready 之后进 C_WCMD)时,它要的 K 行都已经完整落地;
//     B3  发射每一个像素时,窗口的 K 个槽里放的正是第 win_base_row .. +K−1 行(用影子记每个槽现在是哪一行);
//     B4  一行开始往某个槽里落的时候,槽里原来那一行窗口已经用完了(行号 < win_base_row)。【只计数,不进判据】:
//         win_base_row 要等这一输出行写完才前进,而这一行的像素可能早就发射完了 —— 那之后被盖掉不影响结果;
//         真正算错的是 B3(发射时槽里不是该有的那一行)。B4 不为 0 而 B3 为 0 = 撞了槽、但时间上正好没碍事。
//   另外报:skid 最多几拍、在 MAC 里最多几拍、因为没有信用而没发射的拍数、读 / 写命令各几条。
//   结束时打一行 LEAN-MON dw: PASS / FAIL。
//=================================================================
`include "monitor_paths.vh"   // 层次路径都写在那个文件里:改实例名只改它,本文件不动
module lean_dw_monitor (input clk, input rst_n);
`ifdef LEAN_DWE_FUSE   // run_fuseq.sh:挂在融合外壳(tb_convdw_fuse)里的那个引擎
`define DWE `MP_FUSE_DW_ENG
`else
`define DWE `MP_DW_ENG
`endif
    wire        comp_vld  = `DWE.comp_vld;
    wire        mac_vld   = `DWE.mac_out_vld;
    wire [3:0]  skid_cnt  = `DWE.skid_cnt;
    wire [2:0]  inflight  = `DWE.inflight;
    wire [2:0]  cstate    = `DWE.comp_state;
    wire        lb_take   = `DWE.lb_take;
    wire [1:0]  fdest     = `DWE.fetch_dest;
    wire [2:0]  land_slot = `DWE.land_slot;
    wire [2:0]  row_head  = `DWE.row_head;
    wire        skid_room = `DWE.skid_room;
    wire [15:0] landed    = `DWE.landed_rows;
    wire [15:0] wbr       = `DWE.win_base_row;

    integer nK1 = 0, nK2 = 0, nK3 = 0, nB1 = 0, nB2 = 0, nB3 = 0, nB4 = 0;
    // 影子:每个槽里现在放的是第几行(−1 = 空);一行落完整时记下
    integer slot_row [0:7];
    integer first_b3_oy = -1, first_b3_ox = -1, first_b3_grp = -1, first_b3_ky = -1, first_b3_has = -1, first_b3_want = -1;
    integer first_b4_row = -1, first_b4_old = -1, first_b4_wbr = -1, first_b4_grp = -1;
    integer ky;
    integer dwtrace = 0, ntrace = 0;      // +dwtrace=<n>:每一行开始落的时候打一行(前 n 行),查行缓冲用
    initial if (!$value$plusargs("dwtrace=%d", dwtrace)) dwtrace = 0;
    integer n_launch = 0, n_out = 0, max_skid = 0, max_fly = 0, n_noroom = 0, n_rcmd = 0, n_wcmd = 0, n_start = 0;
    reg [2:0] sh = 0;                 // 发射的移位:3 拍之后应当吐出
    reg [2:0] pstate = 0;
    integer k;

    always @(posedge clk) begin
        if (!rst_n) begin sh = 0; pstate = 0; for (k = 0; k < 8; k = k + 1) slot_row[k] = -1; end
        else begin
            if (`DWE.start) n_start = n_start + 1;
            if ({28'd0, skid_cnt} + {29'd0, inflight} + {31'd0, comp_vld} > 8) nK1 = nK1 + 1;
            if (mac_vld && skid_cnt == 4'd8) nK2 = nK2 + 1;
            if (mac_vld != sh[2]) nK3 = nK3 + 1;
            sh = {sh[1:0], comp_vld};
            if (comp_vld) n_launch = n_launch + 1;
            if (mac_vld) n_out = n_out + 1;
            if (skid_cnt > max_skid) max_skid = skid_cnt;
            if (inflight > max_fly) max_fly = inflight;
            if (cstate == 3'd3 && !`DWE.wcmd_pend && `DWE.wr_chunk_launch_cnt != `DWE.wr_chunk_len && !skid_room) n_noroom = n_noroom + 1;
            if (lb_take && fdest == 2'd2 && (cstate == 3'd2 || cstate == 3'd3))
                for (k = 0; k < 3; k = k + 1)
                    if (land_slot == ((row_head + k[2:0]) & 3'd7)) nB1 = nB1 + 1;
            if (cstate == 3'd2 && pstate == 3'd1 && (landed - wbr) < 3) nB2 = nB2 + 1;
            // B3:发射一个像素时(comp_vld 那一拍,窗口的读地址在这一拍给出),窗口的 K 个槽里放的正是第 wbr .. wbr+K-1 行
            if (comp_vld)
                for (ky = 0; ky < 3; ky = ky + 1)
                    if (slot_row[(row_head + ky) & 7] != wbr + ky) begin
                        if (nB3 == 0) begin
                            first_b3_oy = `DWE.oy; first_b3_ox = `DWE.ox_d; first_b3_grp = `DWE.comp_grp; first_b3_ky = ky;
                            first_b3_has = slot_row[(row_head + ky) & 7]; first_b3_want = wbr + ky;
                        end
                        nB3 = nB3 + 1;
                    end
            // B4:一行开始往某个槽里落(这一行的第 0 列,或者一个 padding 行),而槽里原来那一行窗口还没用完(行号 ≥ wbr)
            if (dwtrace != 0 && fdest == 2'd2 && (`DWE.pad_adv || (lb_take && `DWE.land_col == 0)) && ntrace < dwtrace) begin
                ntrace = ntrace + 1;
                $display("DWTRACE grp=%0d land row=%0d slot=%0d pad=%0d | fetch_row=%0d nrow_req=%0d fstate=%0d | wbr=%0d oy=%0d cstate=%0d cred=%0d avail=%0d | old row in slot=%0d",
                         `DWE.fetch_grp, landed, land_slot, `DWE.pad_adv, `DWE.fetch_row, `DWE.nrow_req, `DWE.fetch_state, wbr, `DWE.oy, cstate, `DWE.cred_rows, `DWE.avail_rows, slot_row[land_slot]);
            end
            if (fdest != 2'd2) begin for (k = 0; k < 8; k = k + 1) slot_row[k] = -1; end
            else if (`DWE.pad_adv || (lb_take && `DWE.land_col == 0)) begin
                if (slot_row[land_slot] >= 0 && slot_row[land_slot] >= wbr && cstate != 3'd0) begin
                    if (nB4 == 0) begin first_b4_row = landed; first_b4_old = slot_row[land_slot]; first_b4_wbr = wbr; first_b4_grp = `DWE.fetch_grp; end
                    nB4 = nB4 + 1;
                end
                slot_row[land_slot] = -2;                 // 正在落,还不完整
            end
            if (fdest == 2'd2 && (`DWE.pad_adv || (lb_take && `DWE.land_col == `DWE.Win[6:0] - 1'b1))) slot_row[land_slot] = landed;
            if (`DWE.rd_req_vld && `DWE.rd_req_rdy) n_rcmd = n_rcmd + 1;
            if (`DWE.wcmd_pend && `DWE.wr_req_rdy) n_wcmd = n_wcmd + 1;
            pstate = cstate;
        end
    end

    final if (n_start > 0) begin
        $display("LEAN-MON dw: calls=%0d launches=%0d mac-out=%0d | skid max=%0d (depth 8) in-MAC max=%0d | cycles held back by the skid credit: %0d | read cmds=%0d write cmds=%0d",
                 n_start, n_launch, n_out, max_skid, max_fly, n_noroom, n_rcmd, n_wcmd);
        $display("LEAN-MON dw violations: K1=%0d K2=%0d K3=%0d B1=%0d B2=%0d B3=%0d B4=%0d", nK1, nK2, nK3, nB1, nB2, nB3, nB4);
        if (nB3 > 0) $display("LEAN-MON dw: first B3: group %0d output row %0d col %0d, window row ky=%0d: slot holds input row %0d, window wants row %0d",
                              first_b3_grp, first_b3_oy, first_b3_ox, first_b3_ky, first_b3_has, first_b3_want);
        if (nB4 > 0) $display("LEAN-MON dw: first B4: group %0d: input row %0d starts landing on the slot that still holds row %0d while the window base row is %0d",
                              first_b4_grp, first_b4_row, first_b4_old, first_b4_wbr);
        if (nK1 == 0 && nK2 == 0 && nK3 == 0 && nB1 == 0 && nB2 == 0 && nB3 == 0 && n_launch == n_out) begin
            if (nB4 > 0) $display("LEAN-MON dw: PASS (B4 > 0: a slot was overwritten early, but only after its row's last pixel had been launched)");
            else $display("LEAN-MON dw: PASS");
        end
        else $display("LEAN-MON dw: FAIL");
    end
endmodule
