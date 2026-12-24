`include "MATRIX_defines.vh"
//=================================================================
// ln_variance_calculation —— stage1 的收尾:由 mean、mean²、E[x²] 算出 1/σ,并把 mean 延迟到与它对齐。
//   谁例化它:ln_stage_1(u_var_calculation)。
//   它例化:common_fp_appx_fp20addfp20_out_fp20(u1_add)、ln_fp20_recip_sqrt(u_rsqrt)、common_misc_vld_shift(u_shift_vld_reg)。
//
//   输入:mean_vld + mean / mean_square(来自 ln_mean_acc);dat_square_acc_vld + dat_square_acc(E[x²],来自 ln_variance_acc)。
//         两个 valid 同拍到(两条路径延迟相同)。
//   计算:variance = E[x²] - mean²(1 拍;rms = 1 时不减)→ ln_fp20_recip_sqrt(5 拍)→ 寄存 1 拍 = recip_deviation(1/σ)。
//         RTL 里没有加 eps:variance 直接送进 ln_fp20_recip_sqrt。
//         ⚠ E[x²] 和 mean² 都只有 13 位尾数,相减时会相消(用与 RTL 逐位一致的模型量过,没有改):
//           一个像素里各通道的标准差比均值的绝对值小很多时 variance 没有有效位,算出 0 或很小的数,1/σ 变得极大。
//           量到的:标准差/|均值| 约 13% 以上,输出离浮点真值最多差 0.03(真值量级 1);约 4% 时最多差 0.3;约 2% 时最多差 0.85;
//           1% 以下输出可以到几百到几千。各通道完全相等的像素试了 24 个,输出没有发散(这时 x - mean 是 0 或接近 0)。rms 不做这个减法。
//           数字和做法见 formal/README.md(i8ref ln-sweep)。
//   输出:recip_deviation_vld + recip_deviation / mean_delay / wr_mean_addr,每个像素一拍,
//         比输入晚 LN_stage1_delay(= Sqrt_delay + 2 = 7)拍。
//         mean_delay = 延迟对齐后的 mean(rms = 1 时为 0);wr_mean_addr = 段内像素号(pixel_cnt)。
//         variance_done:数满 h_in × seg_m 个像素的那一拍(经过同样的延迟),即 stage1 的 done。
//   `ifdef LN_PROBE:仿真打印。
//=================================================================

module ln_variance_calculation
#(
    parameter LN_stage1_delay   = `LN_stage1_delay,   // mean / valid / 像素号对齐 1/σ 的拍数 = Sqrt_delay + 2(7)
    parameter MAX_Matrix_FP_DW  = `MAX_Matrix_FP_DW,  // 内部浮点 FP20 的位宽(20)
    parameter log2_Matrix_pixel = `log2_Matrix_pixel  // 行数 / 像素数字段的位宽,宏 log2_Matrix_pixel(16)
)
(
    input                              clk,                  // 时钟
    input                              rst_n,                // 复位,低有效

    input                              rms,             // RMSNorm 模式:variance=E[x²](不减 E[x]²),mean_delay=0

    input      [log2_Matrix_pixel-1:0] h_in,                 // ln_top 里恒为 1(CSR v2 删了 h_in);与 seg_m 相乘得本段像素总数
    input      [log2_Matrix_pixel-1:0] seg_m,                 // 本段像素数

    input                              mean_vld,             // 与 dat_square_acc_vld 同拍到
    input      [MAX_Matrix_FP_DW-1:0]  mean,                 // mean(FP20),来自 ln_mean_acc
    input      [MAX_Matrix_FP_DW-1:0]  mean_square,          // mean²(FP20)
    input                              dat_square_acc_vld,   // 与 mean_vld 同拍
    input      [MAX_Matrix_FP_DW-1:0]  dat_square_acc,       // E[x²](FP20),来自 ln_variance_acc

    output     [MAX_Matrix_FP_DW-1:0]  mean_delay,           // mean 延 LN_stage1_delay 拍;rms = 1 时为 0
    output reg [MAX_Matrix_FP_DW-1:0]  recip_deviation,      // 1/sqrt(variance)(FP20),没有加 eps
    output                             recip_deviation_vld,  // 输入 valid 延 LN_stage1_delay 拍

    output     [log2_Matrix_pixel-1:0] wr_mean_addr,         // 段内像素号 pixel_cnt,同样延迟
    output                             variance_done         // 一拍:数满 h_in × seg_m 个像素,即 stage1_done
);
///////count for stage1////////////
reg  [log2_Matrix_pixel-1:0] pixel_cnt;
wire                         pixel_cnt_will_update_now = mean_vld & dat_square_acc_vld;
wire                         pixel_cnt_is_max_now = (pixel_cnt == h_in * seg_m - 1);
always @(posedge clk or negedge rst_n)
begin
    if (~rst_n)
        pixel_cnt <= 0;
    else
        if (pixel_cnt_will_update_now)
        begin
            if (pixel_cnt_is_max_now)
                pixel_cnt <= 0;
            else
                pixel_cnt <= pixel_cnt + 1;
        end
end

wire pixel_cnt_done = mean_vld & dat_square_acc_vld & pixel_cnt_is_max_now;

////// end count ///////
wire [MAX_Matrix_FP_DW-1:0] variance;
reg                         variance_vld;
always @(posedge clk or negedge rst_n)
begin
    if (~rst_n)
        variance_vld <= 0;
    else
        variance_vld <= mean_vld & dat_square_acc_vld;
end
common_fp_appx_fp20addfp20_out_fp20 u1_add
(
    .clk (clk),
    .A   (dat_square_acc),  // E[x²]
    .B(rms ? {MAX_Matrix_FP_DW{1'b0}}                           // RMS: +0  -> variance=E[x²]
                : {1'b1, mean_square[MAX_Matrix_FP_DW-2:0]}),        // LN : -E[x]² -> variance=E[x²]-E[x]²
    .out (variance)
);

wire [MAX_Matrix_FP_DW-1:0] rsqrt_out;
ln_fp20_recip_sqrt u_rsqrt // 5clk
(
    .clk   (clk),
    .rst_n (rst_n),
    .in    (variance_vld ? variance : 20'b0),
    .out   (rsqrt_out)
);
always @(posedge clk)
begin
    recip_deviation <= rsqrt_out;
end

common_misc_vld_shift #
(
    .DATA_WIDTH (MAX_Matrix_FP_DW + 1 + log2_Matrix_pixel + 1),
    .DEPTH      (LN_stage1_delay)
)u_shift_vld_reg
(
    .clk      (clk),
    .rst_n    (rst_n),
    .data_in  ({ rms?{MAX_Matrix_FP_DW{1'b0}} : mean, mean_vld & dat_square_acc_vld,  pixel_cnt_done,     pixel_cnt}),  // RMS: mean_delay=0 (no mean-subtract)
    .data_out ({mean_delay,                             recip_deviation_vld,     variance_done, wr_mean_addr})
);

`ifdef LN_PROBE
always @(posedge clk) begin
    if (mean_vld & dat_square_acc_vld)
        $display("[ln-var] mean=%h mean_sq=%h dat_sq_acc=%h", mean, mean_square, dat_square_acc);
    if (variance_vld)
        $display("[ln-var2] variance=%h", variance);
end
`endif

endmodule
