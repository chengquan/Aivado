// common_fp_fp20_ta_acc2out —— Tout_FP20_acc 的最后一步:把加法树的补码和打包成浮点,输出寄存 1 拍。
//   取绝对值 → common_fp_fp20_ta_lza 数前导零 → 左移规格化 → 取最高 1 之后的若干位作尾数(截断)。
//   当前生效的是 `Tout_ACC_Out_Width_FP20 分支:exp = exp_max_i + 1 − zero_cnt + LOG2_TOUT(输入输出同为 FP20,没有偏置换算);
//   exp ≥ 63 → {s, 6'd62, 13'h1fff};exp ≤ 0 或和为 0 → {s, 19'd0}。overflow_o / underflow_o 只按 exp 算。
//   `Tout_ACC_Out_Width_FP16 / `Tout_ACC_Out_Width_BF16 两个分支对应的宏仓库里没有任何地方定义。
//   SIGNED_MAN_DW = 尾数 + 隐含位 + 符号位的位宽(FP20 时是 15)。参数默认值没有意义,common_fp_fp20_ta_pip2 例化时显式传参。
//   由 common_fp_fp20_ta_pip2 例化。
`include "TOP_defines.vh"

module common_fp_fp20_ta_acc2out #(
    parameter
              GUARD_DW = 10,             // 保护位数
              SIGNED_MAN_DW       = 10,  // 尾数 + 隐含位 + 符号位的位宽(FP20 = 15)
              EXP_DW   = 1,              // 指数位宽
              TOUT     = 16,          // 混合档透传
              LOG2_TOUT = $clog2(TOUT)   // log2(TOUT);不要单独覆盖
)(
    input                                             clk,           // 时钟
    input      [SIGNED_MAN_DW+GUARD_DW+LOG2_TOUT-1:0] add_result_i,  // 加法树输出的和,补码
    input      [EXP_DW-1:0]                           exp_max_i,     // 最大指数,与和同拍

`ifdef Tout_ACC_Out_Width_FP16
    output reg [16-1:0]                               result_o,      // FP16 输出;这个分支的宏仓库里没有定义
`elsif Tout_ACC_Out_Width_FP20
    output reg [20-1:0]                               result_o,      // 和的 FP20 {s[19], e[18:13], m[12:0]};寄存
`elsif Tout_ACC_Out_Width_BF16
    output reg [16-1:0]                               result_o,      // BF16 输出;这个分支的宏仓库里没有定义
`endif

    output reg                                        overflow_o,    // 结果指数 ≥ 63,result_o 已饱和;寄存
    output reg                                        underflow_o    // 结果指数 ≤ 0,result_o 已清零;和恰为 0 时也可能为 1
);

localparam ADD_DW    = GUARD_DW;
localparam OUT_WIDTH = SIGNED_MAN_DW + ADD_DW + LOG2_TOUT;

wire [OUT_WIDTH-1:0] inv_add_result = ~add_result_i[OUT_WIDTH-1 : 0];
wire [OUT_WIDTH-1:0] add_result = add_result_i[OUT_WIDTH-1] ? (inv_add_result + 1'b1) : add_result_i[OUT_WIDTH-1 : 0];  // add_result is pos
wire                 add_result_s = add_result_i[OUT_WIDTH-1];
wire                 all_zero;
wire [$clog2(SIGNED_MAN_DW+ADD_DW+LOG2_TOUT)-1:0] zero_cnt;  //

reg                 underflow, overflow;
reg                 sign;
reg [OUT_WIDTH-1:0] man;

`ifdef Tout_ACC_Out_Width_FP16
    reg [7-1:0]  exp;
    reg [16-1:0] result;
`elsif Tout_ACC_Out_Width_FP20
    reg [8-1:0]  exp;
    reg [20-1:0] result;
`elsif Tout_ACC_Out_Width_BF16
    reg [10-1:0] exp;
    reg [16-1:0] result;
`endif

`ifdef Tout_ACC_Out_Width_FP16
    always @(*)
    begin
        sign = add_result_s;
        exp  = exp_max_i  + 7'd1 - zero_cnt + LOG2_TOUT; //
        man  = add_result << zero_cnt;

        overflow  = $signed(exp) >= 31;
        underflow = $signed(exp) <= 0;
        if (underflow | all_zero)
            result = {sign, 15'd0};
        else if (overflow)
            result = {sign, 5'd30, 10'b11_1111_1111};
        else
            result = {sign, exp[5-1 : 0], man[OUT_WIDTH-2 -: 10]};
    end
`elsif Tout_ACC_Out_Width_FP20
    always @(*)
    begin
        sign = add_result_s;
        exp  = exp_max_i  + 8'd1 - zero_cnt + LOG2_TOUT; //
        man  = add_result << zero_cnt;

        overflow  = $signed(exp) >= 63;
        underflow = $signed(exp) <= 0;
        if (underflow | all_zero)
            result = {sign, 19'd0};
        else if (overflow)
            result = {sign, 6'd62, 13'h1fff};
        else
            result = {sign, exp[6-1 : 0], man[OUT_WIDTH-2 -: 13]};
    end
`elsif Tout_ACC_Out_Width_BF16
    always @(*)
    begin
        sign = add_result_s;
        exp  = exp_max_i + 7'd1 - zero_cnt + LOG2_TOUT; //
        man  = add_result << zero_cnt;

        overflow  = $signed(exp) >= $signed({2'b00, {EXP_DW{1'b1}}});
        underflow = $signed(exp) <= 0;
        if (underflow | all_zero)
            result = {sign, 15'd0};
        else if (overflow)
            result = {sign, 8'b1111_1110, 7'b1111_111};
        else
            result = {sign, exp[8-1 : 0], man[OUT_WIDTH-2 -: 7]};
    end
`endif

always @(posedge clk)
begin
    overflow_o  <= overflow;
    underflow_o <= underflow;
    result_o    <= result;
end

common_fp_fp20_ta_lza #(
    .WIDTH (SIGNED_MAN_DW + ADD_DW + LOG2_TOUT)
)
u_lza (
    .dat_i      (add_result),
    .all_zero_o (all_zero),
    .zero_cnt_o (zero_cnt)
);

endmodule
