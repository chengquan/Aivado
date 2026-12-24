// tb_i4dq —— INT4 权重解压器 gemm_int4_dequant 的握手单元台(run_i4dq.sh;formal/README.md §5.26)。
//   随机的输入流:一拍 scale 后面跟 1 ~ 40 个权重拍(交付的格式是 32 个;这里故意放宽,短组让 scale 常在上一组还在吐时就到),
//   上游 vld 随机、下游 rdy 随机(含长时间不收);拍和 scale 的内容随机。bind 上去的 lean_i4dq_monitor 按 Int4Flow.lean 的规格逐对比。
//   判据:TB-I4DQ: PASS(流发完、该吐的都吐了、没有卡死)+ LEAN-MON i4dq … PASS。
`timescale 1ns/1ps
module tb_i4dq;
    localparam TOUT = 16, AXI_DW = 256;
    reg clk = 0, rst_n = 0;
    always #5 clk = ~clk;
    reg               in_vld = 0, in_is_scale = 0, out_rdy = 0;
    reg  [AXI_DW-1:0] in_pkt = 0;
    wire              in_rdy, out_vld, out_vld2;
    wire [AXI_DW-1:0] out_pkt, out_pkt2;

    gemm_int4_dequant #(.TOUT(TOUT), .AXI_DW(AXI_DW)) dut (
        .clk(clk), .rst_n(rst_n), .int4_en(1'b1),
        .in_vld(in_vld), .in_rdy(in_rdy), .in_pkt(in_pkt), .in_is_scale(in_is_scale),
        .out_vld(out_vld), .out_rdy(out_rdy), .out_pkt(out_pkt), .out_vld2(out_vld2), .out_pkt2(out_pkt2));

    function [AXI_DW-1:0] rnd256(input integer x);
        integer k; begin for (k = 0; k < 8; k = k + 1) rnd256[32*k +: 32] = $urandom; end
    endfunction

    integer seed = 1, ngrp, g, k, nw, sent_w = 0, pairs = 0, wait_cnt, rdy_pct, vld_pct, phase;
    integer timeouts = 0;

    // 下游:按比例随机 rdy,隔一阵整段不收(压 skid)
    always @(negedge clk) begin
        phase = ($urandom % 200 < 20);   // 10% 的拍进入「整段不收」
        out_rdy <= phase ? 1'b0 : ($urandom % 100 < rdy_pct);
    end
    always @(posedge clk) if (rst_n && out_vld && out_rdy) pairs = pairs + 1;

    task send(input s, input [AXI_DW-1:0] p);
        begin
            // 随机空几拍再发
            while ($urandom % 100 >= vld_pct) @(negedge clk);
            in_vld = 1; in_is_scale = s; in_pkt = p;
            wait_cnt = 0;
            @(posedge clk);
            while (!in_rdy && wait_cnt <= 10000) begin
                @(posedge clk); wait_cnt = wait_cnt + 1;
            end
            if (wait_cnt > 10000) timeouts = timeouts + 1;
            @(negedge clk); in_vld = 0;
        end
    endtask

    initial begin
        if ($value$plusargs("seed=%d", seed)) ;
        k = $urandom(seed);
        rdy_pct = 30 + $urandom % 70;
        vld_pct = 30 + $urandom % 70;
        repeat (3) @(posedge clk); @(negedge clk); rst_n = 1;
        ngrp = 200;
        for (g = 0; g < ngrp; g = g + 1) begin
            send(1'b1, rnd256(0));
            nw = 1 + $urandom % 40;
            for (k = 0; k < nw; k = k + 1) begin send(1'b0, rnd256(0)); sent_w = sent_w + 1; end
        end
        // 等吐完
        wait_cnt = 0;
        while (pairs < 2 * sent_w && wait_cnt < 100000) begin @(posedge clk); wait_cnt = wait_cnt + 1; end
        $display("TB-I4DQ: groups=%0d weight beats=%0d pairs=%0d (want %0d) rdy%%=%0d vld%%=%0d timeouts=%0d",
                 ngrp, sent_w, pairs, 2 * sent_w, rdy_pct, vld_pct, timeouts);
        if (pairs == 2 * sent_w && timeouts == 0) $display("TB-I4DQ: PASS"); else $display("TB-I4DQ: FAIL");
        $finish;
    end
endmodule
