//=================================================================
// common_fp_fp16_square_tout_acc —— TOUT 个 FP16 的平方和,结果 FP20:FP20_o = Σ FP16_i[k]²(k = 0..TOUT-1),符号位恒 0。
//   子库 Tout_FP16_square_acc 的顶层(本子库的模块名前缀是 TSA_)。
//   被 ops/ln/stage1/ln_dat_sum_and_square.v 例化(那里 vld_o 和两个标志没有连)。
//
// 数格式
//   FP16(FP16_i,每路 16 位,第 0 路在低位):[15] 符号,[14:10] 指数(偏置 15),[9:0] 尾数。
//   FP20(FP20_o):[19] 符号,[18:13] 指数(偏置 31),[12:0] 尾数。
//   · 指数域为 0:隐含位取 0、指数按 1 算;指数域全 1 不做特殊处理。
//   · 截断,不舍入;指数 ≥ 63 → {0, 6'd62, 13 位全 1};指数 ≤ 0 或和为 0 → 全 0。
//
// 流水(vld_i → vld_o 共 TOTAL_DELAY = LOG2_TOUT+2 拍;TOUT = 4 / 8 / 16 / 32 → 4 / 5 / 6 / 7 拍)
//   common_fp_tsa_square_fp16   1 拍   解包,11 位尾数自乘得 22 位;指数原样送出(没有乘 2)
//   common_fp_tsa_pip2          1 拍   对未平方的指数求最大值和各路的差,差 ×2 才是平方之后的右移量;尾数右侧补 GUARD_DW = 10 个 0
//   common_fp_tsa_pip3          LOG2_TOUT 拍   对阶右移 → 加法树(LOG2_TOUT-1 拍)→ 打包成 FP20 → 寄存 1 拍
//   TREE_DELAY 是按 `Tout_SQUARE_ACC_BUF_ADD_OUT = "111110"(树内 LOG2_TOUT-1 拍)写死的,不跟着那个宏变。
//
// 握手:没有 ready / 使能,流水线每拍都在走。vld_i 只是把当拍的输入门成 0;vld_o 是 vld_i 打 TOTAL_DELAY 拍。
//   只有 vld 这条移位寄存器带(异步)复位。overflow_o / underflow_o 与 FP20_o 同拍。
//
// 参数 / 宏
//   TOUT / LOG2_TOUT   路数及其对数。common_fp_tsa_exp_compare_tout 只有 4 / 8 / 16 / 32 / 64 这几档。
//   `Tout_SQUARE_ACC_BUF_ADD_OUT   加法树哪几层后面打拍,见 common_fp_tsa_adder_tree.v。
//   输出固定是 FP20,没有选输出格式的宏。
//=================================================================
`include "TOP_defines.vh"

module common_fp_fp16_square_tout_acc #(
    parameter TOUT      = 16,        // 混合档:从上层透传(非全局宏),否则 matrix=16 时按全局8 截一半 lane
    parameter LOG2_TOUT = $clog2(TOUT)  // log2(TOUT);不要单独覆盖
)(
    input                clk,          // 时钟
    input                rst_n,        // 复位,低有效
    input                vld_i,        // 为 0 的那一拍把输入当 0 算
    input  [16*TOUT-1:0] FP16_i,       // TOUT 个 FP16,第 0 路在低位;符号位不用

    output [20-1:0]      FP20_o,       // Σ FP16_i²,FP20 {0, e[18:13] 偏置 31, m[12:0]}
    output               overflow_o,   // 结果指数 ≥ 63,输出已饱和;与输出同拍
    output               underflow_o,  // 结果指数 ≤ 0,输出已清零;和恰为 0 时也可能为 1
    output               vld_o         // vld_i 延迟 TOTAL_DELAY 拍,与 FP20_o 同拍
);

localparam GUARD_DW    = 10;
localparam TREE_DELAY  = LOG2_TOUT - 1;
localparam TOTAL_DELAY = 1 + 1 + TREE_DELAY + 1;

///pip1
wire [TOUT*5-1:0]  exp_p12;
wire [TOUT*22-1:0] fract_p12;

common_fp_tsa_square_fp16 #(
    .TOUT (TOUT)
) u_tsa_square_fp16(
    .clk     (clk),
    .vld_i   (vld_i),
    .fp16_i  (FP16_i),
    .exp_o   (exp_p12),
    .fract_o (fract_p12)
);

wire [5-1:0]                  exp_max_p23;
wire [TOUT*6-1:0]             shift_num_p23;
wire [TOUT*(22+GUARD_DW)-1:0] fract_p23;
///pip2
common_fp_tsa_pip2 #(
    .GUARD_DW (GUARD_DW),
    .TOUT     (TOUT)
) u_pip2
(
    .clk         (clk),
    .exp_i       (exp_p12),
    .fract_i     (fract_p12),

    .exp_max_o   (exp_max_p23),
    .shift_num_o (shift_num_p23),
    .fract_o     (fract_p23)
);

///pip3
common_fp_tsa_pip3 #(
    .GUARD_DW (GUARD_DW),
    .TOUT     (TOUT)
) u_pip3
(
    .clk         (clk),
    .rst_n       (rst_n),
    .exp_max_i   (exp_max_p23),
    .shift_num_i (shift_num_p23),
    .fract_i     (fract_p23),
    .FP20_o      (FP20_o),
    .underflow_o (underflow_o),
    .overflow_o  (overflow_o)
);

reg [TOTAL_DELAY-1:0] vld;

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

endmodule
