//=================================================================
// common_fp_fp16_tout_acc —— TOUT 个 FP16 求和,结果 FP20:fp20_o = Σ fp16_i[k](k = 0..TOUT-1)。
//   子库 Tout_FP16_acc 的顶层(本子库的模块名前缀是 TA_)。
//   被 ops/chpool/chpool_dat2buf.v 和 ops/ln/stage1/ln_dat_sum_and_square.v 例化。
//
// 数格式
//   FP16(fp16_i,每路 16 位,第 0 路在低位):[15] 符号,[14:10] 指数(偏置 15),[9:0] 尾数。
//   FP20(fp20_o):[19] 符号,[18:13] 指数(偏置 31),[12:0] 尾数。
//   · 指数域为 0:隐含位取 0、指数按 1 算(次正规数照常参与运算);指数域全 1(Inf / NaN)不做特殊处理。
//   · 截断,不舍入:对阶右移移出去的位直接丢,规格化后取最高 1 之后的 13 位。
//   · 指数 ≥ 63 → {s, 6'd62, 13 位全 1};指数 ≤ 0 或和为 0 → {s, 19'd0}。
//
// 流水(vld_i → vld_o 共 TOTAL_DELAY = LOG2_TOUT+1 拍;TOUT = 4 / 8 / 16 / 32 → 3 / 4 / 5 / 6 拍)
//   1. 解包 + common_fp_ta_exp_compare_tout(组合)→ 寄存 1 拍;寄存的同时在 11 位尾数右侧补 GUARD_DW = 8 个 0
//   2. common_fp_ta_alignment 逻辑右移对阶 → 按符号转成补码 → common_fp_ta_adder_tree(TREE_DELAY = LOG2_TOUT-1 拍)
//      → common_fp_ta_add_result_2_fp20(组合:取绝对值、数前导零、算指数、饱和)→ 寄存 1 拍
//   最大指数经 1 + TREE_DELAY 拍与加法树的输出对齐。信号后缀 _p12 / _p23 = 第 1→2 级、第 2→3 级之间的寄存后信号。
//   TREE_DELAY 是按 `Tout_ACC_BUF_ADD_OUT = "111110"(树内 LOG2_TOUT-1 拍)写死的,不跟着那个宏变。
//
// 握手:没有 ready / 使能,流水线每拍都在走。vld_i 只是把当拍的输入门成 0;vld_o 是 vld_i 打 TOTAL_DELAY 拍。
//   只有 vld 这条移位寄存器带(异步)复位。overflow_o / underflow_o 与 fp20_o 同拍。
//
// 参数 / 宏
//   TOUT / LOG2_TOUT   路数及其对数。common_fp_ta_exp_compare_tout 只有 4 / 8 / 16 / 32 / 64 这几档。
//   `Tout_ACC_Out_Width_FP20   TOP_defines.vh 里定义的是这一个,输出口叫 fp20_o。
//   ⚠ `Tout_ACC_Out_Width_FP16 分支(输出口叫 fp16_o)对应的宏仓库里没有任何地方定义,而且它例化的
//     TA_add_result_2_FP16 在仓库里没有定义 —— 这个分支打开了也编不过。
//   `Tout_ACC_BUF_ADD_OUT      加法树哪几层后面打拍,见 common_fp_ta_adder_tree.v。
//=================================================================
`include "TOP_defines.vh"

module common_fp_fp16_tout_acc #(
    parameter TOUT      = 16,        // 混合档:从上层透传(非全局宏),否则 matrix=16 时按全局8 截一半 lane
    parameter LOG2_TOUT = $clog2(TOUT)  // log2(TOUT);不要单独覆盖
)(
    input                    clk,          // 时钟
    input                    rst_n,        // 复位,低有效
    input                    vld_i,        // 为 0 的那一拍把输入当 0 算
    input      [16*TOUT-1:0] fp16_i,       // TOUT 个 FP16,第 0 路在低位
`ifdef Tout_ACC_Out_Width_FP16
    output reg [16-1:0]      fp16_o,       // FP16 输出;这个分支编不过(见文件头)
`elsif Tout_ACC_Out_Width_FP20
    output reg [20-1:0]      fp20_o,       // Σ fp16_i,FP20 {s[19], e[18:13] 偏置 31, m[12:0]}
`endif
    output reg               overflow_o,   // 结果指数 ≥ 63,输出已饱和;与输出同拍
    output reg               underflow_o,  // 结果指数 ≤ 0,输出清成 {s, 0};和恰为 0 时也可能为 1
    output                   vld_o         // vld_i 延迟 TOTAL_DELAY 拍,与 fp20_o 同拍
);
localparam WIDTH       = 11;
localparam GUARD_DW    = 8;
localparam OUT_WIDTH   = WIDTH + 1 + GUARD_DW + LOG2_TOUT;
localparam TREE_DELAY  = LOG2_TOUT - 1;
localparam TOTAL_DELAY = 0 + 1 + TREE_DELAY + 1;

reg [TOUT-1:0]    fp16_s;
reg [5*TOUT-1:0]  fp16_e;
reg [11*TOUT-1:0] fp16_m;

reg [TOUT-1:0] fp16_s_p12;

wire [5-1:0] exp_max;
wire [5-1:0] exp_max_p23;

