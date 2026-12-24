// common_fp_comp2orig —— 补码(comp)转原码(orig):dat_o = |dat_i|,sign_o = dat_i 的符号位。纯组合。
//   由 common_fp_ffm_pip2_processing、common_fp_ffm_21acc_pip2_processing 例化,接在加法树后面。
//   FP16FP16_mac 与 FP16FP16_mac_21ACC 两个子库共用这一份。
//   FPCINT_mac 用自己的 common_fp_fim_comp2orig:取负的写法不同(-dat_i),功能相同。
module common_fp_comp2orig
#(
    parameter DW = 10  // dat_i / dat_o 的位宽
)
(
    input  [DW-1:0] dat_i,   // 加法树输出的和,DW 位补码
    output          sign_o,  // dat_i 的符号位,1 = 负
    output [DW-1:0] dat_o    // |dat_i|,DW 位无符号
);
assign dat_o = dat_i[DW-1] ? (~dat_i + 1'b1) : dat_i;
assign sign_o = dat_i[DW-1];
endmodule
