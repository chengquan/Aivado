// common_fp_tsa_pip3 —— Tout_FP16_square_acc 第 3 级:对阶 + 加法树 + 打包。从输入到输出 LOG2_TOUT 拍。
//   common_fp_tsa_alignment 逻辑右移 → 高位补一个 0(平方非负,符号位恒 0)→ common_fp_tsa_adder_tree(LOG2_TOUT-1 拍)
//   → common_fp_tsa_add_result_2_fp20(组合)→ 寄存 1 拍。exp_max_i 经 TREE_DELAY 级延迟线与加法树的输出对齐。
//   由 common_fp_fp16_square_tout_acc 例化。rst_n 端口没有用到。
`include "TOP_defines.vh"

module common_fp_tsa_pip3
#(
    parameter GUARD_DW  = 14,           // 保护位数(顶层传 10)
    parameter TOUT      = 16,        // 路数
    parameter LOG2_TOUT = $clog2(TOUT)  // log2(TOUT);不要单独覆盖
)(
    input                               clk,          // 时钟
    input                               rst_n,        // 没有用到
    input      [5-1:0]                  exp_max_i,    // 未平方指数的最大值,来自 pip2
    input      [TOUT*6-1:0]             shift_num_i,  // 每路 6 位右移量,来自 pip2
    input      [TOUT*(22+GUARD_DW)-1:0] fract_i,      // 每路 22+GUARD_DW 位平方尾数(无符号)

    output reg [20-1:0]                 FP20_o,       // 平方和 FP20,符号恒 0;寄存
    output reg                          underflow_o,  // 结果指数 ≤ 0,FP20_o 已清零;寄存
    output reg                          overflow_o    // 结果指数 ≥ 63,FP20_o 已饱和;寄存
);

localparam TREE_DELAY = LOG2_TOUT - 1;

wire [TOUT*(22+GUARD_DW)-1:0] align_o;

common_fp_tsa_alignment #(
    .WIDTH (22 + GUARD_DW),
    .TOUT  (TOUT))
u_alignment(
    .dat_i       (fract_i),
    .shift_num_i (shift_num_i),
    .dat_o       (align_o)
);

integer k;
reg [TOUT*(22+1+GUARD_DW)-1:0] adder_tree_in;
always @(*)
begin
    for (k = 0; k < TOUT; k = k + 1) begin
        adder_tree_in[(22+1+GUARD_DW)*k +: (22+1+GUARD_DW)] = {1'b0,  align_o[(22+GUARD_DW)*k +: (22+GUARD_DW)]};
    end
end

wire [22+1+GUARD_DW+LOG2_TOUT-1:0] add_result;
common_fp_tsa_adder_tree #(
    .DW   (22 + 1 + GUARD_DW),
    .TOUT (TOUT))
u_tsa_adder_tree(
    .clk   (clk),
    .dat   (adder_tree_in),
    .dat_o (add_result)
);

reg  [5-1:0] exp_max_dly [TREE_DELAY-1 : 0];
wire [5-1:0] exp_max;
integer i;
always @(posedge clk)
begin
    exp_max_dly[0] <= exp_max_i;
    for (i = 0; i < TREE_DELAY - 1; i = i + 1) begin
        exp_max_dly[i+1] <= exp_max_dly[i];
    end
end

assign exp_max = exp_max_dly[TREE_DELAY-1];

wire [20-1:0] fp20;
wire          underflow, overflow;
common_fp_tsa_add_result_2_fp20 #(
    .WIDTH    (22 + 1),
    .GUARD_DW (GUARD_DW),
    .TOUT     (TOUT)
) u_tsa_add_result_2_fp20(
    .add_result_i (add_result),
    .exp_max_i    (exp_max),
    .FP20_o       (fp20),
    .underflow_o  (underflow),
    .overflow_o   (overflow)
);

always @(posedge clk)
begin
    FP20_o      <= fp20;
    underflow_o <= underflow;
    overflow_o  <= overflow;
end
endmodule