wire [5*TOUT-1:0]                shift_num;
reg  [(WIDTH+GUARD_DW)*TOUT-1:0] align_i_p12;  // no signed
wire [(WIDTH+GUARD_DW)*TOUT-1:0] align_o;

reg  [(WIDTH+1+GUARD_DW)*TOUT-1:0] adder_tree_in;
wire [OUT_WIDTH-1:0]               add_result;

integer j;
reg [TOUT-1:0] hidden_bit;
always @(*)
begin
    for (j = 0; j < TOUT; j = j + 1) begin
        hidden_bit[j] = |fp16_i[16*j+10 +: 5];
    end
end

// pipe 1
always @(*)
    if (vld_i) begin
        for (j = 0; j < TOUT; j = j + 1) begin
            fp16_s[j]          = fp16_i[16*j+15 +: 1];
            fp16_e[5*j  +: 5]  = hidden_bit[j] ? fp16_i[16*j+10 +: 5] : 1;
            fp16_m[11*j +: 11] = {hidden_bit[j], fp16_i[16*j    +: 10]};
        end
    end
    else begin
        for (j = 0; j < TOUT; j = j + 1) begin
            fp16_s[j]          = 1'b0;
            fp16_e[5*j  +: 5]  = 5'd0;
            fp16_m[11*j +: 11] = 11'h0;
        end
    end

common_fp_ta_exp_compare_tout #(
    .WIDTH (5),
    .TOUT  (TOUT))
u_ta_exp_compare_tout(
    .exp_i       (fp16_e),
    .exp_max_o   (exp_max),
    .shift_num_o (shift_num)
);

reg [5-1:0]      exp_max_p12;
reg [5*TOUT-1:0] shift_num_p12;

integer i;
always @(posedge clk)
begin
    fp16_s_p12  <= fp16_s;
    exp_max_p12 <= exp_max;
    shift_num_p12   <= shift_num;
    for (i = 0; i < TOUT; i = i + 1) begin
        align_i_p12[(WIDTH+GUARD_DW)*i +: (WIDTH+GUARD_DW)] <= {fp16_m[WIDTH*i +: WIDTH], {GUARD_DW{1'b0}}}; // no sign
    end
end

// pipe 2
common_fp_ta_alignment #(
    .WIDTH (WIDTH + GUARD_DW),
    .TOUT  (TOUT))
u_alignment(
    .dat_i       (align_i_p12),
    .shift_num_i (shift_num_p12),
    .dat_o       (align_o)
);

integer k;
always @(*)
begin
    for (k = 0; k < TOUT; k = k + 1) begin
        adder_tree_in[(WIDTH+1+GUARD_DW)*k +: (WIDTH+1+GUARD_DW)] = fp16_s_p12[k] ? ({1'b1, ~align_o[(WIDTH+GUARD_DW)*k +: (WIDTH+GUARD_DW)]} + 1) :
                                                                                       {1'b0,  align_o[(WIDTH+GUARD_DW)*k +: (WIDTH+GUARD_DW)]};
    end
end

common_fp_ta_adder_tree #(
    .DW   (WIDTH + 1 + GUARD_DW),
    .TOUT (TOUT))
u_ta_adder_tree(
    .clk   (clk),
    .dat   (adder_tree_in),
    .dat_o (add_result)
);

reg [5-1:0] exp_max_dly [TREE_DELAY-1 : 0];
always @(posedge clk)
begin
    exp_max_dly[0] <= exp_max_p12;
    for (i = 0; i < TREE_DELAY - 1; i = i + 1) begin
        exp_max_dly[i+1] <= exp_max_dly[i];
    end
end

assign exp_max_p23 = exp_max_dly[TREE_DELAY-1];

`ifdef Tout_ACC_Out_Width_FP16
wire [16-1:0] fp16_acc;
`elsif Tout_ACC_Out_Width_FP20
wire [20-1:0] fp20;
`endif

wire underflow;
wire overflow;

`ifdef Tout_ACC_Out_Width_FP16
// ⚠ TA_add_result_2_FP16 在仓库里没有定义;这个分支的宏(`Tout_ACC_Out_Width_FP16)也没有任何地方定义。
TA_add_result_2_FP16 #(
    .WIDTH     (WIDTH + 1),
    .ADD_WIDTH (GUARD_DW),
    .TOUT      (TOUT)
) u_add_result_2_fp16orfp20(
    .add_result_i (add_result),
    .max_exp_i    (exp_max_p23),
    .FP16_o       (fp16_acc),
    .underflow_o  (underflow),
    .overflow_o   (overflow)
);
`elsif Tout_ACC_Out_Width_FP20
common_fp_ta_add_result_2_fp20 #(
    .WIDTH    (WIDTH + 1),
    .GUARD_DW (GUARD_DW),
    .TOUT     (TOUT)
) u_add_result_2_fp16orfp20(
    .add_result_i (add_result),
    .exp_max_i    (exp_max_p23),
    .FP20_o       (fp20),
    .underflow_o  (underflow),
    .overflow_o   (overflow)
);
`endif

always @(posedge clk)
begin
`ifdef Tout_ACC_Out_Width_FP16
    fp16_o      <= fp16_acc;
`elsif Tout_ACC_Out_Width_FP20
    fp20_o      <= fp20;
`endif
    underflow_o <= underflow;
    overflow_o  <= overflow;
end

reg [TOTAL_DELAY-1:0] vld;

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
