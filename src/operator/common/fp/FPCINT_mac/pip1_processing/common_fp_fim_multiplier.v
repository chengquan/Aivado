// common_fp_fim_multiplier —— 单路有符号乘法:DWa 位 × DWb 位 → DWa+DWb 位。纯组合;模块上挂了 (* use_dsp="yes" *)。
//   由 common_fp_fim_pip1_processing 逐路例化。(common_fp_ffm_multiplier / common_fp_ffm_21acc_multiplier 是多路并行的无符号乘法,与本模块结构不同。)
`include "TOP_defines.vh"
(*use_dsp="yes" *)
module common_fp_fim_multiplier #(
    parameter DWa = 10,  // a 的位宽(补码)
              DWb = 10   // b 的位宽(补码)
)(
    input signed  [DWa-1:0]     a,  // 有符号乘数(尾数)
    input signed  [DWb-1:0]     b,  // 有符号乘数(整数)
    output signed [DWa+DWb-1:0] r   // a × b,DWa+DWb 位补码,组合输出
);

assign r = a * b;

endmodule
