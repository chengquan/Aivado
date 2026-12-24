// common_fp_ffm_multiplier —— TOUT 路并行的无符号乘法:DWa 位 × DWb 位 → DWa+DWb 位。纯组合;乘积数组挂了 (* use_dsp="yes" *)。
//   由 common_fp_ffm_pip1_processing 例化(11 × 11)。
`include "TOP_defines.vh"

module common_fp_ffm_multiplier #(
    parameter TOUT = 16,  // 路数
    parameter DWa  = 11,     // a 尾数位宽(无符号)
              DWb = 11       // b 尾数位宽(无符号)
)(
    input  [DWa*TOUT-1:0]       a_man_i,  // 每路 DWa 位无符号数,第 0 路在低位
    input  [DWb*TOUT-1:0]       b_man_i,  // 每路 DWb 位无符号数,第 0 路在低位
    output [(DWa+DWb)*TOUT-1:0] c_man_o   // 每路 DWa+DWb 位乘积 a×b,组合输出
);

wire [DWa-1:0] a_man [TOUT-1 : 0];
wire [DWb-1:0] b_man [TOUT-1 : 0];
(*use_dsp="yes" *)reg [(DWa+DWb)-1 : 0] c_man [TOUT-1 : 0];

genvar i;
generate
    for (i = 0 ; i < TOUT ; i = i + 1) begin
        assign a_man[i] = a_man_i[DWa*i +: DWa];
        assign b_man[i] = b_man_i[DWb*i +: DWb];
    end
endgenerate

generate
    for (i = 0 ; i < TOUT ; i = i + 1) begin
        assign c_man_o[(DWa+DWb)*i +: (DWa+DWb)] = c_man[i];
    end
endgenerate

integer j;
always @(*) begin
    for (j = 0 ; j < TOUT ; j = j + 1) begin
        c_man[j] = a_man[j] * b_man[j];
    end
end
endmodule
