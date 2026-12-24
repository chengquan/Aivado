// common_fp_ta_alignment —— 对阶:每路 WIDTH 位无符号尾数逻辑右移各自的移位量(5 位),移出去的位丢弃。纯组合。
//   由 common_fp_fp16_tout_acc 例化。common_fp_tsa_alignment 与它只差移位量位宽(6 位)。
`include "TOP_defines.vh"

module common_fp_ta_alignment #(
    parameter WIDTH = 15 - 1 + 10,  // 每路尾数的位宽(无符号,已含保护位)
    parameter TOUT      = 16)  // 路数
(
    input  [WIDTH*TOUT-1:0] dat_i,        // 每路 WIDTH 位无符号尾数,第 0 路在低位
    input  [5*TOUT-1:0]     shift_num_i,  // 每路 5 位右移量(来自指数比较)
    output [WIDTH*TOUT-1:0] dat_o         // 每路逻辑右移 shift_num 位,移出去的位丢弃
);

wire [WIDTH-1:0] dat       [TOUT-1 : 0];
wire [5-1:0]     shift_num     [TOUT-1 : 0];
wire [WIDTH-1:0] dat_shift [TOUT-1 : 0];
genvar i;
generate
    for (i = 0; i < TOUT; i = i + 1) begin
        assign dat[i] = dat_i[WIDTH*i +: WIDTH];
        assign shift_num[i] = shift_num_i[5*i   +: 5];
    end
endgenerate

generate
    for (i = 0; i < TOUT; i = i + 1) begin
        assign dat_o[WIDTH*i +: WIDTH] = dat_shift[i];
    end
endgenerate

generate
    for (i = 0; i < TOUT; i = i + 1) begin
        assign dat_shift[i] = dat[i] >> shift_num[i];
    end
endgenerate
endmodule
