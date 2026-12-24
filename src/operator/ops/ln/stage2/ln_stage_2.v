`include "MATRIX_defines.vh"
//=================================================================
// ln_stage_2 —— LayerNorm 的第 2 级:把输入再读一遍,逐元素算 (x - mean) * γ * (1/σ) + β。本文件只有连线。
//
// 谁例化它:ln_top(u_stage_2)。
// 它例化:common_dma_rd u_rdma(发读命令)、ln_ctrl(u_ctrl:收数据、credit、给三块缓存的读地址)、ln_calculation(u_calculation)。
//
// 接口:
//   start               一拍(= stage1 的 done)。本模块没有 done:stage2 何时结束由 ln_top 里的写回 u_wdma 决定。
//   LN2mcif_rd_req_* / mcif2LN_rd_resp_* / ln_rd_fifo_pop   数据读口。
//   rd_mean_en / rd_mean_addr → mean、recip_deviation、mean_vld   片上 SRAM 读口(给地址的下一拍出数据)。
//   rd_wt_en / rd_wt_addr → wt(γ);rd_bias_en / rd_bias_addr → bias(β)   ln_stage_0 里两块缓存的读口(下一拍出数据)。
//       wt_vld / bias_vld 接进来了,但 ln_calculation 里没有使用(对齐靠固定拍数)。
//   dat_out_vld / dat_out   结果流,没有反压;credit_vld = 下游 FIFO 被取走一拍(还一个 credit,见 ln_ctrl.v)。
//=================================================================

module ln_stage_2
#(
    parameter TOUT               = 16,                     // 一拍的通道数;例化方显式传(默认值不起作用,档位从顶层来)
    parameter LOG2_TOUT          = $clog2(TOUT),              // log2(TOUT),随 TOUT 算出
    parameter AXI_DW             = `MAX_DAT_DW * TOUT * `Tb,  // 一拍 AXI 数据的位宽 = TOUT 个 FP16
    parameter MAX_DAT_DW         = `MAX_DAT_DW,               // 一个数据元素的位宽(FP16 = 16)
    parameter MAX_Matrix_FP_DW   = `MAX_Matrix_FP_DW,         // 内部浮点 FP20 的位宽(20)
    parameter log2_AXI_BURST_LEN = `log2_AXI_BURST_LEN,       // 命令包里 len 字段的位宽 = log2(AXI_BURST_LEN)
    parameter log2_Matrix_ch     = `log2_Matrix_ch,           // 通道数字段的位宽,宏 log2_Matrix_ch(16)
    parameter log2_Matrix_pixel  = `log2_Matrix_pixel         // 行数 / 像素数字段的位宽,宏 log2_Matrix_pixel(16)
)
(
    input                                 clk,                        // 时钟
    input                                 rst_n,                      // 复位,低有效
    input                                 Layer_Norm_mode,            // 1 = 减 mean(LN),0 = 减 0(RMS,CSR mode.rms = 1)

    // from CSR
    input                                 start,                      // 一拍:= stage1_done
    input  [log2_Matrix_ch-LOG2_TOUT:0]   n_groups,              // 通道组数 ⌈n/16⌉
    input  [log2_Matrix_pixel-1:0]        h_in,                       // ln_top 里恒为 1(CSR v2 删了 h_in);ln_ctrl / ln_calculation 的最外层计数
    input  [log2_Matrix_pixel-1:0]        seg_m,                       // 本段像素数
    input  [log2_Matrix_pixel-1:0]        seg_m_valid,                   // 本段有效像素数,像素号 ≥ 它的输出清 0

    input  [31:0]                         in_base,       // 本段输入基址
    input  [31:0]                         in_gstride,  // 相邻通道组之间的字节跨度(CSR in_gstride)

    // rd CMD to MCIF
    output                                ln2mcif_rd_req_vld,         // MCIF 读请求:有效
    input                                 ln2mcif_rd_req_rdy,         // MCIF 读请求:就绪
    output [log2_AXI_BURST_LEN+32+32-1:0] ln2mcif_rd_req_pkt,         // {len = 拍数-1, 基址[31:0], 偏移[31:0]},MCIF 读 基址+偏移

    // rd response from MCIF
    input                                 mcif2ln_rd_resp_vld,        // MCIF 读响应(数据):有效
    output                                mcif2ln_rd_resp_rdy,        // = working & credit 不为 0
    input  [AXI_DW-1:0]                   mcif2ln_rd_resp_pkt,        // 一拍读数据:一个像素的 TOUT 个 FP16
    output                                ln_rd_fifo_pop,             // 每收下一拍给一拍,归还 MCIF 的读 credit

    // to onchip SRAM
    output                                rd_mean_en,                 // SRAM 读使能 = 收下一拍输入
    output [log2_Matrix_pixel-1:0]        rd_mean_addr,               // SRAM 读地址 = 段内像素号
    input  [MAX_Matrix_FP_DW-1:0]         mean,                       // SRAM 读出的 mean(FP20),读使能的下一拍
    input                                 mean_vld,                   // rd_mean_en 延 1 拍,驱动 ln_calculation 的像素计数
    input  [MAX_Matrix_FP_DW-1:0]         recip_deviation,            // SRAM 读出的 1/σ(FP20),与 mean 同拍

    output                                rd_wt_en,                   // γ 缓存读使能,比收数晚 1 拍
    output [log2_Matrix_ch-LOG2_TOUT-1:0] rd_wt_addr,                 // γ 缓存读地址 = 通道组号
    output                                rd_bias_en,                 // β 缓存读使能,比收数晚 3 拍
    output [log2_Matrix_ch-LOG2_TOUT-1:0] rd_bias_addr,               // β 缓存读地址 = 通道组号
    input  [AXI_DW-1:0]                   wt,                         // γ:TOUT 个 FP16,读使能的下一拍
    input  [AXI_DW-1:0]                   bias,                       // β:TOUT 个 FP16,读使能的下一拍
    input                                 wt_vld,                     // 接进来了,但 ln_calculation 没有使用
    input                                 bias_vld,                   // 接进来了,但 ln_calculation 没有使用

    output [AXI_DW-1:0]                   dat_out,                    // 结果:TOUT 个 FP16,没有反压
    output                                dat_out_vld,                // 比收数晚 6 拍
    input                                 credit_vld                  // 下游 FIFO 被取走一拍,还一个 credit

);

