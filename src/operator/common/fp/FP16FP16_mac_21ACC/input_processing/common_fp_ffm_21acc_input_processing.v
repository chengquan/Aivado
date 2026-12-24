// common_fp_ffm_21acc_input_processing —— FP16FP16_mac_21ACC 的输入解包(纯组合)。
//   与 common_fp_ffm_input_processing 相同,只是路数参数叫 ACC_NUM(默认 21;顶层例化时没有传参)。
//   指数域为 0:隐含位取 0、指数输出 1。vld_i=0 时所有输出清 0。
//   由 common_fp_fp16fp16_mac_21acc_top 例化。clk 端口没有用到。
`include "TOP_defines.vh"
module common_fp_ffm_21acc_input_processing#(
    parameter ACC_NUM = 21  // 路数;顶层例化时没传参,就是 21
)(
    input                   clk,       // 没有用到(本模块纯组合)

    input                   vld_i,     // 为 0 时所有输出清 0(这一拍贡献 0)
    input  [16*ACC_NUM-1:0] a_i,       // FP16
    input  [16*ACC_NUM-1:0] b_i,       // FP16

    output [5*ACC_NUM-1:0]  a_exp_o,   // 每路 5 位指数域(偏置 15);指数域为 0 时给 1
    output [ACC_NUM-1:0]    a_sign_o,  // 每路 a 的符号位
    output [11*ACC_NUM-1:0] a_man_o,   // 每路 11 位 {隐含位, 尾数[9:0]},原码

    output [5*ACC_NUM-1:0]  b_exp_o,   // 每路 5 位指数域(偏置 15);指数域为 0 时给 1
    output [ACC_NUM-1:0]    b_sign_o,  // 每路 b 的符号位
    output [11*ACC_NUM-1:0] b_man_o    // 每路 11 位 {隐含位, 尾数[9:0]},原码
);

wire [16-1:0] a      [ACC_NUM-1 : 0];
reg           a_hidden_bit[ACC_NUM-1 : 0];
reg  [5-1:0]  a_exp  [ACC_NUM-1 : 0];
reg           a_sign [ACC_NUM-1 : 0];
reg  [11-1:0] a_man  [ACC_NUM-1 : 0];

wire [16-1:0] b      [ACC_NUM-1 : 0];
reg           b_hidden_bit[ACC_NUM-1 : 0];
reg  [5-1:0]  b_exp  [ACC_NUM-1 : 0];
reg           b_sign [ACC_NUM-1 : 0];
reg  [11-1:0] b_man  [ACC_NUM-1 : 0];


genvar i, k;
generate
    for (i = 0; i < ACC_NUM; i = i + 1) begin
        assign a[i] = a_i[16*i +: 16];
        assign b[i] = b_i[16*i +: 16];
    end
endgenerate

generate
    for (k = 0; k < ACC_NUM; k = k + 1) begin
        assign a_man_o[11*k +: 11] = a_man[k];
        assign a_exp_o[5*k  +: 5] = a_exp[k];
        assign a_sign_o[1*k +: 1] = a_sign[k];
        assign b_man_o[11*k +: 11] = b_man[k];
        assign b_exp_o[5*k  +: 5] = b_exp[k];
        assign b_sign_o[1*k +: 1] = b_sign[k];
    end
endgenerate

integer j;
always @(*) begin
    for (j = 0; j < ACC_NUM; j = j + 1) begin
        a_hidden_bit[j] = |a[j][14 -: 5];
        b_hidden_bit[j] = |b[j][14 -: 5];
    end
end
always @(*)
    if (vld_i) begin
        for (j = 0; j < ACC_NUM; j = j + 1) begin
            a_exp [j] = a_hidden_bit[j] ? a[j][14 -: 5] : 1;
            a_sign[j] = a[j][15];
            a_man [j] = {a_hidden_bit[j], a[j][9 : 0]};
            b_exp [j] = b_hidden_bit[j] ? b[j][14 -: 5] : 1;
            b_sign[j] = b[j][15];
            b_man [j] = {b_hidden_bit[j], b[j][9 : 0]};
        end
    end
    else begin
        for (j = 0; j < ACC_NUM; j = j + 1) begin
            a_exp [j] = 'b0;
            a_sign[j] = 'b0;
            a_man [j] = 'b0;
            b_exp [j] = 'b0;
            b_sign[j] = 'b0;
            b_man [j] = 'b0;
        end
    end

endmodule
