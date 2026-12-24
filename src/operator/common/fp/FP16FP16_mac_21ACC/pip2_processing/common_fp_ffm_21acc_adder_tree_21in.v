// common_fp_ffm_21acc_adder_tree_21in —— 21 路 DW 位有符号数求和,输出 DW+$clog2(21) 位。从输入到 dat_o 共 4 级寄存器。
//   第 0..15 路  → common_fp_ffm_21acc_adder_tree_16in(4 层,每层打拍,4 拍);
//   第 16..19 路 → common_fp_ffm_21acc_adder_tree_4in(2 层,每层打拍,2 拍);
//   第 20 路     → 延迟 2 拍,与 4 路树的结果相加并寄存(第 3 拍),再延迟 1 拍(第 4 拍);
//   最后与 16 路树的结果组合相加。
//   由 common_fp_ffm_21acc_pip2_processing 例化。
`include "TOP_defines.vh"

module common_fp_ffm_21acc_adder_tree_21in
#(
    parameter DW = 20  // 每个加数的位宽(补码,含符号位)
)
(
    input                             clk,   // 时钟
    input         [21*DW-1:0]         dat,   // 每路 DW 位补码,第 0 路在低位
    output signed [DW+$clog2(21)-1:0] dat_o  // 21 路之和,补码;晚 4 拍
);

wire signed [DW+$clog2(16)-1:0] dat_o1;
common_fp_ffm_21acc_adder_tree_16in #(
    .DW (DW)
)u_ffm_21acc_adder_tree_16in(
    .clk   (clk),
    .dat   (dat[16*DW-1 : 0]),
    .dat_o (dat_o1)
);

wire signed [DW+$clog2(4)-1:0] dat_o2;
common_fp_ffm_21acc_adder_tree_4in #(
    .DW (DW)
)u_ffm_21acc_adder_tree_4in(
    .clk   (clk),
    .dat   (dat[20*DW-1 : 16*DW]),
    .dat_o (dat_o2)
);

wire signed [DW-1:0]             dat_20 = dat[21*DW-1 -: DW];
reg signed  [DW-1:0]             dat_20_dly2clk;
reg signed  [DW-1:0]             dat_20_dly1clk;
reg signed  [DW+$clog2(4)+1-1:0] dat_o3_dly1clk;
reg signed  [DW+$clog2(4)+1-1:0] dat_o3;
always @(posedge clk)
begin
    dat_20_dly1clk <= dat_20;
    dat_20_dly2clk <= dat_20_dly1clk;
    dat_o3         <= dat_20_dly2clk + dat_o2;
    dat_o3_dly1clk <= dat_o3;
end
assign dat_o = dat_o3_dly1clk + dat_o1;
endmodule
