// common_fp_tree_pipe_reg —— 加法树层间的一级寄存器(DW 位,无复位、无使能)。
//   由各子库的加法树在需要打拍的层后面例化。
//   FP16FP16_mac、FP16FP16_mac_21ACC、FPCINT_mac、Tout_FP16_acc、Tout_FP16_square_acc 五个子库共用这一份。
//   Tout_FP20_acc 用自己的 common_fp_fp20_ta_tree_pipe_reg:多一个 rst_n 口,带异步复位。
module common_fp_tree_pipe_reg
#(
    parameter DW = 11)  // 寄存的位宽
(
    input               clk,  // 时钟
    input      [DW-1:0] D,    // 加法树某一层的输出
    output reg [DW-1:0] Q     // D 打 1 拍,不复位
);
always @(posedge clk)
        Q <= D;
endmodule
