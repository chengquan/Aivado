// common_fp_ffm_21acc_pip1_processing —— FP16FP16_mac_21ACC 第 1 级(输出寄存 1 拍)。
//   与 common_fp_ffm_pip1_processing 相同,只是路数写死成 21,指数比较直接例化 common_fp_ffm_21acc_exp_compare_21in:
//   指数相加(6 位)→ 最大值 exp_max_o 和各路右移量 shift_num_o;common_fp_ffm_21acc_multiplier 做 11×11 无符号尾数相乘。
//   由 common_fp_fp16fp16_mac_21acc_top 例化。
`include "TOP_defines.vh"

module common_fp_ffm_21acc_pip1_processing (
    input                  clk,          // 时钟

    input      [5*21-1:0]  a_exp_i,      // 每路 5 位 a 指数(偏置 15),来自解包
    input      [21-1:0]    a_sign_i,     // 每路 a 的符号位
    input      [11*21-1:0] a_man_i,      // 每路 11 位 a 尾数(含隐含位,原码)

    input      [5*21-1:0]  b_exp_i,      // 每路 5 位 b 指数(偏置 15),来自解包
    input      [21-1:0]    b_sign_i,     // 每路 b 的符号位
    input      [11*21-1:0] b_man_i,      // 每路 11 位 b 尾数(含隐含位,原码)

    output reg [6*21-1:0]  shift_num_o,  // 每路 6 位:最大指数和 − 该路指数和(对阶右移量)
    output reg [6-1:0]     exp_max_o,    // 各路 a、b 指数之和的最大值(带两份偏置 30)
    output reg [22*21-1:0] c_man_o,      // unsigned
    output reg [21-1:0]    c_sign_o      // 每路乘积的符号 = a 符号 ^ b 符号
);

wire [6-1:0]     exp_max;
wire [6*21-1:0]  shift_num;
wire [22*21-1:0] c_man;
wire [21-1:0]    c_sign;
wire [6*21-1:0]  exp_sum;

assign c_sign = a_sign_i ^ b_sign_i;

genvar i;
generate
    for (i = 0; i < 21; i = i + 1) begin
        assign exp_sum[6*i +: 6] = a_exp_i[5*i +: 5] + b_exp_i[5*i +: 5];
    end
endgenerate

always @(posedge clk)
begin
    exp_max_o   <= exp_max;
    shift_num_o <= shift_num;
    c_man_o     <= c_man;
    c_sign_o    <= c_sign;
end

common_fp_ffm_21acc_exp_compare_21in #(
    .WIDTH (6)
)u_ffm_21acc_exp_compare_21in
(
    .iexp     (exp_sum),
    .oexp_max (exp_max),
    .oshift   (shift_num)
);

common_fp_ffm_21acc_multiplier #(
    .DWa (11),
    .DWb (11)
)u_ffm_21acc_multiplier(
    .a_man_i (a_man_i),
    .b_man_i (b_man_i),
    .c_man_o (c_man)
);

endmodule
