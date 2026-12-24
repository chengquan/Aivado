`include "CONV_defines.vh"
//=================================================================
// conv_dma_wt —— 权重搬运。纯连线:conv_dma_wt_cmd(发读命令)+ conv_dma_wt2buf(收数据、攒成行、写 SRAM)。
//   被 conv_dma 例化。两个子模块共用同一个 start;done 来自 conv_dma_wt2buf(数据全部写进 SRAM)。
//   ⚠ 输入 wt_size_in_bits 只转给 conv_dma_wt_cmd,那里没有人读;真正用的是上层算好的
//     total_transfer_nums / total_burst_nums_minus1 / last_burst_len。
//=================================================================
module conv_dma_wt #
(
    parameter TOUT        = 8,                                                          // 输出通道并行度,一组 TOUT 个通道(默认档 8,CNN 档 32)
    parameter TIN         = 16,                                                         // 输入通道并行度(conv_top 传)
    parameter DAT_DW      = 8,                                                          // 激活位宽:INT8 档 8,FP 档 16
    parameter Tb          = 1,                                                          // 并行份数,恒 1
    parameter AXI_DW      = DAT_DW * TOUT * Tb,                                         // 对外 AXI 数据宽 = DAT_DW·TOUT 位,一拍 = 一个像素的 TOUT 个激活
    parameter WT_DW       = 8,                                                          // 权重位宽:INT8 档 8,FP 档 4
    parameter WT_BRAM_NUM = ((AXI_DW / WT_DW / TIN) > 0 ? (AXI_DW / WT_DW / TIN) : 1),  // ≥1保护(窄AXI靠wt2buf factor攒笔补足)
    // WT total bit budget (log2) — the settable knob; default == global macro.
    parameter WT_BUF_LOG2BITS       = 20,                                                    // 权重 SRAM 总位数的 log2(容量旋钮,默认 20)
    parameter SINGLE_WT_BRAM_DEPTH  = (1 << WT_BUF_LOG2BITS) / (WT_DW * TIN) / WT_BRAM_NUM,  // 每块权重 SRAM 的行数(一行 `I8_WT_BRAM_WIDTH 位)
    parameter LOG2_WT_BUF_DEPTH     = $clog2(SINGLE_WT_BRAM_DEPTH) + $clog2(WT_BRAM_NUM),    // 权重 SRAM 地址位宽 = 块内地址位宽 + 块号位宽
    parameter log2_AXI_BURST_LEN    = `log2_AXI_BURST_LEN,                                   // 读写命令长度字段的位宽(128 拍 → 7)
    parameter log2_WT_AXI_BURST_LEN = `log2_WT_AXI_BURST_LEN                                 // 权重读命令长度字段的位宽(128 拍 → 7)
)
(
    input                                 clk,                      // 时钟
    input                                 rst_n,                    // 复位,低有效

    // from CSR
    input                                 start,                    // 启动脉冲,一拍
    input  [31:0]                         wt_size_in_bits,          // 权重总位数(CSR reg12),没有人读
    input  [31:0]                         wt_base_addr,             // 权重在 DRAM 的基址,字节(CSR reg11;reg14 拆分时是本趟的)
    input  [32-1:0]                       total_transfer_nums,      // 权重一共几拍(一拍 AXI_DW 位)
    input  [32-1:0]                       total_burst_nums_minus1,  // 权重读命令条数减 1
    input  [log2_WT_AXI_BURST_LEN-1:0]    last_burst_len,           // 最后一条权重读命令的拍数减 1

    // to CSR
    output                                done,                     // 权重收完:最后一组攒齐的那一拍(下一拍写 SRAM),一拍脉冲

    // rd CMD to MCIF
    output                                rd_req_vld,               // MCIF 读请求:有效
    input                                 rd_req_rdy,               // MCIF 读请求:就绪
    output [log2_AXI_BURST_LEN+32+32-1:0] rd_req_pkt,               // 读命令 {拍数-1, 基址[31:0], 偏移[31:0]}

    // rd response from MCIF
    input                                 rd_resp_vld,              // MCIF 读响应(数据):有效
    output                                rd_resp_rdy,              // MCIF 读响应(数据):就绪
    input  [AXI_DW-1:0]                   rd_resp_pkt,              // 读回的一拍权重,AXI_DW 位
    output                                rd_fifo_pop,              // 每收下一拍给一拍,还 MCIF 一个信用

    // wt to BUF
    output                                dma2buf_WT_wr_en,         // 权重 SRAM 写使能,一拍写一组 WT_BRAM_NUM 行
    output [LOG2_WT_BUF_DEPTH-1:0]        dma2buf_WT_wr_addr,       // 这一组第一行的地址 = 组号·WT_BRAM_NUM

`ifdef MULTI_WT_BUF
    output [WT_BRAM_NUM*TIN*WT_DW-1:0]    dma2buf_WT_wr_data,       // 一组 WT_BRAM_NUM 行,先收到的拍在低位
`else
    output [TIN*WT_DW-1:0]                dma2buf_WT_wr_data,       // 一行 TIN 个权重,先收到的拍在低位
`endif

    // wt information to BUF
    output                                wr_wt_addr_updt,          // = 写使能,wr_wt_addr_dma 更新的那一拍
    output [LOG2_WT_BUF_DEPTH-1:0]        wr_wt_addr_dma            // 已写进权重 SRAM 的最高行地址
);

conv_dma_wt_cmd #(.TOUT(TOUT), .DAT_DW(DAT_DW), .Tb(Tb),
            .log2_AXI_BURST_LEN    (log2_AXI_BURST_LEN),
            .log2_WT_AXI_BURST_LEN (log2_WT_AXI_BURST_LEN),
            .AXI_DW(AXI_DW)) u_dma_wt
(
    .clk                     (clk),
    .rst_n                   (rst_n),

    // from CSR
    .start                   (start),
    .wt_size_in_bits         (wt_size_in_bits),
    .total_transfer_nums     (total_transfer_nums),
    .total_burst_nums_minus1 (total_burst_nums_minus1),
    .last_burst_len          (last_burst_len),
    .wt_base_addr            (wt_base_addr),

    // rd CMD to MCIF
    .rd_req_vld              (rd_req_vld),
    .rd_req_rdy              (rd_req_rdy),
    .rd_req_pkt              (rd_req_pkt)
);

conv_dma_wt2buf #(.TOUT(TOUT),
            .TIN                  (TIN),
            .DAT_DW               (DAT_DW),
            .WT_DW                (WT_DW),
            .AXI_DW               (AXI_DW),
            .WT_BRAM_NUM          (WT_BRAM_NUM),
            .WT_BUF_LOG2BITS      (WT_BUF_LOG2BITS),
            .SINGLE_WT_BRAM_DEPTH (SINGLE_WT_BRAM_DEPTH),
            .LOG2_WT_BUF_DEPTH(LOG2_WT_BUF_DEPTH)) u_wt2buf
(
    .clk                 (clk),
    .rst_n               (rst_n),

    // from CSR
    .start               (start),
    .total_transfer_nums (total_transfer_nums),
    // to CSR
    .done                (done),

    // rd response from MCIF
    .rd_resp_vld         (rd_resp_vld),
    .rd_resp_rdy         (rd_resp_rdy),
    .rd_resp_pkt         (rd_resp_pkt),
    .rd_fifo_pop         (rd_fifo_pop),

    // wt to BUF
    .dma2buf_WT_wr_en    (dma2buf_WT_wr_en),
    .dma2buf_WT_wr_addr  (dma2buf_WT_wr_addr),
    .dma2buf_WT_wr_data  (dma2buf_WT_wr_data),

    // wt information to BUF
    .wr_wt_addr_updt     (wr_wt_addr_updt),
    .wr_wt_addr_dma      (wr_wt_addr_dma)
);

endmodule
