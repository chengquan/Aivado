`timescale 1ns/1ps
`include "CONV_defines.vh"
// tb_parambuf -- load G groups of DISTINCT per-lane params, then drive rd_chout_base across the
//   groups (as conv_fsm_wt would) and check the buffer returns THIS group's params on every lane.
//   Stimulus is applied #1 AFTER each clock edge (stable-before-sample) to avoid the classic
//   blocking-assign-to-clocked-signal race.
module tb_parambuf;
    localparam TOUT = `Tout, LOG2_TOUT = $clog2(TOUT), log2_CH = `log2_CH;
    localparam MULT_DW = 18, BIAS_DW = 16, SHFT_DW = 5;
    localparam ROW_DW = TOUT * (MULT_DW + BIAS_DW + SHFT_DW);
    localparam GRP_AW = log2_CH - LOG2_TOUT;
    localparam NG     = 24;  // 24 output groups = 192 channels

    reg clk = 0, rst_n = 0;
    reg wr_vld; reg [GRP_AW-1:0] wr_group; reg [ROW_DW-1:0] wr_row;
    reg [log2_CH-1:0] rd_chout_base;
    wire [TOUT*MULT_DW-1:0] mult_g; wire [TOUT*BIAS_DW-1:0] bias_g; wire [TOUT*SHFT_DW-1:0] shift_g;
    always #5 clk = ~clk;

    conv_buf_param u(.clk(clk),
        .wr_vld        (wr_vld),
        .wr_group      (wr_group),
        .wr_row        (wr_row),
        .rd_chout_base (rd_chout_base),
        .mult_g        (mult_g),
        .bias_g        (bias_g),
        .shift_g       (shift_g));

    // deterministic per-(group,lane) param generators
    function [MULT_DW-1:0] MK_M; input integer g; input integer l; MK_M = (g * 37 + l * 5 + 1); endfunction
    function [BIAS_DW-1:0] MK_B; input integer g; input integer l; MK_B = (g * 11 + l * 3 + 2); endfunction
    function [SHFT_DW-1:0] MK_S; input integer g; input integer l; MK_S = ((g + l) % 20);       endfunction

    integer g, l, fails = 0;
    reg [MULT_DW-1:0] em; reg [BIAS_DW-1:0] eb; reg [SHFT_DW-1:0] es;
    reg [MULT_DW-1:0] hm; reg [BIAS_DW-1:0] hb; reg [SHFT_DW-1:0] hs;
    initial begin
        wr_vld = 0; wr_group = 0; wr_row = 0; rd_chout_base = 0;
        #12 rst_n = 1;
        @(posedge clk); #1;
        // ---- LOAD: one group-row per beat; signals set #1 after edge, sampled at NEXT edge ----
        for (g = 0; g < NG; g = g + 1) begin
            for (l = 0; l < TOUT; l = l + 1) begin
                wr_row[ROW_DW-1 - (TOUT-1-l)*MULT_DW -: MULT_DW]                    = MK_M(g, l); // mult_g block
                wr_row[TOUT*BIAS_DW+TOUT*SHFT_DW-1 - (TOUT-1-l)*BIAS_DW -: BIAS_DW] = MK_B(g, l); // bias_g block
                wr_row[TOUT*SHFT_DW-1 - (TOUT-1-l)*SHFT_DW -: SHFT_DW]              = MK_S(g, l); // shift_g block
            end
            wr_group = g; wr_vld = 1;
            @(posedge clk); #1;         // this edge writes mem[g]<=wr_row (stable), then step off
        end
        wr_vld = 0;
        @(posedge clk); #1;
        // ---- READ: sweep rd_chout_base = 0,TOUT,2TOUT,... (as conv_fsm_wt increments per group) ----
        for (g = 0; g < NG; g = g + 1) begin
            rd_chout_base = g * TOUT;
            @(posedge clk); @(posedge clk); #1;   // 1-cyc BRAM read + settle
            for (l = 0; l < TOUT; l = l + 1) begin
                em = MK_M(g, l); eb = MK_B(g, l); es = MK_S(g, l);
                hm = mult_g [MULT_DW*l +: MULT_DW];
                hb = bias_g [BIAS_DW*l +: BIAS_DW];
                hs = shift_g[SHFT_DW*l +: SHFT_DW];
                if (hm !== em || hb !== eb || hs !== es) begin
                    fails = fails + 1;
                    if(fails<=8) $display("MISMATCH g=%0d l=%0d  m:%0d/%0d b:%0d/%0d s:%0d/%0d",
                        g, l, hm, em, hb, eb, hs, es);
                end
            end
        end
        $display("==== PARAMBUF TB: groups=%0d lanes=%0d  fails=%0d ====", NG, TOUT, fails);
        if(fails==0) $display("RESULT: PASS (per-group param delivery bit-exact)");
        else         $display("RESULT: FAIL");
        $finish;
    end
endmodule
