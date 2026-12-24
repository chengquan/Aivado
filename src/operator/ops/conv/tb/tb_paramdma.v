`timescale 1ns/1ps
`include "CONV_defines.vh"
// tb_paramdma -- full param LOAD path: DRAM (modeled MCIF) -> conv_dma_param -> conv_buf_param.
//   Then read the parambuf back by rd_chout_base and check every group/lane == the packed golden.
module tb_paramdma;
    localparam TOUT = `Tout, LOG2_TOUT = $clog2(TOUT), log2_CH = `log2_CH;
    localparam MULT_DW = 18, BIAS_DW = 16, SHFT_DW = 5;
    localparam ROW_DW  = TOUT * (MULT_DW + BIAS_DW + SHFT_DW);  // 312
    localparam AXI_DW  = `I8_DAT_DW * TOUT * `Tb;               // 64
    localparam BEATS   = (ROW_DW + AXI_DW - 1) / AXI_DW;        // 5
    localparam ROW_PAD = BEATS * AXI_DW;                        // 320
    localparam GRP_AW  = log2_CH - LOG2_TOUT;
    localparam LBL     = `log2_AXI_BURST_LEN;
    localparam NG      = 20;                                    // 20 groups = 160 channels
    localparam PBASE   = 32'h4000_0000;

    reg clk = 0, rst_n = 0; always #5 clk = ~clk;

    // param generators (same as tb_parambuf)
    function [MULT_DW-1:0] MK_M; input integer g; input integer l; MK_M = (g * 37 + l * 5 + 1); endfunction
    function [BIAS_DW-1:0] MK_B; input integer g; input integer l; MK_B = (g * 11 + l * 3 + 2); endfunction
    function [SHFT_DW-1:0] MK_S; input integer g; input integer l; MK_S = ((g + l) % 20);    endfunction

    // ---- build DRAM beats: dram[g][b] = b-th 64-bit slice of group g's 320-bit row ----
    reg [ROW_PAD-1:0] rowmem [NG-1:0];
    reg [AXI_DW-1:0]  dram   [NG*BEATS-1:0];
    integer gg, ll, bb;
    reg [ROW_PAD-1:0] r;
    initial begin
        for (gg = 0; gg < NG; gg = gg + 1) begin
            r = {ROW_PAD{1'b0}};
            for (ll = 0; ll < TOUT; ll = ll + 1) begin
                r[ROW_DW-1 - (TOUT-1-ll)*MULT_DW -: MULT_DW]                    = MK_M(gg, ll);
                r[TOUT*BIAS_DW+TOUT*SHFT_DW-1 - (TOUT-1-ll)*BIAS_DW -: BIAS_DW] = MK_B(gg, ll);
                r[TOUT*SHFT_DW-1 - (TOUT-1-ll)*SHFT_DW -: SHFT_DW]              = MK_S(gg, ll);
            end
            rowmem[gg] = r;
            for (bb = 0; bb < BEATS; bb = bb + 1) dram[gg*BEATS+bb] = r[AXI_DW*bb +: AXI_DW];
        end
    end

    // ---- DUT wiring ----
    reg start; reg [GRP_AW-1:0] n_groups; reg [31:0] param_base;
    wire rd_req_vld; reg rd_req_rdy; wire [LBL+32+32-1:0] rd_req_pkt;
    reg rd_resp_vld; wire rd_resp_rdy; reg [AXI_DW-1:0] rd_resp_pkt;
    wire wr_vld; wire [GRP_AW-1:0] wr_group; wire [ROW_PAD-1:0] wr_row; wire dma_done;
    reg [log2_CH-1:0] rd_chout_base;
    wire [TOUT*MULT_DW-1:0] mult_g; wire [TOUT*BIAS_DW-1:0] bias_g; wire [TOUT*SHFT_DW-1:0] shift_g;

    conv_dma_param dma(.clk(clk), .rst_n(rst_n),
        .start       (start),
        .n_groups    (n_groups),
        .param_base  (param_base),
        .rd_req_vld  (rd_req_vld),
        .rd_req_rdy  (rd_req_rdy),
        .rd_req_pkt  (rd_req_pkt),
        .rd_resp_vld (rd_resp_vld),
        .rd_resp_rdy (rd_resp_rdy),
        .rd_resp_pkt (rd_resp_pkt),
        .wr_vld      (wr_vld),
        .wr_group    (wr_group),
        .wr_row      (wr_row),
        .done        (dma_done));

    conv_buf_param buf_i(.clk(clk),
        .wr_vld        (wr_vld),
        .wr_group      (wr_group),
        .wr_row        (wr_row[ROW_DW-1:0]),
        .rd_chout_base (rd_chout_base),
        .mult_g        (mult_g),
        .bias_g        (bias_g),
        .shift_g       (shift_g));

    // ---- MCIF model: accept one burst, serve BEATS beats in order, then ready again ----
    //   resp outputs are COMBINATIONAL functions of the (registered) state so mbeat and the
    //   presented beat never skew; only mbusy/mgrp/mbeat are registered.
    localparam BEAT_AW = $clog2(BEATS);
    reg mbusy; reg [GRP_AW-1:0] mgrp; reg [BEAT_AW:0] mbeat;
    wire [31:0] req_addr = rd_req_pkt[31:0];
    always @(*) begin
        rd_req_rdy  = ~mbusy;
        rd_resp_vld = mbusy;
        rd_resp_pkt = dram[mgrp*BEATS+mbeat];
    end
    always @(posedge clk or negedge rst_n)
        if (~rst_n) begin
            mbusy <= 0; mgrp <= 0; mbeat <= 0;
        end else begin
            if (!mbusy) begin
                if (rd_req_vld & rd_req_rdy) begin
                    mgrp <= req_addr / (ROW_PAD >> 3);  // group = addr / 40
                    mbeat <= 0; mbusy <= 1;
                end
            end else begin
                if (rd_resp_vld & rd_resp_rdy) begin  // beat consumed this cycle
                    if (mbeat == BEATS - 1) mbusy <= 0;
                    else                    mbeat <= mbeat + 1;
                end
            end
        end

    integer g, l, fails = 0, gseen = 0;
    reg [MULT_DW-1:0] em, hm; reg [BIAS_DW-1:0] eb, hb; reg [SHFT_DW-1:0] es, hs;
    initial begin
        start = 0; n_groups = NG; param_base = PBASE; rd_chout_base = 0;
        #12 rst_n = 1;
        @(posedge clk); #1 start = 1;
        @(posedge clk); #1 start = 0;
        // wait for the DMA to finish loading all groups
        wait (dma_done); @(posedge clk);
        repeat (6) @(posedge clk);  // drain
        // ---- read back the parambuf ----
        for (g = 0; g < NG; g = g + 1) begin
            rd_chout_base = g * TOUT;
            @(posedge clk); @(posedge clk); #1;
            for (l = 0; l < TOUT; l = l + 1) begin
                em = MK_M(g, l); eb = MK_B(g, l); es = MK_S(g, l);
                hm = mult_g[MULT_DW*l+:MULT_DW]; hb = bias_g[BIAS_DW*l+:BIAS_DW]; hs = shift_g[SHFT_DW*l+:SHFT_DW];
                if (hm !== em || hb !== eb || hs !== es) begin fails = fails + 1;
                    if(fails<=8) $display("MISMATCH g=%0d l=%0d m:%0d/%0d b:%0d/%0d s:%0d/%0d",g,l,hm,em,hb,eb,hs,es);
                end
            end
        end
        $display("==== PARAMDMA TB: groups=%0d beats/grp=%0d  fails=%0d ====", NG, BEATS, fails);
        if(fails==0) $display("RESULT: PASS (DRAM->DMA->parambuf load bit-exact)");
        else         $display("RESULT: FAIL");
        $finish;
    end
    // safety timeout
    initial begin #200000 $display("TIMEOUT"); $finish; end
endmodule
