// common_fp_tsa_pip2 —— Tout_FP16_square_acc 第 2 级(输出寄存 1 拍)。
//   common_fp_tsa_exp_compare_tout 对未平方的指数求最大值 exp_max_o 和各路到它的差;平方之后指数翻倍,
//   所以右移量 shift_num_o = 2 × 差(每路 6 位)。fract_o = 22 位平方尾数右侧补 GUARD_DW 个 0。
//   由 common_fp_fp16_square_tout_acc 例化。
`include "TOP_defines.vh"

module common_fp_tsa_pip2
#(
    parameter GUARD_DW = 13,    // 平方尾数右侧补的保护位数(顶层传 10)
    parameter TOUT     = 16  // 路数
)(
    input                               clk,          // 时钟
    input      [TOUT*5-1:0]             exp_i,        // 每路 5 位未平方的指数
    input      [TOUT*22-1:0]            fract_i,      // 每路 22 位平方尾数

    output reg [5-1:0]                  exp_max_o,    // 未平方指数的最大值;寄存
    output reg [TOUT*6-1:0]             shift_num_o,  // 每路 6 位右移量 = 2 ×(最大指数 − 该路指数);寄存
    output reg [TOUT*(22+GUARD_DW)-1:0] fract_o       // 每路 22+GUARD_DW 位:平方尾数右侧补 0;寄存
);
wire [5-1:0]                  exp_max;
wire [TOUT*5-1:0]             shift_num;
reg  [TOUT*(22+GUARD_DW)-1:0] fract;

common_fp_tsa_exp_compare_tout #(
    .WIDTH (5),
    .TOUT  (TOUT))
u_tsa_exp_compare_tout(
    .exp_i       (exp_i),
    .exp_max_o   (exp_max),
    .shift_num_o (shift_num)
);

integer i;
always @(*)
begin
    for (i = 0; i < TOUT; i = i + 1) begin
        fract[(22+GUARD_DW)*i +: (22+GUARD_DW)] = {fract_i[22*i +: 22], {GUARD_DW{1'b0}}}; //
    end
end

always @(posedge clk)
begin
    exp_max_o <= exp_max;
    fract_o   <= fract;
    for (i = 0; i < TOUT; i = i + 1) begin
        shift_num_o[i*6 +: 6] <= 2 * shift_num[i*5 +: 5];
    end
end

endmodule
