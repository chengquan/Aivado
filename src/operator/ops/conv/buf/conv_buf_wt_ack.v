`include "CONV_defines.vh"
//=================================================================
// conv_buf_wt_ack(文件名是 conv_buf_wt_ack.v)—— 产生权重读请求的 rd_wt_addr_rdy。被 conv_buf 例化。
//   rdy = vld & 已经有权重写进来过 & wt_ch_go & 请求的地址 ≤ DMA 报上来的已写最高地址(wr_wt_addr_dma)。
//   buf_init 且 dma_wt_reuse=0 时进度清零;dma_wt_reuse=1 时保留上一次的进度。
//=================================================================
module conv_buf_wt_ack #
(
    parameter LOG2_WT_BUF_DEPTH = 13  // 权重 SRAM 地址位宽 = 块内地址位宽 + 块号位宽(conv_top 按档位传,13 只是占位)
)
(
    input                          clk,              // 时钟
    input                          rst_n,            // 复位,低有效

    // from CSR
    input                          buf_init,         // 取数进度清零脉冲(CSR reg33 bit2)
    input                          dma_wt_reuse,     // 1 = 不搬权重,沿用 SRAM 里上一次的(CSR reg25 bit0)

    // wt information from DMA
    input                          wr_wt_addr_updt,  // = 写使能,wr_wt_addr_dma 更新的那一拍
    input  [LOG2_WT_BUF_DEPTH-1:0] wr_wt_addr_dma,   // 已写进权重 SRAM 的最高行地址

    // 'go' from conv_buf_pace
    input                          wt_ch_go,         // 1 = 放行权重读:领先不到两套且信用不为 0

    // rd_wt_addr from FSM
    input                          rd_wt_addr_vld,
    input  [LOG2_WT_BUF_DEPTH-1:0] rd_wt_addr,       // 权重读地址 = 权重 SRAM 行号(低 LOG2_WT_BRAM_NUM 位是块号)
    output                         rd_wt_addr_rdy,   // = vld & 地址已写到 & wt_ch_go,组合

    // 配置错误寄存器(reg 39):只读地引出「权重 SRAM 里已有一次装载的数据」
    output                         wt_loaded         // = existing_data
);

reg                         existing_data;
reg [LOG2_WT_BUF_DEPTH-1:0] wt_addr_now;
always @(posedge clk or negedge rst_n)
    if (~rst_n)
    begin
        wt_addr_now <= 'd0;
        existing_data <= 1'b0;
    end
    else
        if (buf_init & (~dma_wt_reuse))
        begin
            wt_addr_now <= 'd0;
            existing_data <= 1'b0;
        end
        else
            if (wr_wt_addr_updt)
            begin
                wt_addr_now <= wr_wt_addr_dma;
                existing_data <= 1'b1;
            end

assign rd_wt_addr_rdy = rd_wt_addr_vld & existing_data & wt_ch_go & (rd_wt_addr <= wt_addr_now);
assign wt_loaded = existing_data;

endmodule
