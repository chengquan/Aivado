`include "MATRIX_defines.vh"
`include "acc_dbg.vh"

//=================================================================
// gemm_buf_wt_ack —— 权重读请求的放行:FSM 要的那一行是否已经写进 WT BUF。
//   上级:gemm_buf。无下级。
//   主要参数:S_WT_BUF_LOG2BITS(WT BUF 容量,决定地址位宽 S_LOG2_WT_BRAM_DEPTH)。
//
//   rd_wt_rdy(组合)= vld & existing_data & wt_go & (rd_wt_addr <= wt_addr_now)
//     existing_data  权重 DMA 至少上报过一次(wr_wt_addr_updt);
//     wt_addr_now    权重 DMA【最近一次】上报的写地址 wr_wt_addr_dma。
//   buf_init 时清装载状态。
//   ⚠ wt_addr_now 不是「已写过的最大地址」而是「最近上报的地址」:放行是否正确,取决于权重 DMA 上报的地址
//     单调不减、且它之前的行都已写好。gemm_dma_wt_f2w 对最后一个 burst 的处理(超出本组行数的拍不写也不上报)
//     就是为了不打破这一点,见该文件第 3 段。
//=================================================================
module gemm_buf_wt_ack
#(
    parameter TOUT                 = 16,                   // 一拍的通道数;例化方显式传(默认值不起作用,档位从顶层来)
    parameter S_WT_BUF_LOG2BITS    = 16,                      // WT BUF 总容量 = 2^本值 bit,上层可设(默认 2^16)
    parameter S_WT_BRAM_WIDTH      = (`s_MAX_WT_DW * TOUT),   // WT BUF 一行的位宽 = TOUT 个 FP16
    parameter S_WT_BRAM_DEPTH      = ((1 << S_WT_BUF_LOG2BITS) / S_WT_BRAM_WIDTH / `s_WT_BRAM_NUM),  // WT BUF 总行数 = 总位数 / 行宽(偶 / 奇两个 bank 各一半)
    parameter S_LOG2_WT_BRAM_DEPTH = $clog2(S_WT_BRAM_DEPTH)  // WT BUF 行地址位宽
)
(
    input                             clk,              // 时钟
    input                             rst_n,            // 复位,低有效

    input                             buf_init,         // 单拍:一次 批 的 start,清装载状态

    // wt information from DMA
    input                             wr_wt_addr_updt,  // 一拍:wr_wt_addr_dma 有新值(TRP 每个 burst 一次,F2W 每写一拍一次)
    input  [S_LOG2_WT_BRAM_DEPTH-1:0] wr_wt_addr_dma,   // 权重 DMA 最近一次上报的已写行号(INT4 报奇的那一行)

    input                             wt_go,            // 1 = 节流放行权重读(gemm_buf_pace)

    input                             rd_wt_vld,        // 权重读请求 vld = 工作中
    input  [S_LOG2_WT_BRAM_DEPTH-1:0] rd_wt_addr,       // WT BUF 读行号
    output                            rd_wt_rdy         // = vld & 该行已写到 & wt_go,组合
);

reg                            existing_data;
reg [S_LOG2_WT_BRAM_DEPTH-1:0] wt_addr_now;
always @(posedge clk or negedge rst_n)
    if (~rst_n)
    begin
        wt_addr_now <= 'd0;
        existing_data <= 1'b0;
    end
    else
        if (buf_init)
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

assign rd_wt_rdy = rd_wt_vld & existing_data & wt_go & (rd_wt_addr <= wt_addr_now);

// 调试探针(只在定义 ACC_DBG 时引到 ILA):权重读挂住时看是没登记过(existing_data)、地址还没写到,还是没有新的上报。
`ACC_DBG_PROBE wire dbg_wtExistData = existing_data;
`ACC_DBG_PROBE wire dbg_wtAddrLE    = (rd_wt_addr <= wt_addr_now);
`ACC_DBG_PROBE wire dbg_wtUpdt      = wr_wt_addr_updt;
`ACC_DBG_PROBE wire [S_LOG2_WT_BRAM_DEPTH-1:0] dbg_rdWtAddr  = rd_wt_addr;
`ACC_DBG_PROBE wire [S_LOG2_WT_BRAM_DEPTH-1:0] dbg_wtAddrNow = wt_addr_now;

endmodule
