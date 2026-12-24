// common_fp_fim_alignment —— 对阶:每路 DW 位补码数算术右移各自的移位量(EXP_DW 位);移位量 ≥ DW 时结果直接取 0。纯组合。
//   算术右移对负数是向 −∞ 取整(另外五个子库对的是绝对值,逻辑右移,向 0 取整)。
//   由 common_fp_fim_pip2_processing 例化。
`include "TOP_defines.vh"

module common_fp_fim_alignment #(
    parameter TIN = 16,  // 路数
              DW  = 15 - 1 + 10,  // 每路补码数的位宽(已含保护位)
              EXP_DW = 5          // 移位量的位宽(= 指数位宽)
)(
    input  [DW*TIN-1:0]     dat_i,        // 每路 DW 位补码乘积,第 0 路在低位
    input  [EXP_DW*TIN-1:0] shift_num_i,  // 每路 EXP_DW 位右移量(来自指数比较)
    output [DW*TIN-1:0]     dat_o         // 每路算术右移 shift_num 位;移位量 ≥ DW 时为 0
);

wire signed [DW-1:0]     dat       [TIN-1 : 0];
wire        [EXP_DW-1:0] shift_num [TIN-1 : 0];
wire signed [DW-1:0]     dat_shift [TIN-1 : 0];
genvar i;
generate
    for (i = 0; i < TIN; i = i + 1) begin
        assign dat[i] = dat_i[DW*i +: DW];
        assign shift_num[i] = shift_num_i[EXP_DW*i +: EXP_DW];
    end
endgenerate

generate
    for (i = 0; i < TIN; i = i + 1) begin
        assign dat_o[DW*i +: DW] = dat_shift[i];
    end
endgenerate

generate
    for (i = 0; i < TIN; i = i + 1) begin
        assign dat_shift[i] = shift_num[i] >= DW ? 0 : dat[i] >>> shift_num[i];
    end
endgenerate

endmodule
