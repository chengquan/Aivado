`include "MATRIX_defines.vh"
//=================================================================
// ln_calculation —— stage2 的逐元素运算:每路 (x - mean) * γ * (1/σ) + β,FP16 进、FP16 出,内部用 FP20。
//   谁例化它:ln_stage_2(u_calculation)。
//   它例化(每路一套,共 TOUT 路):common_fp_fp16_to_fp20_comb ×3、common_fp_appx_fp20addfp20_out_fp20 ×2、common_fp_appx_fp20multfp20_out_fp20 ×2、
//     common_fp_fp20_to_fp16_comb;另有 common_misc_vld_shift(u_vld)。
//
//   流水(T = ln_ctrl 收下输入拍的那一拍;各个操作数哪一拍到,由 ln_ctrl 里读使能的延迟保证,这里不看任何 vld):
//     T+1   original_feature 和 mean(SRAM 读出)到 → 减:x - mean(Layer_Norm_mode = 0 时减的是 0)
//     T+2   γ(wt)到 → 乘 γ
//     T+3   1/σ 到(recip_deviation 在本模块里打 2 拍,从 T+1 延到 T+3)→ 乘 1/σ
//     T+4   β(bias)到 → 加 β
//     T+5   FP20→FP16(组合),结果寄存进 dat_out → T+6 输出
//   dat_out_vld = original_feature_vld 延迟 LN_cal_delay(= 5)拍,与 dat_out 同拍。
//   像素号 ≥ seg_m_valid 的拍输出清 0(cnt_less_than_pixel 延迟 LN_cal_delay - 1 = 4 拍后使用,见 u_mask 旁的 )。
//   像素号由 mean_vld 驱动的四层计数器算出。
//   清 0 标志比 valid 少延一拍(4 拍):计数器要到这一拍自己的 mean_vld(T+1)之后才加,标志若和 valid 一起延 5 拍,
//   取到的是 T 拍时计数器的值,前一拍(T-1)也收了数时就是上一拍的像素号:清 0 晚一个像素,而且结果随 DRAM 的快慢变
//   (formal/AivadoFormal/LayerNorm.lean 的 ln_mask_stale / ln_mask_fixed)。seg_m_valid = seg_m(现有固件的用法)时两种延法相同。
//   分段(超过 128 个像素)之后每段的 seg_m_valid 由 ln_ctrl_top.v 按段算出(clamp 到这一段的像素数)。
//   wt_vld / bias_vld 没有使用。`ifdef LN_PROBE:仿真打印。
//=================================================================

