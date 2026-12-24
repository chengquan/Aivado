// common_fp_fp20_ta_alignment —— 对阶:每路 DW 位无符号尾数逻辑右移各自的移位量(EXP_DW 位),移出去的位丢弃。纯组合。
//   由 common_fp_fp20_ta_pip1 例化。
`include "TOP_defines.vh"

module common_fp_fp20_ta_alignment #(
    parameter DW = 15 - 1 + 10,  // 每路尾数的位宽(无符号,已含保护位)
              EXP_DW = 6,      // 移位量的位宽(= 指数位宽)
              TOUT   = 16   // 混合档透传
)(
    input  [DW*TOUT-1:0]     dat_i,        // 每路 DW 位无符号尾数,第 0 路在低位
    input  [EXP_DW*TOUT-1:0] shift_num_i,  // 每路 EXP_DW 位右移量(来自指数比较)
    output [DW*TOUT-1:0]     dat_o         // 每路逻辑右移 shift_num 位,移出去的位丢弃
);

wire [DW-1:0]     dat       [TOUT-1 : 0];
wire [EXP_DW-1:0] shift_num [TOUT-1 : 0];
reg  [DW-1:0]     dat_shift [TOUT-1 : 0];
genvar i;
generate
    for (i = 0; i < TOUT; i = i + 1) begin
        assign dat[i] = dat_i[DW*i +: DW];
        assign shift_num[i] = shift_num_i[EXP_DW*i +: EXP_DW];
    end
endgenerate

generate
    for (i = 0; i < TOUT; i = i + 1) begin
        assign dat_o[DW*i +: DW] = dat_shift[i];
    end
endgenerate

always @(*)
    begin:shift
        integer j;
        for (j = 0; j < TOUT; j = j + 1) begin
            dat_shift[j] = dat[j] >> shift_num[j];
        end
    end
endmodule
