`timescale 1ns/1ps
// directed test: img124's exact L0 ch0 values that FAILED on silicon (hw=3, golden=6).
module tb_req_directed;
    localparam IN_DW = 32, OUT_DW = 8, MULT_DW = 18, BIAS_DW = 16;
    reg signed [IN_DW-1:0] acc; reg [4:0] shift; reg relu, pc_mode;
    reg signed [MULT_DW-1:0] mult; reg signed [BIAS_DW-1:0] bias;
    wire signed [OUT_DW-1:0] q;
    common_core_requant #(.IN_DW(IN_DW), .OUT_DW(OUT_DW), .MULT_DW(MULT_DW), .BIAS_DW(BIAS_DW)) u(
        .acc_i   (acc),
        .shift   (shift),
        .relu    (relu),
        .pc_mode (pc_mode),
        .mult    (mult),
        .bias    (bias),
        .q_o     (q));
    initial begin
        pc_mode = 1; relu = 1;
        acc = 1231; mult = 84805; shift = 24; bias = 0;  // img124 L0 ch0 @(21,15): golden=6, silicon HW=3
        #1;
        $display("acc=%0d mult=%0d shift=%0d bias=%0d  => module q=%0d  (golden 6, silicon-HW 3)", acc, mult, shift, bias, q);
        // a few nearby cases
        acc=1231; mult=84805; shift=24; bias=0; #1 $display("  q=%0d", q);
        acc=615;  mult=84805; shift=24; bias=0; #1 $display("acc/2=615 -> q=%0d", q);
        $finish;
    end
endmodule
