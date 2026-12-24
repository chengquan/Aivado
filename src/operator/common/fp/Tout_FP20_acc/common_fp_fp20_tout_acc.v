//=================================================================
// common_fp_fp20_tout_acc —— TOUT 个 FP20 求和,结果 FP20:out = Σ dat_i[k](k = 0..TOUT-1)。
//   子库 Tout_FP20_acc 的顶层(本子库的模块名前缀是 FP20_TA_)。
//   被 ops/softmax/softmax_s1_top.v 例化(对各路 exp 的结果求和)。
//
// 数格式
//   dat_i:每路 1+EXP_DW+MAN_DW 位(默认 6 / 13,即 FP20:[19] 符号,[18:13] 指数偏置 31,[12:0] 尾数);第 0 路在低位。
//   out:FP20。输出的打包是按 6 / 13 写死的,不随 EXP_DW / MAN_DW 变。
//   · 指数域为 0:隐含位取 0、指数按 1 算;指数域全 1 不做特殊处理。
//   · 截断,不舍入;指数 ≥ 63 → {s, 6'd62, 13'h1fff};指数 ≤ 0 或和为 0 → {s, 19'd0}。
//   · 输入输出同格式,指数公式里没有偏置换算。
//
// 流水(vld_i → vld_o 共 TOTAL_DELAY = LOG2_TOUT 拍;TOUT = 4 / 8 / 16 / 32 → 2 / 3 / 4 / 5 拍)
//   common_fp_fp20_ta_pip1   组合   解包、指数比较、补保护位、对阶右移、原码转补码
//   common_fp_fp20_ta_pip2   LOG2_TOUT 拍   加法树(LOG2_TOUT-1 拍,寄存器带异步复位)→ common_fp_fp20_ta_acc2out(打包,寄存 1 拍)
//   从输入到加法树的第一级寄存器之间全是组合逻辑(解包 + 比较树 + 移位 + 第一层加法)。
//
// 握手:没有 ready / 使能,流水线每拍都在走。vld_i 只是把当拍的输入门成 0;vld_o 是 vld_i 打 TOTAL_DELAY 拍。
//   overflow_o / underflow_o 与 out 同拍。
//
// 参数 / 宏
//   TOUT / LOG2_TOUT   路数及其对数。common_fp_fp20_ta_exp_compare_tout 只有 4 / 8 / 16 / 32 / 64 这几档。
//   `Tout_ACC_ADD_R_DW          对阶前在尾数右侧补的保护位数(TOP_defines.vh 里是 5)。
//   `Tout_ACC_Out_Width_FP20    TOP_defines.vh 里定义的是这一个(common_fp_fp16_tout_acc 用的也是这个宏)。
//                               `Tout_ACC_Out_Width_FP16 / `Tout_ACC_Out_Width_BF16 两个分支对应的宏仓库里没有任何地方定义。
//   `Tout_ACC_BUF_ADD_OUT       加法树哪几层后面打拍,见 common_fp_fp20_ta_adder_tree.v。
//=================================================================
`include "TOP_defines.vh"

module common_fp_fp20_tout_acc #(
    parameter EXP_DW    = 6,            // 输入指数位宽(默认 6 = FP20)
    parameter MAN_DW    = 13,           // 输入尾数位宽(默认 13 = FP20)
    parameter TOUT      = 16,        // 混合档:从 softmax_s1_top 透传(非全局宏)
    parameter LOG2_TOUT = $clog2(TOUT)  // log2(TOUT);不要单独覆盖
)(
    input                               clk,          // 时钟
    input                               rst_n,        // 复位,低有效
    input                               vld_i,        // 为 0 的那一拍把输入当 0 算
    input  [(1+EXP_DW+MAN_DW)*TOUT-1:0] dat_i,        // TOUT 个浮点 {s, e[EXP_DW], m[MAN_DW]},第 0 路在低位
`ifdef Tout_ACC_Out_Width_FP16
    output [16-1:0]                     out,          // FP16 输出;这个分支的宏仓库里没有定义
`elsif Tout_ACC_Out_Width_FP20
    output [20-1:0]                     out,          // Σ dat_i,FP20 {s[19], e[18:13] 偏置 31, m[12:0]}
`elsif Tout_ACC_Out_Width_BF16
    output [16-1:0]                     out,          // BF16 输出;这个分支的宏仓库里没有定义
`endif
    output                              overflow_o,   // 结果指数 ≥ 63,输出已饱和;与输出同拍
    output                              underflow_o,  // 结果指数 ≤ 0,输出清成 {s, 0};和恰为 0 时也可能为 1
    output                              vld_o         // vld_i 延迟 LOG2_TOUT 拍,与 out 同拍
);

localparam DW = (1 + EXP_DW + MAN_DW);

localparam GUARD_DW    = `Tout_ACC_ADD_R_DW;  //
localparam ADD_DW      = GUARD_DW;
localparam TOTAL_DELAY = LOG2_TOUT;

reg  [TOTAL_DELAY-1:0] vld;
wire [EXP_DW-1:0]      exp_max;

integer i;
always @(posedge clk or negedge rst_n)
begin
    if (!rst_n)
        vld <= 'b0;
    else begin
        vld[0] <= vld_i;
        for (i = 0; i < TOTAL_DELAY - 1; i = i + 1) begin
            vld[i+1] <= vld[i];
        end
    end
end
assign vld_o = vld[TOTAL_DELAY-1];

wire [(MAN_DW+1+1+ADD_DW)*TOUT-1:0] adder_tree_in;
common_fp_fp20_ta_pip1 #(
    .GUARD_DW (GUARD_DW),
    .DW       (DW),
    .EXP_DW   (EXP_DW),
    .TOUT     (TOUT)
) u_fp20_ta_pip1(
    .vld_i           (vld_i),
    .dat_i           (dat_i),
    .exp_max_o       (exp_max),
    .adder_tree_in_o (adder_tree_in)
);

common_fp_fp20_ta_pip2 #(
    .GUARD_DW (GUARD_DW),
    .DW       (DW),
    .EXP_DW   (EXP_DW),
    .TOUT     (TOUT)
) u_fp20_ta_pip2(
    .clk             (clk),
    .rst_n           (rst_n),
    .exp_max_i       (exp_max),
    .adder_tree_in_i (adder_tree_in),
    .result_o        (out),
    .overflow_o      (overflow_o),
    .underflow_o     (underflow_o)
);
endmodule
