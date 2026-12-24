`include "CONV_defines.vh"
//=================================================================
// conv_dma —— 把激活和权重从 DRAM 搬进两块片上 SRAM。纯连线:conv_dma_dat + conv_dma_wt。
//   被 conv_top 例化(实例 u_dma),两档共用;激活位宽 DAT_DW、权重位宽 WT_DW 由 conv_top 按档传。
//
//   两路各自:读命令 → MCIF(dma2mcif_*_rd_req_*,vld/rdy);读响应 ← MCIF(mcif2dma_*_rd_resp_*,vld/rdy,
//     每消费一拍给一次 *_rd_fifo_pop);SRAM 写口 dma2buf_*_wr_*(没有握手);进度 wr_dat_hin_num / wr_wt_addr_dma。
//   dma_dat_reuse / dma_wt_reuse 为 1 时对应的 start 被屏蔽:这一路不搬,SRAM 里留着上一次的内容。
//
//   ⚠ reuse=1 时被屏蔽的那一路也不会给 done(dma_dat_done / dma_wt_done);common_conv_launch 的性能计数
//     因此在 reuse 时不置那一路的工作位(否则那一路的工作位会一直不清)。
//   ⚠ 没有人读的输入:Kx、CHin_div_Tout、single_dat_buf_num;wt_size_in_bits 一路传到 conv_dma_wt_cmd 也没有人读。
//     参数 DAT_BRAM_NUM / DAT_BRAM_DEPTH / LOG2_DAT_BRAM_NUM / LOG2_DAT_BRAM_DEPTH 一路传到 conv_dma_dat2buf,那里不用。
//=================================================================
module conv_dma #
(
    parameter TOUT      = 8,                   // 输出通道并行度,一组 TOUT 个通道(默认档 8,CNN 档 32)
    parameter LOG2_TOUT = $clog2(TOUT),        // log2(TOUT);分组靠移位,TOUT 须是 2 的幂
    parameter TIN       = 16,                  // 输入通道并行度(conv_top 传)
    parameter LOG2_TIN  = $clog2(TIN),         // log2(TIN);分组靠移位,TIN 须是 2 的幂
    parameter DAT_DW    = 8,                   // 激活位宽:INT8 档 8,FP 档 16
    parameter Tb        = 1,                   // 并行份数,恒 1
    parameter AXI_DW    = DAT_DW * TOUT * Tb,  // 对外 AXI 数据宽 = DAT_DW·TOUT 位,一拍 = 一个像素的 TOUT 个激活
    parameter WT_RD_DW  = AXI_DW,              // 权重读口一拍几位:缺省 = AXI_DW;512 时权重走壳里单独的 512 位读口(conv_shell)
    // 激活缓存的容量参数(conv_top 按档位算好传下来)
    parameter DAT_BRAM_NUM        = 1,                                        // 激活 SRAM 块数(只往下传,conv_dma_dat2buf 没用到)
    parameter DAT_BRAM_DEPTH      = (1 << 20) / TIN / DAT_DW / DAT_BRAM_NUM,  // 激活 SRAM 阵列深度(只往下传,conv_dma_dat2buf 没用到)
    parameter LOG2_DAT_BRAM_NUM   = $clog2(DAT_BRAM_NUM),                     // 激活 SRAM 块号位宽(只往下传,conv_dma_dat2buf 没用到)
    parameter LOG2_DAT_BRAM_DEPTH = $clog2(DAT_BRAM_DEPTH),                   // 激活 SRAM 块内地址位宽(只往下传,conv_dma_dat2buf 没用到)
    parameter LOG2_DAT_BUF_DEPTH  = LOG2_DAT_BRAM_DEPTH + LOG2_DAT_BRAM_NUM,  // 激活 SRAM 地址位宽 = 块内地址位宽 + 块号位宽
    // 权重缓存的容量参数(conv_top 按档位算好传下来)
    // TOUT -> WT_BRAM_NUM (Tout-coupled), WT_BUF_LOG2BITS = total bit budget knob.
    parameter WT_BUF_LOG2BITS      = 20,                                                         // 权重 SRAM 总位数的 log2(容量旋钮,默认 20)
    parameter WT_DW                = 8,                                                          // 权重位宽:INT8 档 8,FP 档 4
    parameter WT_BRAM_NUM          = ((AXI_DW / WT_DW / TIN) > 0 ? (AXI_DW / WT_DW / TIN) : 1),  // ≥1保护(窄AXI靠wt2buf factor攒笔补足)
    parameter SINGLE_WT_BRAM_DEPTH = (1 << WT_BUF_LOG2BITS) / (WT_DW * TIN) / WT_BRAM_NUM,       // 每块权重 SRAM 的行数(一行 `I8_WT_BRAM_WIDTH 位)
    parameter LOG2_WT_BUF_DEPTH    = $clog2(SINGLE_WT_BRAM_DEPTH) + $clog2(WT_BRAM_NUM),         // 权重 SRAM 地址位宽 = 块内地址位宽 + 块号位宽
    // Formerly-global macros promoted to parameters (defaults == global macros).
    parameter log2_CH               = `log2_CH,               // 通道数 / 通道号的位宽
    parameter log2_H                = `log2_H,                // 高度 / 行号的位宽
    parameter log2_W                = `log2_W,                // 宽度 / 列号的位宽
    parameter log2_K                = `log2_K,                // 核尺寸 Kx / Ky 的位宽
    parameter log2_AXI_BURST_LEN    = `log2_AXI_BURST_LEN,    // 读写命令长度字段的位宽(128 拍 → 7)
    parameter log2_WT_AXI_BURST_LEN = `log2_WT_AXI_BURST_LEN  // 权重读命令长度字段的位宽(128 拍 → 7)
)
(
    input                                 clk,                           // 时钟
    input                                 rst_n,                         // 复位,低有效

    input                                 dma_DAT_start,                 // 激活搬运启动脉冲(CSR reg33 bit0),dma_dat_reuse=1 时被屏蔽
    input                                 dma_WT_start,                  // 权重搬运启动脉冲(CSR reg33 bit1),dma_wt_reuse=1 时被屏蔽
    output                                dma_dat_done,                  // 激活收完:最后一拍被收下的那一拍,一拍脉冲
    output                                dma_wt_done,                   // 权重收完:最后一组攒齐的那一拍(下一拍写 SRAM),一拍脉冲

    input  [log2_K-1:0]                   Kx,                            // 核宽(CSR reg23),没有人读
    input  [log2_W-1:0]                   Win,                           // 输入宽度,像素(CSR reg3)
    input  [log2_H-1:0]                   Hin,                           // 输入高度,像素(CSR reg4)
    input  [log2_W+log2_H-1:0]            Hin_x_Win,                     // Hin·Win,激活 SRAM 里一个 Tin 组占的行数
    input  [log2_CH-LOG2_TOUT-1:0]        CHin_div_Tout,                 // ceil(CHin / TOUT),没有人读
    input  [log2_CH-LOG2_TIN-1:0]         CHin_div_Tin,                  // 输入通道的 Tin 组数 = ceil(CHin / TIN)
    input  [log2_CH-LOG2_TOUT-1:0]        CHin_res_Tin_div_Tout_minus1,  // 最后一个 Tin 组有几个 Tout 片,减 1
    input  [32-1:0]                       dat_base_addr,                 // 输入特征图在 DRAM 的基址,字节(CSR reg10)
    input  [32-1:0]                       surface_stride_in,             // 输入面间距:相邻两组 TOUT 通道相隔几字节(CSR reg29)
    input  [32-1:0]                       line_stride_in,                // 输入行间距,字节(CSR reg30)
    input  [LOG2_DAT_BRAM_NUM-1:0]        single_dat_buf_num,            // 没有人读(conv_top 里也没有驱动)
    input  [32-1:0]                       wt_size_in_bits,               // 权重总位数(CSR reg12),没有人读
    input  [32-1:0]                       total_transfer_nums,           // 权重一共几拍(一拍 AXI_DW 位)
    input  [32-1:0]                       total_burst_nums_minus1,       // 权重读命令条数减 1
    input  [log2_WT_AXI_BURST_LEN-1:0]    last_burst_len,                // 最后一条权重读命令的拍数减 1
    input  [31:0]                         wt_base_addr,                  // 权重在 DRAM 的基址,字节(CSR reg11;reg14 拆分时是本趟的)
    input                                 dma_dat_reuse,                 // 1 = 不搬激活,沿用 SRAM 里上一次的(CSR reg25 bit1)
    input                                 dma_wt_reuse,                  // 1 = 不搬权重,沿用 SRAM 里上一次的(CSR reg25 bit0)

    // rd CMD to MCIF (dat)
    output                                dma2mcif_dat_rd_req_vld,       // MCIF 读请求:有效
    input                                 dma2mcif_dat_rd_req_rdy,       // MCIF 读请求:就绪
    output [log2_AXI_BURST_LEN+32+32-1:0] dma2mcif_dat_rd_req_pkt,       // 读命令 {拍数-1, 基址[31:0], 偏移[31:0]}

    // rd response from MCIF (dat)
    input                                 mcif2dma_dat_rd_resp_vld,      // MCIF 读响应(数据):有效
    output                                mcif2dma_dat_rd_resp_rdy,      // MCIF 读响应(数据):就绪
    input  [AXI_DW-1:0]                   mcif2dma_dat_rd_resp_pkt,      // 读回的一拍:一个像素的 TOUT 个激活(INT8 / FP16),通道 0 在低位
    output                                dma2mcif_dat_rd_fifo_pop,      // 每收下一拍给一拍,还 MCIF 一个信用

    // rd CMD to MCIF (wt)
    output                                dma2mcif_wt_rd_req_vld,        // MCIF 读请求:有效
    input                                 dma2mcif_wt_rd_req_rdy,        // MCIF 读请求:就绪
    output [log2_AXI_BURST_LEN+32+32-1:0] dma2mcif_wt_rd_req_pkt,        // 读命令 {拍数-1, 基址[31:0], 偏移[31:0]}

    // rd response from MCIF (wt)
    input                                 mcif2dma_wt_rd_resp_vld,       // MCIF 读响应(数据):有效
    output                                mcif2dma_wt_rd_resp_rdy,       // MCIF 读响应(数据):就绪
    input  [WT_RD_DW-1:0]                 mcif2dma_wt_rd_resp_pkt,       // 读回的一拍权重,WT_RD_DW 位
    output                                dma2mcif_wt_rd_fifo_pop,       // 每收下一拍给一拍,还 MCIF 一个信用

    // dat to BUF
    output                                dma2buf_DAT_wr_en,             // 激活 SRAM 写使能,一拍写一个字;比对应的读响应晚 1 拍
    output [LOG2_DAT_BUF_DEPTH-1:0]       dma2buf_DAT_wr_addr,           // 激活 SRAM 写地址 = chin·Hin_x_Win + hin·Win + win
    output [TIN*DAT_DW*Tb-1:0]            dma2buf_DAT_wr_data,           // 一个像素的 TIN 个激活(一个 Tin 组),组内通道 0 在低位

    // row information to BUF
    output                                wr_dat_hin_num_updt,           // 一拍:wr_dat_hin_num 这一行已全部写进 SRAM
    output [log2_W-1:0]                   wr_dat_hin_num,                // ⚠ 行号,位宽却用 log2_W(与 log2_H 现在相等)
    output                                wr_dat_chin_num_updt,          // 一拍:一个 Tin 组的一段搬完(取数侧没有人读)
    output [log2_CH-1:0]                  wr_dat_chin_num,               // 刚搬完的 Tin 组号,与 _updt 同拍有效(取数侧没有人读)

    // wt to BUF
    output                                dma2buf_WT_wr_en,              // 权重 SRAM 写使能,一拍写一组 WT_BRAM_NUM 行
    output [LOG2_WT_BUF_DEPTH-1:0]        dma2buf_WT_wr_addr,            // 这一组第一行的地址 = 组号·WT_BRAM_NUM

`ifdef MULTI_WT_BUF
    output [WT_BRAM_NUM*TIN*WT_DW-1:0]    dma2buf_WT_wr_data,            // 一组 WT_BRAM_NUM 行,先收到的拍在低位
`else
    output [TIN*WT_DW-1:0]                dma2buf_WT_wr_data,            // 一行 TIN 个权重,先收到的拍在低位
`endif
    // wt information to BUF
    output                                wr_wt_addr_updt,               // = 写使能,wr_wt_addr_dma 更新的那一拍
    output [LOG2_WT_BUF_DEPTH-1:0]        wr_wt_addr_dma                 // 已写进权重 SRAM 的最高行地址
);

conv_dma_dat #
(
    .TOUT                (TOUT),
    .LOG2_TOUT           (LOG2_TOUT),
    .TIN                 (TIN),
    .LOG2_TIN            (LOG2_TIN),
    .AXI_DW              (AXI_DW),
    .DAT_BRAM_NUM        (DAT_BRAM_NUM),
    .DAT_BRAM_DEPTH      (DAT_BRAM_DEPTH),
    .LOG2_DAT_BRAM_NUM   (LOG2_DAT_BRAM_NUM),
    .LOG2_DAT_BRAM_DEPTH (LOG2_DAT_BRAM_DEPTH),
    .LOG2_DAT_BUF_DEPTH  (LOG2_DAT_BUF_DEPTH),
    .DAT_DW              (DAT_DW),
    .Tb                  (Tb),
    .log2_CH             (log2_CH),
    .log2_H              (log2_H),
    .log2_W              (log2_W),
    .log2_AXI_BURST_LEN  (log2_AXI_BURST_LEN)
) u_dma_dat_top
(
    .clk                          (clk),
    .rst_n                        (rst_n),

    // from CSR
    .start                        (dma_DAT_start & (~dma_dat_reuse)),
    .Win                          (Win),
    .Hin                          (Hin),
    .Hin_x_Win                    (Hin_x_Win),
    .CHin_div_Tin                 (CHin_div_Tin),
    .CHin_res_Tin_div_Tout_minus1 (CHin_res_Tin_div_Tout_minus1),
    .dat_base_addr                (dat_base_addr),
    .surface_stride_in            (surface_stride_in),
    .line_stride_in               (line_stride_in),

    // to CSR
    .dma_dat_done                 (dma_dat_done),

    // rd CMD to MCIF
    .rd_req_vld                   (dma2mcif_dat_rd_req_vld),
    .rd_req_rdy                   (dma2mcif_dat_rd_req_rdy),
    .rd_req_pkt                   (dma2mcif_dat_rd_req_pkt),

    // rd response from MCIF
    .rd_resp_vld                  (mcif2dma_dat_rd_resp_vld),
    .rd_resp_rdy                  (mcif2dma_dat_rd_resp_rdy),
    .rd_resp_pkt                  (mcif2dma_dat_rd_resp_pkt),
    .rd_fifo_pop                  (dma2mcif_dat_rd_fifo_pop),

    // dat to BUF
    .dma2buf_DAT_wr_en            (dma2buf_DAT_wr_en),
    .dma2buf_DAT_wr_addr          (dma2buf_DAT_wr_addr),
    .dma2buf_DAT_wr_data          (dma2buf_DAT_wr_data),

    // row information to BUF
    .wr_dat_hin_num_updt          (wr_dat_hin_num_updt),
    .wr_dat_hin_num               (wr_dat_hin_num),
    .wr_dat_chin_num_updt         (wr_dat_chin_num_updt),
    .wr_dat_chin_num              (wr_dat_chin_num)
);

conv_dma_wt #(.TOUT(TOUT),
                .TIN                  (TIN),
                .AXI_DW               (WT_RD_DW),   // 权重这一路按权重读口的宽度数拍、攒行
                .WT_BRAM_NUM          (WT_BRAM_NUM),
                .WT_BUF_LOG2BITS      (WT_BUF_LOG2BITS),
                .SINGLE_WT_BRAM_DEPTH (SINGLE_WT_BRAM_DEPTH),
                .LOG2_WT_BUF_DEPTH    (LOG2_WT_BUF_DEPTH),
                .DAT_DW               (DAT_DW),
                .WT_DW                (WT_DW),
                .Tb                   (Tb),
                .log2_AXI_BURST_LEN   (log2_AXI_BURST_LEN),
                .log2_WT_AXI_BURST_LEN(log2_WT_AXI_BURST_LEN)) u_dma_wt_top
(
    .clk                     (clk),
    .rst_n                   (rst_n),

    // from CSR
    .start                   (dma_WT_start & (~dma_wt_reuse)),

    .wt_size_in_bits         (wt_size_in_bits),
    .wt_base_addr            (wt_base_addr),
    .total_transfer_nums     (total_transfer_nums),
    .total_burst_nums_minus1 (total_burst_nums_minus1),
    .last_burst_len          (last_burst_len),
    // to CSR
    .done                    (dma_wt_done),

    // rd CMD to MCIF
    .rd_req_vld              (dma2mcif_wt_rd_req_vld),
    .rd_req_rdy              (dma2mcif_wt_rd_req_rdy),
    .rd_req_pkt              (dma2mcif_wt_rd_req_pkt),

    // rd response from MCIF
    .rd_resp_vld             (mcif2dma_wt_rd_resp_vld),
    .rd_resp_rdy             (mcif2dma_wt_rd_resp_rdy),
    .rd_resp_pkt             (mcif2dma_wt_rd_resp_pkt),
    .rd_fifo_pop             (dma2mcif_wt_rd_fifo_pop),

    // wt to BUF
    .dma2buf_WT_wr_en        (dma2buf_WT_wr_en),
    .dma2buf_WT_wr_addr      (dma2buf_WT_wr_addr),
    .dma2buf_WT_wr_data      (dma2buf_WT_wr_data),

    // wt information to BUF
    .wr_wt_addr_updt         (wr_wt_addr_updt),
    .wr_wt_addr_dma          (wr_wt_addr_dma)
);

endmodule
