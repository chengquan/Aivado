// common_fp_ffm_alignment —— 对阶:每路 WIDTH 位无符号尾数逻辑右移各自的移位量(6 位),移出去的位丢弃。纯组合。
//   由 common_fp_ffm_pip2_processing 例化。
//   六个子库各有一份对阶模块,互不相同:移位量位宽(5 / 6 / EXP_DW)、路数怎么给(TOUT / TIN / 写死 21),
//   FPCINT_mac 那份是对补码做算术右移。
`include "TOP_defines.vh"

module common_fp_ffm_alignment #(
    parameter TOUT = 16,  // 路数
    parameter WIDTH     = 15 - 1 + 10)  // 每路尾数的位宽(无符号,已含保护位)
(
    input  [WIDTH*TOUT-1:0] dat_i,        // 每路 WIDTH 位无符号尾数,第 0 路在低位
    input  [6*TOUT-1:0]     shift_num_i,  // 每路 6 位右移量(来自指数比较)
    output [WIDTH*TOUT-1:0] dat_o         // 每路逻辑右移 shift_num 位,移出去的位丢弃
);

wire [WIDTH-1:0] dat       [TOUT-1 : 0];
wire [6-1:0]     shift_num [TOUT-1 : 0];
wire [WIDTH-1:0] dat_shift [TOUT-1 : 0];
genvar i;
generate
    for (i = 0; i < TOUT; i = i + 1) begin
        assign dat[i] = dat_i[WIDTH*i +: WIDTH];
        assign shift_num[i] = shift_num_i[6*i +: 6];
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
