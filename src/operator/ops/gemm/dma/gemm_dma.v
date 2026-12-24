`include "MATRIX_defines.vh"

//=================================================================
// gemm_dma —— MVM 核的读侧 DMA 外壳:激活一路(gemm_dma_dat_top)、权重一路(gemm_dma_wt_top),这里只有连线和 busy 合并。
//   上级:gemm_top(实例 u_dma)。下级:gemm_dma_dat_top(实例 u_dma_dat_top)、gemm_dma_wt_top(实例 u_dma_wt_top)。
//   主要参数:TOUT、S_DAT_BUF_LOG2BITS / S_WT_BUF_LOG2BITS(两块缓存的容量),原样传给两个子模块;其余由它们推出。
//   对应 conv 的 ops/conv/dma/conv_dma.v(同样是纯连线层;这里多了 TRP / F2W 模式、INT4、bias、第二写口和 busy)。
//
//   dma_DAT_start / dma_wt_start  单拍;dma_dat_reuse=1 时数据 DMA 不启动(复用 DAT BUF 里上一次装好的激活)。
//   两路各自一组 MCIF 读通道(rd_req vld/rdy/pkt、rd_resp vld/rdy/pkt、rd_fifo_pop),直通到子模块。
//   dma2buf_DAT_* / dma2buf_WT_*(含第二写口 *2):对两块片上缓存的写口,没有反压。
//   wr_dat_rows(_updt) / wr_wt_addr_dma(_updt):装载进度,给 gemm_buf 里的 *_ack。
//   bias_dat:bias_en 时是权重流末尾追加读回的那一拍(TOUT 个 FP16),否则为 0。
//   dma_wt_busy:默认 = 权重 DMA 忙;定义 TRP_OP_MUTEX 时再或上数据 DMA 忙。
//   ⚠ 所以定义 TRP_OP_MUTEX 后这个名字里的 wt 就不准了(往上一直到 gemm_ctrl_top 都叫 dma_wt_busy)。
//=================================================================
module gemm_dma
#(
    parameter TOUT                  = 16,                                           // 一拍的通道数;例化方显式传(默认值不起作用,档位从顶层来)
    parameter S_DAT_BUF_LOG2BITS    = 20,                                              // DAT BUF 总容量 = 2^本值 bit,上层可设(默认 2^20)
    parameter S_WT_BUF_LOG2BITS     = 16,                                              // WT BUF 总容量 = 2^本值 bit,上层可设(默认 2^16)
    parameter LOG2_TOUT             = $clog2(TOUT),                                    // log2(TOUT),随 TOUT 算出
    parameter AXI_DW                = `MAX_DAT_DW * TOUT * `Tb,                        // 一拍 AXI 数据的位宽 = TOUT 个 FP16
    parameter S_TIN                 = TOUT,                                            // 输入并行度,恒 = TOUT(matrix 没有独立的 Tin)
    parameter S_DAT_BRAM_DEPTH      = ((1 << S_DAT_BUF_LOG2BITS) / S_TIN / `MAX_DAT_DW / `s_DAT_BRAM_NUM),  // DAT BUF 行数 = 总位数 / 一行(S_TIN 个 FP16)(Tout16 时 4096)
    parameter S_LOG2_DAT_BRAM_DEPTH = $clog2(S_DAT_BRAM_DEPTH),                        // DAT BUF 块内行地址位宽
    parameter S_WT_BRAM_WIDTH       = (`s_MAX_WT_DW * TOUT),                           // WT BUF 一行的位宽 = TOUT 个 FP16
    parameter S_WT_BRAM_DEPTH       = ((1 << S_WT_BUF_LOG2BITS) / S_WT_BRAM_WIDTH / `s_WT_BRAM_NUM),  // WT BUF 总行数 = 总位数 / 行宽(偶 / 奇两个 bank 各一半)
    parameter S_LOG2_WT_BRAM_DEPTH  = $clog2(S_WT_BRAM_DEPTH),                         // WT BUF 行地址位宽
    parameter S_LOG2_DAT_BUF_DEPTH  = (S_LOG2_DAT_BRAM_DEPTH + `s_log2_DAT_BRAM_NUM),  // DAT BUF 行地址位宽 = 块内地址位宽 + 块号位宽(块数恒 1)
    parameter MAX_DAT_DW            = `MAX_DAT_DW,                                     // 一个数据元素的位宽(FP16 = 16)
    parameter Tb                    = `Tb,                                             // 数据宽的倍数,宏 Tb 恒为 1
    parameter log2_AXI_BURST_LEN    = `log2_AXI_BURST_LEN,                             // 命令包里 len 字段的位宽 = log2(AXI_BURST_LEN)
    parameter log2_Matrix_ch        = `log2_Matrix_ch,                                 // 通道数字段的位宽,宏 log2_Matrix_ch(16)
    parameter log2_Matrix_pixel     = `log2_Matrix_pixel,                              // token 数 / head 数字段的位宽,宏 log2_Matrix_pixel(16)
    parameter s_MAX_WT_DW           = `s_MAX_WT_DW,                                    // 一个权重元素的位宽(FP16 = 16)
    parameter GEMM_WT_PREFETCH      = 0,  // 下一个 head 预取的读命令条数(0 = 不预取;见 gemm_dma_wt_f2w)
    parameter GEMM_WT_RD_DW         = 0                                              // 权重装载收数宽度(见 gemm_dma_wt_f2w)
)
(
    input                                 clk,                       // 时钟
    input                                 rst_n,                     // 复位,低有效

    input                                 abt_mode,                  // 1 = TRP 模式(= abt_working)
    input                                 aw_mode,                  // 1 = F2W 模式(= aw_working)
    input                                 int4_en,                   // FMT.wt_fmt = INT4:aw 的权重是 INT4
    input                                 wt_rd2_ok,                 // 1 = 本 op 的权重地址按宽拍对齐(宽装载可用)
    input                                     wt_pf_ok,             // 1 = 还有下一个 head、可以预取它的权重读(gemm_ctrl_top 给)
    input      [31:0]                         wt_pf_base,           // 下一个 head 的权重基址
    input                                 dma_DAT_start,             // 激活 DMA 启动脉冲(= 批 的 start),dma_dat_reuse = 1 时被屏蔽
    input                                 dma_wt_start,              // 权重 DMA 启动脉冲(= 批 的 start)
    output                                bias_pending,              // 这次 start 带 bias,而 bias 那一拍还没有收下(gemm_top 用它挡住权重读,见 gemm_dma_wt_top 第 2 段)
    output                                dma_wt_busy,               // 权重 DMA 的命令侧、scatter、bias 任一在忙(TRP_OP_MUTEX 时还含数据 DMA)

    input  [log2_Matrix_ch-1:0]           k_pad,                      // 输入通道数,已向上取整到 TOUT 的倍数(CSR k 取整)
    input  [log2_Matrix_pixel-1:0]        m,                       // W 维大小 = m(CSR m),激活 token 数
    input  [log2_Matrix_pixel-1:0]        act_per_wt,                       // H 维大小 = 一次 批 的 A head 数(CSR act_per_wt_minus1 + 1)
    input  [log2_Matrix_pixel-1:0]        wt_rows,                // wt_rows:权重 DMA 每组的行数(abt 是 n = key token 数,aw 是 k = 输入通道数)
    input  [log2_Matrix_ch-LOG2_TOUT-1:0] k_groups,             // 输入通道组数 = ceil(k_pad / TOUT)
    input  [log2_Matrix_ch-LOG2_TOUT-1:0] n_groups,            // 输出通道组数 = ceil(n_pad / TOUT)

    input  [32-1:0]                       act_base,      // 本 批 的激活基址(字节):初值 CSR act_base,每个 批 加一次 head 偏移
    input  [32-1:0]                       act_hstride,    // CSR act_hstride:相邻 A head 的地址步长(字节);0 触发激活复用
    input  [32-1:0]                       act_gstride,    // CSR act_gstride:激活相邻通道组的地址步长(字节)
    input  [32-1:0]                       wt_base,              // 本 批 的权重基址(字节):初值 CSR wt_base,每个 批 加 wt_hstride
    input  [32-1:0]                       wt_gstride,            // CSR wt_gstride:权重相邻通道组的地址步长(字节)

    // ---- per-channel bias fold(照 LN,融进 wt DMA 末段)----
    input                                 bias_en,                   // 1 = 权重读完后追加读 1 拍 bias(CSR mode.post.bias_en)
    input  [32-1:0]                       bias_base_addr,            // 本批 bias 那一拍的 DRAM 地址(字节):初值 CSR bias_base,每批加一拍
    output [`MAX_BN_DW*TOUT*Tb-1:0]       bias_dat,                  // bias_en 时是锁存的那一拍 bias(TOUT 个 FP16),否则全 0

    input                                 dma_dat_reuse,             // 1 = 本 批 不读激活,沿用 DAT BUF 里上一次的(act_hstride = 0 且不是 op 的第一个 批)

    // rd CMD to MCIF (dat)
    output                                dma2mcif_dat_rd_req_vld,   // MCIF 读请求:有效
    input                                 dma2mcif_dat_rd_req_rdy,   // MCIF 读请求:就绪
    output [log2_AXI_BURST_LEN+32+32-1:0] dma2mcif_dat_rd_req_pkt,   // {len = 拍数-1, 基址[31:0], 偏移[31:0]},MCIF 读 基址+偏移
    // rd response from MCIF (dat)
    input                                 mcif2dma_dat_rd_resp_vld,  // MCIF 读响应(数据):有效
    output                                mcif2dma_dat_rd_resp_rdy,  // = 激活 skid FIFO 不满(与 working 无关)
    input  [AXI_DW-1:0]                   mcif2dma_dat_rd_resp_pkt,  // 一拍读数据:一个 token 的一个通道组(TOUT 个 FP16)
    output                                dma2mcif_dat_rd_fifo_pop,  // 每收下一拍给一拍,归还 MCIF 的读 credit

    // rd CMD to MCIF (wt)
    output                                dma2mcif_wt_rd_req_vld,    // MCIF 读请求:有效
    input                                 dma2mcif_wt_rd_req_rdy,    // MCIF 读请求:就绪
    output [log2_AXI_BURST_LEN+32+32-1:0] dma2mcif_wt_rd_req_pkt,    // {len = 拍数-1, 基址[31:0], 偏移[31:0]},MCIF 读 基址+偏移;bias 那条是 {0, bias_base_addr, 0}
    // rd response from MCIF (wt)
    input                                 mcif2dma_wt_rd_resp_vld,   // MCIF 读响应(数据):有效
    output                                mcif2dma_wt_rd_resp_rdy,   // INT4 时 = 解压器 in_rdy;否则 = 两个 scatter 的 rdy 汇聚,bias 相位时恒 1
    input  [AXI_DW-1:0]                   mcif2dma_wt_rd_resp_pkt,   // 一拍读数据:TOUT 个 FP16 权重;INT4 时是 scale 拍或 4·TOUT 个 INT4;末尾的 bias 拍是 TOUT 个 FP16
    output                                dma2mcif_wt_rd_fifo_pop,   // 每收下一拍给一拍,归还 MCIF 的读 credit
    output                                dma2mcif_wt2_rd_req_vld,   // 读口 2(GEMM_WT_RD_DW = 两行 时 F2W 的 FP16 权重):命令有效
    input                                 dma2mcif_wt2_rd_req_rdy,   // 读口 2:命令就绪
    output [log2_AXI_BURST_LEN+32+32-1:0] dma2mcif_wt2_rd_req_pkt,   // 读口 2:{len = 宽拍拍数-1, 基址, 偏移}
    input                                 mcif2dma_wt2_rd_resp_vld,  // 读口 2:响应有效
    output                                mcif2dma_wt2_rd_resp_rdy,  // 读口 2:响应就绪
    input  [2*AXI_DW-1:0]                 mcif2dma_wt2_rd_resp_pkt,  // 读口 2:一拍两行权重(低半偶行)
    output                                dma2mcif_wt2_rd_fifo_pop,  // 读口 2:每收下一拍给一拍,归还 credit

    // dat to BUF
    output                                dma2buf_DAT_wr_en,         // DAT BUF 写使能,一拍写一行;在 skid FIFO 出队的下一拍
    output [S_LOG2_DAT_BUF_DEPTH-1:0]     dma2buf_DAT_wr_addr,       // DAT BUF 写行号 = chin·act_per_wt·m + hin·m + win
    output [S_TIN*MAX_DAT_DW*Tb-1:0]      dma2buf_DAT_wr_data,       // 一个 token 的一个通道组:TOUT 个 FP16,原样来自读响应

    // row information to BUF
    output                                wr_dat_rows_updt,          // 一拍:又一个 head 的数据全部写进了 DAT BUF
    output [2*log2_Matrix_pixel-1:0]      wr_dat_rows,               // 至今装完的 A 行数 = (head 号 + 1)·m,与 _updt 同拍有效

    // wt to BUF
    output                                dma2buf_WT_wr_en,          // WT BUF 主写口写使能,一拍写一行
    output [S_LOG2_WT_BRAM_DEPTH-1:0]     dma2buf_WT_wr_addr,        // WT BUF 写行号(最低位选偶 / 奇 bank)
    output [S_TIN*s_MAX_WT_DW-1:0]        dma2buf_WT_wr_data,        // 一行权重:TOUT 个 FP16(TRP 一行 = 一个 key token,F2W 一行 = 一个输入通道)
    // wt to BUF, second write port (INT4 pair)
    output                                dma2buf_WT_wr_en2,         // 第二写口写使能,只在 F2W + INT4 时与主口同拍为 1
    output [S_LOG2_WT_BRAM_DEPTH-1:0]     dma2buf_WT_wr_addr2,       // 第二写口行号 = 主口 + 1(奇)
    output [S_TIN*s_MAX_WT_DW-1:0]        dma2buf_WT_wr_data2,       // 第二写口那一行的 TOUT 个 FP16
    // wt information to BUF
    output                                wr_wt_addr_updt,           // 一拍:wr_wt_addr_dma 有新值(TRP 每个 burst 一次,F2W 每写一拍一次)
    output [S_LOG2_WT_BRAM_DEPTH-1:0]     wr_wt_addr_dma             // 权重 DMA 最近一次上报的已写行号(INT4 报奇的那一行)
);

// TRP_OP_MUTEX 时 dma_wt_busy 还或上数据 DMA 忙(末尾第 3 段):gemm_ctrl_top 用它挂起 op 的 start、批 推进和 op 完成,
//   这样也会等激活的尾巴拍全部写进 DAT BUF 再放行,模式位不会在激活还没收完时落下。
wire dat_busy_w;  // gemm_dma_dat_top 的数据 DMA 忙(start 到 dma_dat_done,或有读命令在发)
wire wt_busy_w;   // gemm_dma_wt_top 的权重 DMA 忙

gemm_dma_dat_top #(
    .TOUT               (TOUT),
    .S_DAT_BUF_LOG2BITS (S_DAT_BUF_LOG2BITS),
    .MAX_DAT_DW         (MAX_DAT_DW),
    .Tb                 (Tb),
    .log2_AXI_BURST_LEN (log2_AXI_BURST_LEN),
    .log2_Matrix_ch     (log2_Matrix_ch),
    .log2_Matrix_pixel  (log2_Matrix_pixel)
) u_dma_dat_top
(
    .clk                    (clk),
    .rst_n                  (rst_n),
    .start                  (dma_DAT_start & (~dma_dat_reuse)),
    .dma_dat_busy           (dat_busy_w),

    // from CSR
    .m                    (m),
    .act_per_wt                    (act_per_wt),
    .k_groups          (k_groups),
    .act_base   (act_base),
    .act_hstride (act_hstride),
    .act_gstride (act_gstride),

    // rd CMD to MCIF
    .rd_req_vld             (dma2mcif_dat_rd_req_vld),
    .rd_req_rdy             (dma2mcif_dat_rd_req_rdy),
    .rd_req_pkt             (dma2mcif_dat_rd_req_pkt),

    // rd response from MCIF
    .rd_resp_vld            (mcif2dma_dat_rd_resp_vld),
    .rd_resp_rdy            (mcif2dma_dat_rd_resp_rdy),
    .rd_resp_pkt            (mcif2dma_dat_rd_resp_pkt),
    .rd_fifo_pop            (dma2mcif_dat_rd_fifo_pop),

    // dat to BUF
    .dma2buf_DAT_wr_en      (dma2buf_DAT_wr_en),
    .dma2buf_DAT_wr_addr    (dma2buf_DAT_wr_addr),
    .dma2buf_DAT_wr_data    (dma2buf_DAT_wr_data),

    // row information to BUF
    .wr_dat_rows_updt       (wr_dat_rows_updt),
    .wr_dat_rows            (wr_dat_rows)
);

gemm_dma_wt_top #(
    .TOUT               (TOUT),
    .S_WT_BUF_LOG2BITS  (S_WT_BUF_LOG2BITS),
    .Tb                 (Tb),
    .log2_AXI_BURST_LEN (log2_AXI_BURST_LEN),
    .log2_Matrix_ch     (log2_Matrix_ch),
    .log2_Matrix_pixel  (log2_Matrix_pixel),
    .s_MAX_WT_DW        (s_MAX_WT_DW),
    .GEMM_WT_RD_DW      (GEMM_WT_RD_DW),
    .GEMM_WT_PREFETCH   (GEMM_WT_PREFETCH)
) u_dma_wt_top
(
    .clk                 (clk),
    .rst_n               (rst_n),
    .abt_mode            (abt_mode),
    .aw_mode            (aw_mode),
    .int4_en             (int4_en),
    .wt_rd2_ok           (wt_rd2_ok),
    .wt_pf_ok            (wt_pf_ok),
    .wt_pf_base           (wt_pf_base),

    // from CSR
    .start               (dma_wt_start),
    .dma_wt_busy         (wt_busy_w),
    .bias_pending        (bias_pending),

    .k_pad                (k_pad),
    .wt_rows          (wt_rows),
    .k_groups       (k_groups),
    .n_groups      (n_groups),
    .wt_base        (wt_base),
    .wt_gstride      (wt_gstride),
    .bias_en             (bias_en),
    .bias_base_addr      (bias_base_addr),
    .bias_dat            (bias_dat),

    // rd CMD to MCIF
    .rd_req_vld          (dma2mcif_wt_rd_req_vld),
    .rd_req_rdy          (dma2mcif_wt_rd_req_rdy),
    .rd_req_pkt          (dma2mcif_wt_rd_req_pkt),

    // rd response from MCIF
    .rd_resp_vld         (mcif2dma_wt_rd_resp_vld),
    .rd_resp_rdy         (mcif2dma_wt_rd_resp_rdy),
    .rd_resp_pkt         (mcif2dma_wt_rd_resp_pkt),
    .rd_fifo_pop         (dma2mcif_wt_rd_fifo_pop),
    .rd2_req_vld         (dma2mcif_wt2_rd_req_vld),
    .rd2_req_rdy         (dma2mcif_wt2_rd_req_rdy),
    .rd2_req_pkt         (dma2mcif_wt2_rd_req_pkt),
    .rd2_resp_vld        (mcif2dma_wt2_rd_resp_vld),
    .rd2_resp_rdy        (mcif2dma_wt2_rd_resp_rdy),
    .rd2_resp_pkt        (mcif2dma_wt2_rd_resp_pkt),
    .rd2_fifo_pop        (dma2mcif_wt2_rd_fifo_pop),

    // wt to BUF
    .dma2buf_WT_wr_en    (dma2buf_WT_wr_en),
    .dma2buf_WT_wr_addr  (dma2buf_WT_wr_addr),
    .dma2buf_WT_wr_data  (dma2buf_WT_wr_data),
    .dma2buf_WT_wr_en2   (dma2buf_WT_wr_en2),
    .dma2buf_WT_wr_addr2 (dma2buf_WT_wr_addr2),
    .dma2buf_WT_wr_data2 (dma2buf_WT_wr_data2),

    // wt information to BUF
    .wr_wt_addr_updt     (wr_wt_addr_updt),
    .wr_wt_addr_dma      (wr_wt_addr_dma)
);

// 数据 DMA 忙只在 TRP_OP_MUTEX 时并进 dma_wt_busy(理由见 dat_busy_w 声明处);不定义时 dma_wt_busy 只看权重 DMA。
`ifdef TRP_OP_MUTEX
assign dma_wt_busy = wt_busy_w | dat_busy_w;
`else
assign dma_wt_busy = wt_busy_w;
`endif

endmodule
