`include "MATRIX_defines.vh"

//=================================================================
// gemm_dma_dat_top —— 激活读 DMA:命令发生器(公共读 DMA common_dma_rd)+ 响应接收 gemm_dat2buf,外加一个「数据 DMA 忙」标志。
//   上级:gemm_dma。下级:common_dma_rd(实例 u_dma_dat)、gemm_dat2buf(实例 u_dat2buf)。
//   主要参数:TOUT、S_DAT_BUF_LOG2BITS(DAT BUF 容量),原样传给两个子模块。
//   对应 conv 的 ops/conv/dma/conv_dma_dat.v(连线层);这里多了 dma_dat_busy。
//
//   start 同时启动两个子模块:u_dma_dat 发完全部读命令就停,gemm_dat2buf 收完全部响应拍时给 dma_dat_done。
//   dma_dat_busy = dat_busy_hold | rd_req_vld,dat_busy_hold 从 start 置位到 dma_dat_done。
//     上层只在定义 TRP_OP_MUTEX 时才用它(并进 dma_wt_busy)。
//=================================================================
module gemm_dma_dat_top
#(
    parameter TOUT                  = 16,                                           // 一拍的通道数;例化方显式传(默认值不起作用,档位从顶层来)
    parameter S_DAT_BUF_LOG2BITS    = 20,                                              // DAT BUF 总容量 = 2^本值 bit,上层可设(默认 2^20)
    parameter LOG2_TOUT             = $clog2(TOUT),                                    // log2(TOUT),随 TOUT 算出
    parameter AXI_DW                = `MAX_DAT_DW * TOUT * `Tb,                        // 一拍 AXI 数据的位宽 = TOUT 个 FP16
    parameter S_TIN                 = TOUT,                                            // 输入并行度,恒 = TOUT(matrix 没有独立的 Tin)
    parameter S_DAT_BRAM_DEPTH      = ((1 << S_DAT_BUF_LOG2BITS) / S_TIN / `MAX_DAT_DW / `s_DAT_BRAM_NUM),  // DAT BUF 行数 = 总位数 / 一行(S_TIN 个 FP16)(Tout16 时 4096)
    parameter S_LOG2_DAT_BRAM_DEPTH = $clog2(S_DAT_BRAM_DEPTH),                        // DAT BUF 块内行地址位宽
    parameter S_LOG2_DAT_BUF_DEPTH  = (S_LOG2_DAT_BRAM_DEPTH + `s_log2_DAT_BRAM_NUM),  // DAT BUF 行地址位宽 = 块内地址位宽 + 块号位宽(块数恒 1)
    parameter MAX_DAT_DW            = `MAX_DAT_DW,                                     // 一个数据元素的位宽(FP16 = 16)
    parameter Tb                    = `Tb,                                             // 数据宽的倍数,宏 Tb 恒为 1
    parameter log2_AXI_BURST_LEN    = `log2_AXI_BURST_LEN,                             // 命令包里 len 字段的位宽 = log2(AXI_BURST_LEN)
    parameter log2_Matrix_ch        = `log2_Matrix_ch,                                 // 通道数字段的位宽,宏 log2_Matrix_ch(16)
    parameter log2_Matrix_pixel     = `log2_Matrix_pixel                               // token 数 / head 数字段的位宽,宏 log2_Matrix_pixel(16)
)
(
    input                                 clk,                     // 时钟
    input                                 rst_n,                   // 复位,低有效
    input                                 start,                   // 启动脉冲,一拍

    // from CSR
    input  [log2_Matrix_pixel-1:0]        m,                     // W 维大小 = m(CSR m),激活 token 数
    input  [log2_Matrix_pixel-1:0]        act_per_wt,                     // H 维大小 = 一次 批 的 A head 数(CSR act_per_wt_minus1 + 1)
    input  [log2_Matrix_ch-LOG2_TOUT-1:0] k_groups,           // 输入通道组数 = ceil(k_pad / TOUT)

    input  [32-1:0]                       act_base,    // 本 批 的激活基址(字节):初值 CSR act_base,每个 批 加一次 head 偏移
    input  [32-1:0]                       act_hstride,  // CSR act_hstride:相邻 A head 的地址步长(字节);0 触发激活复用
    input  [32-1:0]                       act_gstride,  // CSR act_gstride:激活相邻通道组的地址步长(字节)

    // to CSR
    output                                dma_dat_busy,            // data-side hold-done: DMA active (start→dma_dat_done) | rd_req_vld

    // rd CMD to MCIF
    output                                rd_req_vld,              // MCIF 读请求:有效
    input                                 rd_req_rdy,              // MCIF 读请求:就绪
    output [log2_AXI_BURST_LEN+32+32-1:0] rd_req_pkt,              // {len = 拍数-1, 基址[31:0], 偏移[31:0]},MCIF 读 基址+偏移

    // rd response from MCIF
    input                                 rd_resp_vld,             // MCIF 读响应(数据):有效
    output                                rd_resp_rdy,             // = 激活 skid FIFO 不满(与 working 无关)
    input  [AXI_DW-1:0]                   rd_resp_pkt,             // 一拍读数据:一个 token 的一个通道组(TOUT 个 FP16)
    output                                rd_fifo_pop,             // 每收下一拍给一拍,归还 MCIF 的读 credit

    // dat to BUF
    output                                dma2buf_DAT_wr_en,       // DAT BUF 写使能,一拍写一行;在 skid FIFO 出队的下一拍
    output [S_LOG2_DAT_BUF_DEPTH-1:0]     dma2buf_DAT_wr_addr,     // DAT BUF 写行号 = chin·act_per_wt·m + hin·m + win
    output [S_TIN*MAX_DAT_DW*Tb-1:0]      dma2buf_DAT_wr_data,     // 一个 token 的一个通道组:TOUT 个 FP16,原样来自读响应

    // row information to BUF
    output                                wr_dat_rows_updt,        // 一拍:又一个 head 的数据全部写进了 DAT BUF
    output [2*log2_Matrix_pixel-1:0]      wr_dat_rows              // 至今装完的 A 行数 = (head 号 + 1)·m,与 _updt 同拍有效
);
wire dma_dat_done;

// 激活读命令:公共读 DMA,三层(内 → 外):k 组(偏移 += act_gstride)→ 一个 head 的 m 个 token 切成的突发
//   → head(偏移 += act_hstride)。start 之后一拍一条,发完就停(rd_req_vld = busy)。
wire [15:0] rd_k_n = k_groups;  // k 组数,补到 16 位
common_dma_rd #(
    .LEN_W     (log2_AXI_BURST_LEN),
    .PIX_BYTES (AXI_DW / 8),
    .NLVL      (3),
    .BLVL      (1),
    .CW        (16)
) u_dma_dat (
    .clk        (clk),
    .rst_n      (rst_n),
    .start      (start),
    .busy       (),
    .base       (act_base),
    .lvl_n      ({act_per_wt, m, rd_k_n}),
    .lvl_stride ({act_hstride, 32'd0, act_gstride}),
    .len_fix    ({log2_AXI_BURST_LEN{1'b0}}),
    .rd_req_vld (rd_req_vld),
    .rd_req_rdy (rd_req_rdy),
    .rd_req_pkt (rd_req_pkt),
    .done       ()
);


gemm_dat2buf #(
    .TOUT               (TOUT),
    .S_DAT_BUF_LOG2BITS (S_DAT_BUF_LOG2BITS),
    .MAX_DAT_DW         (MAX_DAT_DW),
    .Tb                 (Tb),
    .log2_AXI_BURST_LEN (log2_AXI_BURST_LEN),
    .log2_Matrix_ch     (log2_Matrix_ch),
    .log2_Matrix_pixel  (log2_Matrix_pixel)
) u_dat2buf
(
    .clk                 (clk),
    .rst_n               (rst_n),

    // from CSR
    .start               (start),
    .m                 (m),
    .act_per_wt                 (act_per_wt),
    .k_groups       (k_groups),

    // to CSR
    .dma_dat_done        (dma_dat_done),

    // rd response from MCIF
    .rd_resp_vld         (rd_resp_vld),
    .rd_resp_rdy         (rd_resp_rdy),
    .rd_resp_pkt         (rd_resp_pkt),
    .rd_fifo_pop         (rd_fifo_pop),

    // dat to BUF
    .dma2buf_DAT_wr_en   (dma2buf_DAT_wr_en),
    .dma2buf_DAT_wr_addr (dma2buf_DAT_wr_addr),
    .dma2buf_DAT_wr_data (dma2buf_DAT_wr_data),


    // row information to BUF
    .wr_dat_rows_updt    (wr_dat_rows_updt),
    .wr_dat_rows         (wr_dat_rows)
);

// 数据 DMA 忙 = start 到 dma_dat_done 之间,或有读命令在发(与权重侧的 dma_wt_busy 对应)。
//   gemm_ctrl_top 若只等权重 DMA,模式位可能在激活的尾巴拍还在路上时落下,那些拍在 matrix_group 的读响应复用里
//   走 default,DAT BUF 装不满,阵列等不到数。只在 TRP_OP_MUTEX 时由 gemm_dma 并进 dma_wt_busy。
reg dat_busy_hold;
always @(posedge clk or negedge rst_n)
    if (~rst_n)             dat_busy_hold <= 1'b0;
    else if (start)        dat_busy_hold <= 1'b1;
    else if (dma_dat_done) dat_busy_hold <= 1'b0;
assign dma_dat_busy = dat_busy_hold | rd_req_vld;

endmodule
