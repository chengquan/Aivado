// common_fp_fp20_ta_tree_pipe_reg —— 加法树层间的一级寄存器(DW 位),带异步复位(rst_n 低有效,复位值 0),无使能。
//   由 common_fp_fp20_ta_adder_tree 在需要打拍的层后面例化。
//   另外五个子库共用的 shared/common_fp_tree_pipe_reg 没有 rst_n 口、不复位,别的都一样。
module common_fp_fp20_ta_tree_pipe_reg
#(
    parameter DW = 11)  // 寄存的位宽
(
    input               clk,    // 时钟
    input               rst_n,  // 复位,低有效
    input      [DW-1:0] D,      // 加法树某一层的输出
    output reg [DW-1:0] Q       // D 打 1 拍,复位值 0
);
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        Q <= 'b0;
    else
        Q <= D;
endmodule
