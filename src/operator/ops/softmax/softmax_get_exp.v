`include "MATRIX_defines.vh"
//=================================================================
// softmax_get_exp —— 每路算 exp(x - max[行]),FP16 进、FP20 出;stage1 与 stage2 共用。(模块名与文件名大小写不同)
//   参数默认值里的宏(`Tout、`MAX_DAT_DW、`AXI_BURST_LEN_SOFTMAX …)来自 MATRIX_defines.vh;本文件自己 include 它,
//     不依赖编译顺序里排在前面的文件。
//   谁例化它:softmax_top(u_get_exp)。
//   它例化(每路一套):common_fp_appx_fp16addfp16_out_fp16(u_x_minus_xmax)、common_fp_exp_negative_fp16_comb(exp1)。
//
//   输入:original_dat_vld / original_dat(已掩码的一拍)/ original_dat_addr(段内行号);max_dat(softmax_s0_top 的整组行最大值)。
//   计算:按行号从 max_dat 里取出这一行的 max,翻转符号位后与 x 相加(1 拍)→ exp(组合)→ 寄存(1 拍)。
//         x - max ≤ 0,所以只用到「负数的 exp」。
//   输出:exp_dat_out_vld / exp_dat_out(TOUT 个 FP20)/ exp_dat_out_addr(行号),比输入晚 2 拍。没有反压。
// ⚠ 输入口 stage1_working、stage2_working、n、max_dat_vld 没有被读(取 max 时不检查 valid);参数 log2_Matrix_ch 只用来给 n 定宽。
//   有意留着:删掉行为不变,但综合网表会变,拿不到「电路没变」的证明,见 docs/rtl-cleanup/2026-11-18/E-03_Matrix.md 开头。
//=================================================================

module softmax_get_exp
#(
    parameter TOUT                       = 16,                        // 一拍的通道数;例化方显式传(默认值不起作用,档位从顶层来)
    parameter AXI_DW                     = `MAX_DAT_DW * TOUT * `Tb,     // 一拍 AXI 数据的位宽 = TOUT 个 FP16
    parameter AXI_BURST_LEN_SOFTMAX      = `AXI_BURST_LEN_SOFTMAX,       // Softmax 一段最多几行,也是按行寄存器组的项数(默认 128)
    parameter MAX_DAT_DW                 = `MAX_DAT_DW,                  // 一个数据元素的位宽(FP16 = 16)
    parameter Softmax_DW                 = `Softmax_DW,                  // exp 与 1/Σ 的位宽(FP20 = 20),宏 Softmax_DW
    parameter log2_AXI_BURST_LEN_SOFTMAX = `log2_AXI_BURST_LEN_SOFTMAX,  // 段内行号的位宽 = log2(AXI_BURST_LEN_SOFTMAX)
    parameter log2_Matrix_ch             = `log2_Matrix_ch               // 只用来给 n 定宽
)
(
    input                                         clk,                // 时钟
    input                                         rst_n,              // 复位,低有效

    input                                         stage1_working,     // 没有被读,有意留着,见文件头
    input                                         stage2_working,     // 没有被读,有意留着,见文件头
    input  [log2_Matrix_ch-1:0]                   n,              // 没有被读,有意留着,见文件头
    input  [AXI_DW-1:0]                           original_dat,       // 掩码后的 TOUT 个 FP16
    input  [1-1:0]                                original_dat_vld,   // 为 0 时 x 与 max 都按 0 送进减法
    input  [log2_AXI_BURST_LEN_SOFTMAX-1:0]       original_dat_addr,  // 段内行号,用来从 max_dat 取这一行的 max
    input  [MAX_DAT_DW*AXI_BURST_LEN_SOFTMAX-1:0] max_dat,            // softmax_s0_top 的整组行最大值,每行 16 位
    input  [AXI_BURST_LEN_SOFTMAX-1:0]            max_dat_vld,        // 没有被读,有意留着,见文件头

    output [Softmax_DW*TOUT-1:0]                  exp_dat_out,        // TOUT 个 FP20 exp(x - max),比输入晚 2 拍
    output                                        exp_dat_out_vld,    // 输入 vld 延 2 拍
    output [log2_AXI_BURST_LEN_SOFTMAX-1:0]       exp_dat_out_addr    // 行号延 2 拍
);
reg original_dat_vld_d1, original_dat_vld_d2;
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        original_dat_vld_d1 <= 0;
    else
        original_dat_vld_d1 <= original_dat_vld;

always @(posedge clk or negedge rst_n)
    if (~rst_n)
        original_dat_vld_d2 <= 0;
    else
        original_dat_vld_d2 <= original_dat_vld_d1;

reg [log2_AXI_BURST_LEN_SOFTMAX-1:0] addr_d1, addr_d2;
always @(posedge clk)
begin
    addr_d1 <= original_dat_addr;
    addr_d2 <= addr_d1;
end

//////////////// stage1-1: (x-Xmax), delay 1clk ///////////////////

reg  [MAX_DAT_DW-1:0] current_max;
reg  [MAX_DAT_DW-1:0] current_input[TOUT-1:0];
wire [MAX_DAT_DW-1:0] data_minus_max[TOUT-1:0];
// revised by chengquan
always @(*) current_max     = original_dat_vld ? max_dat[MAX_DAT_DW*original_dat_addr+:MAX_DAT_DW] : 'd0;

genvar i;
generate
    for (i = 0; i < TOUT; i = i + 1)
    begin:minus
        always @(*) current_input[i] = original_dat_vld ? original_dat[MAX_DAT_DW*i+:MAX_DAT_DW]           : 'd0;
        common_fp_appx_fp16addfp16_out_fp16 u_x_minus_xmax
        (
            .clk (clk),
            .A   (current_input[i]),
            .B   (current_max[MAX_DAT_DW-1] ? {1'b0, current_max[MAX_DAT_DW-2:0]} : {1'b1, current_max[MAX_DAT_DW-2:0]}),
            .out (data_minus_max[i])
        );

    end
endgenerate


/////////////// stage1-2: exp(x-Xmax), delay 1clk//////////////////////

wire [Softmax_DW-1:0]      exp_data_comb[TOUT-1:0];
reg  [Softmax_DW*TOUT-1:0] exp_data;
generate
    for (i = 0; i < TOUT; i = i + 1)
    begin:exp
        common_fp_exp_negative_fp16_comb u_exp1
        (
            .in  (data_minus_max[i]),
            .out (exp_data_comb[i])
        );

        always @(posedge clk) exp_data[Softmax_DW*i+:Softmax_DW] <= exp_data_comb[i];
    end
endgenerate


assign exp_dat_out = exp_data;
assign exp_dat_out_vld = original_dat_vld_d2;
assign exp_dat_out_addr = addr_d2;

endmodule