// 读命令:公共读 DMA,两层(内 → 外)。同一段输入 stage1 / stage2 各读一遍。
//   普通:通道组(偏移 += in_gstride)→ w 方向的突发(每个最多 (1 << log2_AXI_BURST_LEN) 个位置);
//   KV cache 模式(seg_m == 1 且组步长 in_gstride == 每拍字节数:只有一个位置、各通道组在内存里连续):
//     内层只走一次,外层改成沿通道组方向的突发 —— 次数 ⌈n_groups / (1 << log2_AXI_BURST_LEN)⌉,偏移每条加 (1 << log2_AXI_BURST_LEN) × 每拍字节数。
wire        rd_kv_mode = (seg_m == 1) & (in_gstride == (TOUT * MAX_DAT_DW / 8));
wire [15:0] rd_ch_n    = n_groups;  // 通道组数,补到 16 位
common_dma_rd #(
    .LEN_W     (log2_AXI_BURST_LEN),
    .BURST_LEN ((1 << log2_AXI_BURST_LEN)),
    .PIX_BYTES ((TOUT * MAX_DAT_DW / 8)),
    .NLVL      (2),
    .BLVL      (1),
    .CW        (16)
) u_rdma (
    .clk        (clk),
    .rst_n      (rst_n),
    .start      (start),
    .busy       (),
    .base       (in_base),
    .lvl_n      (rd_kv_mode ? {rd_ch_n, 16'd1} : {seg_m, rd_ch_n}),
    .lvl_stride ({32'd0, in_gstride}),
    .len_fix    ({log2_AXI_BURST_LEN{1'b0}}),
    .rd_req_vld (ln2mcif_rd_req_vld),
    .rd_req_rdy (ln2mcif_rd_req_rdy),
    .rd_req_pkt (ln2mcif_rd_req_pkt),
    .done       ()
);


wire [AXI_DW-1:0] original_feature;
wire              original_feature_vld;

ln_ctrl #(
    .TOUT               (TOUT),
    .log2_AXI_BURST_LEN (log2_AXI_BURST_LEN),
    .log2_Matrix_ch     (log2_Matrix_ch),
    .log2_Matrix_pixel  (log2_Matrix_pixel)
) u_ctrl
(
    .clk                  (clk),
    .rst_n                (rst_n),
    .start                (start),
    .credit_vld           (credit_vld),

    .n_groups        (n_groups),
    .h_in                 (h_in),
    .seg_m                 (seg_m),

    .rd_resp_vld          (mcif2ln_rd_resp_vld),
    .rd_resp_rdy          (mcif2ln_rd_resp_rdy),
    .rd_resp_pkt          (mcif2ln_rd_resp_pkt),
    .rd_fifo_pop          (ln_rd_fifo_pop),

    .original_feature     (original_feature),
    .original_feature_vld (original_feature_vld),
    .rd_mean_en           (rd_mean_en),
    .rd_mean_addr         (rd_mean_addr),

    .rd_wt_en             (rd_wt_en),
    .rd_wt_addr           (rd_wt_addr),
    .rd_bias_en           (rd_bias_en),
    .rd_bias_addr         (rd_bias_addr)
);


ln_calculation #(
    .TOUT               (TOUT),
    .MAX_DAT_DW         (MAX_DAT_DW),
    .MAX_Matrix_FP_DW   (MAX_Matrix_FP_DW),
    .log2_AXI_BURST_LEN (log2_AXI_BURST_LEN),
    .log2_Matrix_ch     (log2_Matrix_ch),
    .log2_Matrix_pixel  (log2_Matrix_pixel)
) u_calculation
(
    .clk                  (clk),
    .rst_n                (rst_n),
    .Layer_Norm_mode      (Layer_Norm_mode),

    .n_groups        (n_groups),
    .h_in                 (h_in),
    .seg_m                 (seg_m),
    .seg_m_valid             (seg_m_valid),

    .original_feature     (original_feature),
    .original_feature_vld (original_feature_vld),
    .mean                 (mean),
    .mean_vld             (mean_vld),
    .recip_deviation      (recip_deviation),
    .bias                 (bias),
    .wt                   (wt),
    .wt_vld               (wt_vld),
    .bias_vld             (bias_vld),

    .dat_out              (dat_out),
    .dat_out_vld          (dat_out_vld)
);


endmodule
