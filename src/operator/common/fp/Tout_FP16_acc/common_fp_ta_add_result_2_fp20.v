// common_fp_ta_add_result_2_fp20 —— 把加法树的补码和打包成 FP20(纯组合)。
//   取绝对值 → common_fp_ta_lza 数前导零 → 左移规格化 → 取最高 1 之后的 13 位作尾数(截断)。
//   指数:exp = exp_max_i + (2−1) − zero_cnt + LOG2_TOUT + 16(exp_max_i 是带偏置 15 的 FP16 指数;16 = FP20 偏置 31 − 15)。
//   exp ≥ 63 → {s, 6'd62, 13 位全 1};exp ≤ 0 或和为 0 → {s, 19'd0}。overflow_o / underflow_o 只按 exp 算。
//   端口是旧式写法(端口名列表 + 模块体内声明)。
//   由 common_fp_fp16_tout_acc 例化。common_fp_tsa_add_result_2_fp20 是平方和用的另一份:不取绝对值,指数公式不同。
`include "TOP_defines.vh"

module common_fp_ta_add_result_2_fp20 #(parameter WIDTH = 11 + 1, GUARD_DW = 16,  // WIDTH:尾数含符号位的位宽;GUARD_DW:保护位数
    TOUT = 16, LOG2_TOUT = $clog2(TOUT))  // TOUT:路数;LOG2_TOUT:log2(TOUT)
(add_result_i, exp_max_i, FP20_o, overflow_o, underflow_o);

localparam OUT_WIDTH = WIDTH + GUARD_DW + LOG2_TOUT;

input      [OUT_WIDTH-1:0] add_result_i;  // 加法树输出的和,补码
input      [5-1:0]         exp_max_i;     // 最大指数(FP16 指数域,偏置 15),与和同拍

output reg [20-1:0]        FP20_o;        // 结果 FP20,组合输出
output reg                 overflow_o;    // 结果指数 ≥ 63,FP20_o 已饱和
output reg                 underflow_o;   // 结果指数 ≤ 0,FP20_o 已清零;和恰为 0 时也可能为 1

wire [OUT_WIDTH-1:0] inv_add_result = ~add_result_i[OUT_WIDTH-1 : 0];
wire [OUT_WIDTH-1:0] add_result = add_result_i[OUT_WIDTH-1] ? (inv_add_result + 1'b1) : add_result_i[OUT_WIDTH-1 : 0];  // add_result is pos
wire                 add_result_s = add_result_i[OUT_WIDTH-1];
wire                 all_zero;
wire [6-1:0]         zero_cnt;  //

reg                 sign;
reg [6+2-1:0]       exp;
reg [OUT_WIDTH-1:0] man;

always @(*)
begin
    sign = add_result_s;
    exp  = {3'd0, exp_max_i} + (8'd2 - 8'd1) - zero_cnt + LOG2_TOUT + 8'd16; //
    man  = add_result << zero_cnt;

    overflow_o   = $signed(exp) >= 63;
    underflow_o  = $signed(exp) <= 0;
    if (underflow_o | all_zero)
        FP20_o = {sign, 19'd0};
    else if (overflow_o)
        FP20_o = {sign, 6'd62, 13'b1_1111_1111_1111};
    else
        FP20_o = {sign, exp[6-1 : 0], man[OUT_WIDTH-2 -: 13]};
end

common_fp_ta_lza #(
    .WIDTH (WIDTH + GUARD_DW),
    .TOUT  (TOUT)
    )
u_lza (
    .add_result_i (add_result),
    .all_zero_o   (all_zero),
    .zero_cnt_o   (zero_cnt)
);
endmodule
