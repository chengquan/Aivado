// common_fp_fp20_ta_orig2comp —— 原码(orig)转补码(comp):dat_o = sign_i ? −dat_i : dat_i,输出比输入多 1 位。纯组合。
//   由 common_fp_fp20_ta_pip1 逐路例化。
module common_fp_fp20_ta_orig2comp#(
    parameter DW = 10  // dat_i 的位宽
)(
    input  [DW-1:0] dat_i,   // 无符号尾数
    input           sign_i,  // 1 = 取负
    output [DW:0]   dat_o    // sign_i ? −dat_i : dat_i,DW+1 位补码
);

assign dat_o = sign_i ? -dat_i : dat_i;

endmodule
