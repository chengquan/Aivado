`include "MATRIX_defines.vh"
//=================================================================
// softmax_s2_top —— Softmax 的第 2 趟:exp(x - max) × (1/Σexp) → FP16,即最终结果。
//   谁例化它:softmax_top(u_s2_top)。
//   它例化(每路一套):common_fp_appx_fp20multfp20_out_fp20(mul)、common_fp_fp20_to_fp16_comb(u_in_trans_comb)。
//   testbench 按层次路径引用本模块的 exp_dat_in、exp_dat_in_vld、exp_dat_in_addr、current_factor_FP20,这四个名字不要改。
//
//   输入:exp_dat_in_vld / exp_dat_in(TOUT 个 FP20)/ exp_dat_in_addr(段内行号);one_div_exp_sum(softmax_s1_top 的整组 1/Σ)。
//   计算:按行号取出这一行的 1/Σ(current_factor_FP20),每路相乘(1 拍)→ FP20→FP16(组合)。
//   输出:dat_out_vld / dat_out,比输入晚 1 拍。没有反压(下游是 softmax_top 里的 FIFO,靠 credit 保证不溢出)。
//   stage2_working:stage2_start 置位,数满 n_groups × seg_m 个输入拍之后清 0。
//   `ifdef SOFTMAX_PROBE:仿真打印。
// ⚠ 输入口 one_div_exp_sum_vld 没有被读(取 1/Σ 时不检查 valid)。有意留着,原因见 softmax_s1_top.v 文件头。
//=================================================================

module softmax_s2_top
#(
    parameter TOUT                       = 16,                        // 一拍的通道数;例化方显式传(默认值不起作用,档位从顶层来)
    parameter LOG2_TOUT                  = $clog2(TOUT),                 // log2(TOUT),随 TOUT 算出
    parameter AXI_DW                     = `MAX_DAT_DW * TOUT * `Tb,     // 一拍 AXI 数据的位宽 = TOUT 个 FP16
    parameter AXI_BURST_LEN_SOFTMAX      = `AXI_BURST_LEN_SOFTMAX,       // Softmax 一段最多几行,也是按行寄存器组的项数(默认 128)
    parameter MAX_DAT_DW                 = `MAX_DAT_DW,                  // 一个数据元素的位宽(FP16 = 16)
    parameter Softmax_DW                 = `Softmax_DW,                  // exp 与 1/Σ 的位宽(FP20 = 20),宏 Softmax_DW
    parameter log2_AXI_BURST_LEN_SOFTMAX = `log2_AXI_BURST_LEN_SOFTMAX,  // 段内行号的位宽 = log2(AXI_BURST_LEN_SOFTMAX)
    parameter log2_Matrix_ch             = `log2_Matrix_ch,              // 通道数字段的位宽,宏 log2_Matrix_ch(16)
    parameter log2_Matrix_pixel          = `log2_Matrix_pixel            // 行数 / 像素数字段的位宽,宏 log2_Matrix_pixel(16)
)
(
    input                                             clk,                  // 时钟
    input                                             rst_n,                // 复位,低有效

    input                                             stage2_start,         // 一拍:= stage1_done
    output reg                                        stage2_working,       // 电平:start 置 1,数满 n_groups × seg_m 拍清 0

    input      [log2_Matrix_pixel-1:0]                seg_m,                 // 本段行数
    input      [log2_Matrix_ch-LOG2_TOUT:0]           n_groups,       // 通道组数

    input      [Softmax_DW*TOUT-1:0]                  exp_dat_in,           // TOUT 个 FP20 exp
    input                                             exp_dat_in_vld,       // 有效:exp_dat_in 这一拍是一组 e^x
    input      [log2_AXI_BURST_LEN_SOFTMAX-1:0]       exp_dat_in_addr,      // 段内行号,用来取这一行的 1/Σ

    input      [Softmax_DW*AXI_BURST_LEN_SOFTMAX-1:0] one_div_exp_sum,      // softmax_s1_top 的整组 1/Σ,每行 20 位
    input      [AXI_BURST_LEN_SOFTMAX-1:0]            one_div_exp_sum_vld,  // 没有被读,有意留着,见文件头

    output     [AXI_DW-1:0]                           dat_out,              // TOUT 个 FP16 结果,比输入晚 1 拍
    output reg                                        dat_out_vld           // 输入 vld 延 1 拍
);
wire stage2_done;
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        stage2_working <= 1'b0;
    else
        if (stage2_start)
            stage2_working <= 1'b1;
        else
            if (stage2_done)
                stage2_working <= 1'b0;


reg [Softmax_DW-1:0] current_factor_FP20;
always @(*) current_factor_FP20 = one_div_exp_sum[Softmax_DW*exp_dat_in_addr+:Softmax_DW];

`ifdef SOFTMAX_PROBE
always @(posedge clk) if (exp_dat_in_vld)
    $display("[sm-s2] addr=%0d recip=%h exp0=%h", exp_dat_in_addr, current_factor_FP20, exp_dat_in[Softmax_DW-1:0]);
`endif

wire [TOUT*Softmax_DW-1:0] FP20_result;
genvar i;
generate
    for (i = 0; i < TOUT; i = i + 1)
    begin:mult

        common_fp_appx_fp20multfp20_out_fp20  u_mul
        (
            .clk (clk),
            .A   (current_factor_FP20),
            .B   (exp_dat_in[Softmax_DW*i+:Softmax_DW]),
            .out (FP20_result[Softmax_DW*i+:Softmax_DW])
        );

    end
endgenerate
/////////////////////////////////////////////////////////////////////
wire [MAX_DAT_DW*TOUT-1:0] result;
genvar j;
generate
    for (j = 0; j < TOUT; j = j + 1)
    begin:in
        common_fp_fp20_to_fp16_comb u_in_trans_comb
        (
            .FP20_i (FP20_result[Softmax_DW*j+:Softmax_DW]),
            .FP16_o (result[MAX_DAT_DW*j+:MAX_DAT_DW])
        );
    end
endgenerate

assign dat_out = result;
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        dat_out_vld <= 0;
    else
        dat_out_vld <= exp_dat_in_vld;

reg  [log2_Matrix_pixel-1:0] w_cnt;
wire                         w_cnt_will_update_now = exp_dat_in_vld;
wire                         w_cnt_is_max_now = (w_cnt == seg_m - 1);
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        w_cnt <= 0;
    else
        if (w_cnt_will_update_now)
        begin
            if (w_cnt_is_max_now)
                w_cnt <= 0;
            else
                w_cnt <= w_cnt + 1;
        end

reg  [log2_Matrix_ch-LOG2_TOUT:0]   ch_cnt;
wire                                ch_cnt_will_update_now = w_cnt_will_update_now & w_cnt_is_max_now;
wire                                ch_cnt_is_max_now = (ch_cnt == n_groups - 1);
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        ch_cnt <= 0;
    else
        if (ch_cnt_will_update_now)
        begin
            if (ch_cnt_is_max_now)
                ch_cnt <= 0;
            else
                ch_cnt <= ch_cnt + 1;
        end

assign stage2_done = ch_cnt_will_update_now & ch_cnt_is_max_now;

endmodule
