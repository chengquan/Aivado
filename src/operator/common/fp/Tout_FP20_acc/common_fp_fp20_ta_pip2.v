// common_fp_fp20_ta_pip2 —— Tout_FP20_acc 第 2 级:加法树 + 打包。从输入到输出 LOG2_TOUT 拍。
//   common_fp_fp20_ta_adder_tree(`Tout_ACC_BUF_ADD_OUT = "111110" 时 LOG2_TOUT-1 拍,寄存器带异步复位)→ common_fp_fp20_ta_acc2out(寄存 1 拍)。
//   exp_max_i 经 TREE_DELAY = $clog2(TOUT)-1 级延迟线(无复位)与加法树的输出对齐。
//   参数默认值(DW = 1、EXP_DW = 1)没有意义,common_fp_fp20_tout_acc 例化时显式传参。
//   由 common_fp_fp20_tout_acc 例化。
`include "TOP_defines.vh"

module common_fp_fp20_ta_pip2#(
    parameter
              GUARD_DW = 10,            // 保护位数(顶层传宏,值 5)
              DW       = 1,             // 整个浮点数的位宽;默认 1 无意义,顶层传 20
              EXP_DW   = 1,             // 指数位宽;默认 1 无意义,顶层传 6
              TOUT     = 16,         // 混合档透传
              LOG2_TOUT = $clog2(TOUT)  // log2(TOUT);不要单独覆盖
)(
    input                                          clk,              // 时钟
    input                                          rst_n,            // 复位,低有效
    input  [EXP_DW-1:0]                            exp_max_i,        // 最大指数,来自 pip1(组合)
    input  [((DW-EXP_DW-1+1)+1+GUARD_DW)*TOUT-1:0] adder_tree_in_i,  // 每路补码尾数,来自 pip1(组合)

`ifdef Tout_ACC_Out_Width_FP16
    output [16-1:0]                                result_o,         // FP16 输出;这个分支的宏仓库里没有定义
`elsif Tout_ACC_Out_Width_FP20
    output [20-1:0]                                result_o,         // 和的 FP20 {s[19], e[18:13], m[12:0]};寄存
`elsif Tout_ACC_Out_Width_BF16
    output [16-1:0]                                result_o,         // BF16 输出;这个分支的宏仓库里没有定义
`endif

    output                                         overflow_o,       // 结果指数 ≥ 63,result_o 已饱和;寄存
    output                                         underflow_o       // 结果指数 ≤ 0,result_o 已清零;和恰为 0 时也可能为 1
);

localparam ADD_DW     = GUARD_DW;
localparam MAN_DW     = DW - EXP_DW - 1;
localparam TREE_DELAY = $clog2(TOUT) - 1;

integer i;
reg [EXP_DW-1:0] exp_max_dly [TREE_DELAY-1 : 0];
always @(posedge clk)
begin
    exp_max_dly[0] <= exp_max_i;
    for (i = 0; i < TREE_DELAY - 1; i = i + 1) begin
        exp_max_dly[i+1] <= exp_max_dly[i];
    end
end

wire [EXP_DW-1:0] exp_max = exp_max_dly[TREE_DELAY-1];

wire [(MAN_DW+1)+1+ADD_DW+LOG2_TOUT-1:0] add_result;
common_fp_fp20_ta_adder_tree #(
    .DW   ((MAN_DW + 1) + 1 + ADD_DW),
    .TOUT (TOUT)
)u_fp20_ta_adder_tree(
    .clk   (clk),
    .rst_n (rst_n),
    .dat   (adder_tree_in_i),
    .dat_o (add_result)
);

common_fp_fp20_ta_acc2out #(
    .GUARD_DW      (GUARD_DW),
    .SIGNED_MAN_DW (MAN_DW + 1 + 1),
    .EXP_DW        (EXP_DW),
    .TOUT          (TOUT)
)u_fp20_ta_acc2out(
    .clk          (clk),
    .exp_max_i    (exp_max),
    .add_result_i (add_result),
    .result_o     (result_o),
    .overflow_o   (overflow_o),
    .underflow_o  (underflow_o)
);

endmodule
