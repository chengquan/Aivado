`timescale 1ns/1ps
//=================================================================
// lean_elem_monitor —— 逐元素运算(ops/elem)的监视器:只读,用层次路径接到被测设计内部。
//   对应的定理:AivadoFormal/Credit.lean(信用数 = FIFO 深度 = 3,从不重装)、Elementwise.lean(ew_burst:A 突发 FIFO 的配对)。
//   由 tb_mvm_lean.v 在定义 LEAN_MVM_MON 时例化;有逐元素运算的活动时,结束打印一行 LEAN-MON elem: PASS / FAIL。
//
//   信用(B 一侧):
//     E1  credit_cnt + 在途(B 拍握手到结果进 FIFO,1 拍)+ 结果 FIFO 里的 = 3(每拍);
//     E2  结果进 fifo_cal_in 的那一拍它不满(它的 data_in_rdy 没有接)。
//   A 突发 FIFO(A 一侧不反压,靠「一个突发 ≤ 128 拍,且上一个 B 突发已经把它取空」):
//     A 拍从 MCIF 握手进来,先过查表垫片 elem_silu_shim(在 FIFO 之前;mode 3 查表、要几个周期,别的 mode 组合直通),再压进 FIFO。
//     A1  往 FIFO 里压的那一拍它不满;
//     A2  每个 A 突发开始时,垫片里和 FIFO 里都是空的(ew_burst 的前提);
//     A3  B 的每一拍握手时 FIFO 不空,而且这是本突发的第几拍 B,就已经弹出过几拍 A(第 k 拍 B 配第 k 拍 A);
//     A4  垫片不多出也不丢拍:压进 FIFO 的拍数从不超过从 MCIF 收进的拍数;不查表时两者每拍相等(直通)。
//=================================================================
`include "monitor_paths.vh"   // 层次路径都写在那个文件里:改实例名只改它,本文件不动
module lean_elem_monitor (input clk, input rst_n);
`define EWC `MP_ELEM
`define EWD `MP_ELEM_DAT2BUF
    localparam integer C = 3;

    wire        start = `EWD.start;
    wire        hs = `EWD.mcif2elem_rd_resp_vld & `EWD.mcif2elem_rd_resp_rdy;
    wire [1:0]  phase = `EWD.ab_phase;
    wire [6:0]  len_cnt = `EWD.len_cnt;
    wire [31:0] credit = `EWD.credit_cnt;
    wire        a_push = `EWD.fifo_data_in_vld;
    wire        a_rdy = `EWD.fifo_data_in_rdy;
    wire        a_vld = `EWD.fifo_data_out_vld;
    wire        a_pop = `EWD.fifo_data_out_vld & `EWD.b_hs;
    wire        push = `EWD.out_dat_vld;
    wire        rdy_out = `MP_ELEM_FIFO_CAL_IN.data_in_rdy;
    wire        pop = `EWC.credit_vld;
    wire        b_hs = hs && (phase == 1);
    wire        a_hs = hs && (phase == 0);
    wire        lut_en = `EWD.lut_en;

    integer infl = 0, fifo = 0, aocc = 0, shim = 0, popped = 0, nlut = 0;
    integer nE1 = 0, nE2 = 0, nA1 = 0, nA2 = 0, nA3 = 0, nA4 = 0;
    integer nstart = 0, nb = 0, na = 0, npush = 0, npop = 0, max_fifo = 0, max_aocc = 0, min_credit = 99, blocked = 0, nburst = 0;

    always @(posedge clk) if (rst_n) begin
        if (start) nstart = nstart + 1;
        if (credit + infl + fifo != C) nE1 = nE1 + 1;
        if (push) begin npush = npush + 1; if (!rdy_out) nE2 = nE2 + 1; end
        if (pop) npop = npop + 1;
        if (a_hs && len_cnt == 0) begin           // 一个 A 突发的第一拍
            nburst = nburst + 1;
            if (aocc != 0) nA2 = nA2 + 1;
            popped = 0;
        end
        if (a_push) begin
            na = na + 1;
            if (!a_rdy) nA1 = nA1 + 1;
        end
        if (b_hs) begin
            nb = nb + 1;
            if (!a_vld || popped != len_cnt) nA3 = nA3 + 1;
            if (lut_en) nlut = nlut + 1;
        end
        shim = shim + (a_hs ? 1 : 0) - (a_push ? 1 : 0);
        if (shim < 0 || (!lut_en && shim != 0)) nA4 = nA4 + 1;
        if (`EWD.working && phase == 1 && `EWD.mcif2elem_rd_resp_vld && credit == 0) blocked = blocked + 1;
        if (a_pop) popped = popped + 1;
        aocc = aocc + (a_hs ? 1 : 0) - (a_pop ? 1 : 0);
        infl = infl + (b_hs ? 1 : 0) - (push ? 1 : 0);
        fifo = fifo + (push ? 1 : 0) - (pop ? 1 : 0);
        if (fifo > max_fifo) max_fifo = fifo;
        if (aocc > max_aocc) max_aocc = aocc;
        if (credit < min_credit) min_credit = credit;
    end

    final if (nstart > 0) begin
        $display("LEAN-MON elem: ops=%0d bursts=%0d A-beats=%0d B-beats=%0d pushes=%0d pops=%0d | C=D=%0d | result fifo max=%0d min credit=%0d blocked-by-credit=%0d cycles | A fifo max=%0d (depth 128)",
                 nstart, nburst, na, nb, npush, npop, C, max_fifo, min_credit, blocked, max_aocc);
        $display("LEAN-MON elem: violations E1=%0d E2=%0d A1=%0d A2=%0d A3=%0d A4=%0d (B beats through the LUT shim: %0d)", nE1, nE2, nA1, nA2, nA3, nA4, nlut);
        if (nE1 == 0 && nE2 == 0 && nA1 == 0 && nA2 == 0 && nA3 == 0 && nA4 == 0 && na == nb && nb == npush && npush == npop && nb > 0)
             $display("LEAN-MON elem: PASS");
        else $display("LEAN-MON elem: FAIL");
    end
endmodule