module ln_calculation
#(
    parameter TOUT               = 16,                     // 一拍的通道数;例化方显式传(默认值不起作用,档位从顶层来)
    parameter LOG2_TOUT          = $clog2(TOUT),              // log2(TOUT),随 TOUT 算出
    parameter AXI_DW             = `MAX_DAT_DW * TOUT * `Tb,  // 一拍 AXI 数据的位宽 = TOUT 个 FP16
    parameter AXI_BURST_LEN      = `AXI_BURST_LEN,            // 一条突发最多几拍,也是一段的最大长度(默认 128)
    parameter LN_cal_delay       = `LN_cal_delay,             // ln_calculation 输入到输出的拍数,宏 LN_cal_delay(5)
    parameter MAX_DAT_DW         = `MAX_DAT_DW,               // 一个数据元素的位宽(FP16 = 16)
    parameter MAX_Matrix_FP_DW   = `MAX_Matrix_FP_DW,         // 内部浮点 FP20 的位宽(20)
    parameter log2_AXI_BURST_LEN = `log2_AXI_BURST_LEN,       // 命令包里 len 字段的位宽 = log2(AXI_BURST_LEN)
    parameter log2_Matrix_ch     = `log2_Matrix_ch,           // 通道数字段的位宽,宏 log2_Matrix_ch(16)
    parameter log2_Matrix_pixel  = `log2_Matrix_pixel         // 行数 / 像素数字段的位宽,宏 log2_Matrix_pixel(16)
)
(
    input                                     clk,                   // 时钟
    input                                     rst_n,                 // 复位,低有效
    input                                     Layer_Norm_mode,       // 1 = 减 mean(LN),0 = 减 0(RMS,CSR mode.rms = 1)

    // from CSR reg
    input      [log2_Matrix_ch-LOG2_TOUT:0]   n_groups,         // ceil(ch_in/Tout)
    input      [log2_Matrix_pixel-1:0]        h_in,                  // 像素计数的最外层(行数)
    input      [log2_Matrix_pixel-1:0]        seg_m,                  // 本段像素数
    input      [log2_Matrix_pixel-1:0]        seg_m_valid,              // 本段有效像素数,像素号 ≥ 它的输出清 0

    input      [AXI_DW-1:0]                   original_feature,      // x:TOUT 个 FP16,T+1 拍到
    input                                     original_feature_vld,  // 延 LN_cal_delay 拍成 dat_out_vld
    input      [MAX_Matrix_FP_DW-1:0]         mean,                  // mean(FP20),T+1 拍到
    input      [MAX_Matrix_FP_DW-1:0]         recip_deviation,       // 1/σ(FP20),T+1 拍到,本模块再打 2 拍
    input                                     mean_vld,              // 只用来数像素号,不用于对齐
    input      [AXI_DW-1:0]                   wt,                    // delay 1clk
    input      [AXI_DW-1:0]                   bias,                  // delay 3clk
    input                                     wt_vld,                // 没有使用
    input                                     bias_vld,              // 没有使用

    output reg [AXI_DW-1:0]                   dat_out,               // TOUT 个 FP16 结果,T+6 拍;无效像素为 0
    output                                    dat_out_vld            // = original_feature_vld 延 LN_cal_delay 拍

);

wire [log2_AXI_BURST_LEN-1:0] current_burst_len;

reg  [log2_Matrix_pixel-1:0] w_cnt;
wire                         w_cnt_will_update_now = mean_vld;
wire                         w_cnt_is_max_now = (w_cnt == current_burst_len);
always @(posedge clk or negedge rst_n)
begin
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
end

reg  [log2_Matrix_ch-LOG2_TOUT-1:0] ch_cnt;
wire                                ch_cnt_will_update_now = w_cnt_will_update_now & w_cnt_is_max_now;
wire                                ch_cnt_is_max_now = (ch_cnt == n_groups - 1);
always @(posedge clk or negedge rst_n)
begin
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
end

reg  [log2_Matrix_pixel-1:0] w_burst_cnt;
wire                         w_burst_cnt_will_update_now = ch_cnt_will_update_now & ch_cnt_is_max_now;
wire                         w_burst_cnt_is_max_now = (w_burst_cnt == ((seg_m - 1) >> log2_AXI_BURST_LEN));
always @(posedge clk or negedge rst_n)
begin
    if (~rst_n)
        w_burst_cnt <= 0;
    else
        if (w_burst_cnt_will_update_now)
        begin
            if (w_burst_cnt_is_max_now)
                w_burst_cnt <= 0;
            else
                w_burst_cnt <= w_burst_cnt + 1;
        end
end

assign current_burst_len = w_burst_cnt_is_max_now ? (seg_m[log2_AXI_BURST_LEN-1:0] - 1) : (AXI_BURST_LEN - 1);


reg  [log2_Matrix_pixel-1:0] h_cnt;
wire                         h_cnt_will_update_now = w_burst_cnt_will_update_now & w_burst_cnt_is_max_now;
wire                         h_cnt_is_max_now = (h_cnt == h_in - 1);
always @(posedge clk or negedge rst_n)
begin
    if (~rst_n)
        h_cnt <= 0;
    else
        if (h_cnt_will_update_now)
        begin
            if (h_cnt_is_max_now)
                h_cnt <= 0;
            else
                h_cnt <= h_cnt + 1;
        end
end

wire [log2_Matrix_pixel-1:0] current_pixel = h_cnt * seg_m + w_burst_cnt * AXI_BURST_LEN + w_cnt;
wire                         cnt_less_than_pixel = (current_pixel < seg_m_valid) ? 1'b1 : 1'b0;
wire                         cnt_less_than_pixel_dly;
common_misc_vld_shift #
(
    .DATA_WIDTH (1),
    .DEPTH      (LN_cal_delay)
)u_vld
(
    .clk      (clk),
    .rst_n    (rst_n),
    .data_in  (original_feature_vld),
    .data_out (dat_out_vld)
);
// 清 0 标志比 valid 少延一拍(LN_cal_delay - 1)。
//   像素计数器(w_cnt 等)由 mean_vld 推进,比收下这一拍输入晚一拍;标志若和 valid 一起延 LN_cal_delay 拍,
//   取到的是「收数那一拍」计数器的值 —— 前一拍也收了数时,那还是上一拍的像素号(清 0 晚一个像素,结果随 DRAM 快慢变)。
//   少延一拍 = 晚一拍取样,这时计数器正好是这一拍自己的像素号,与前一拍收没收数无关
//   (formal/AivadoFormal/LayerNorm.lean 的 ln_mask_fixed)。seg_m_valid = seg_m 时两种延法相同。
common_misc_vld_shift #
(
    .DATA_WIDTH (1),
    .DEPTH      (LN_cal_delay - 1)
)u_mask
(
    .clk      (clk),
    .rst_n    (rst_n),
    .data_in  (cnt_less_than_pixel),
    .data_out (cnt_less_than_pixel_dly)
);

/////////////  start calculation ///////////////
wire [MAX_Matrix_FP_DW-1:0] negative_mean = Layer_Norm_mode ? {!mean[MAX_Matrix_FP_DW-1], mean[MAX_Matrix_FP_DW-2:0]} : 0;

wire [MAX_Matrix_FP_DW-1:0] feature[TOUT-1:0];
wire [MAX_Matrix_FP_DW-1:0] wt_FP20  [TOUT-1:0];
wire [MAX_Matrix_FP_DW-1:0] bias_FP20[TOUT-1:0];

wire [MAX_Matrix_FP_DW-1:0] difference[TOUT-1:0];
wire [MAX_Matrix_FP_DW-1:0] LN_diff_mul_wt[TOUT-1:0];
wire [MAX_Matrix_FP_DW-1:0] LN_diff_mul_wt_mul_recip[TOUT-1:0];
wire [MAX_Matrix_FP_DW-1:0] LN_out_FP20[TOUT-1:0];
wire [MAX_DAT_DW-1:0]       LN_out_FP16[TOUT-1:0];

reg [MAX_Matrix_FP_DW-1:0] recip_deviation_d0, recip_deviation_d1;
always @(posedge clk)
begin
    recip_deviation_d0 <= recip_deviation;
    recip_deviation_d1 <= recip_deviation_d0;
end

genvar i;
generate
    for (i = 0; i < TOUT; i = i + 1)
    begin:cal
        common_fp_fp16_to_fp20_comb u0(original_feature[MAX_DAT_DW*i+:MAX_DAT_DW], feature[i]);
        common_fp_fp16_to_fp20_comb u1(              wt[MAX_DAT_DW*i+:MAX_DAT_DW], wt_FP20[i]  );
        common_fp_fp16_to_fp20_comb u2(            bias[MAX_DAT_DW*i+:MAX_DAT_DW], bias_FP20[i]);

        common_fp_appx_fp20addfp20_out_fp20   u_add(.clk(clk), .A(feature[i]       ), .B(negative_mean), .out(difference[i])    );
        common_fp_appx_fp20multfp20_out_fp20  u_mul(.clk(clk), .A(difference[i]    ), .B(wt_FP20[i]     ), .out(LN_diff_mul_wt[i]));
        common_fp_appx_fp20multfp20_out_fp20 u2_mul(.clk(clk), .A(LN_diff_mul_wt[i]), .B(recip_deviation_d1), .out(LN_diff_mul_wt_mul_recip[i])     );
        common_fp_appx_fp20addfp20_out_fp20  u2_add(.clk(clk), .A(LN_diff_mul_wt_mul_recip[i]     ), .B(bias_FP20[i]   ), .out(LN_out_FP20[i])    );

        common_fp_fp20_to_fp16_comb u3(LN_out_FP20[i], LN_out_FP16[i]);
        always @(posedge clk)
            dat_out[MAX_DAT_DW*i+:MAX_DAT_DW] <= cnt_less_than_pixel_dly ? LN_out_FP16[i] : 0;
    end
endgenerate

`ifdef LN_PROBE
always @(posedge clk)
    if (dat_out_vld)
        $display("[ln] mean=%h rstd=%h wt=%h bias=%h out=%h", mean, recip_deviation, wt, bias, dat_out);
`endif

endmodule
