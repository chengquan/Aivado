`include "CONV_defines.vh"
//=================================================================
// conv_dma_wt_cmd —— 权重的读命令发生器。被 conv_dma_wt 例化。
//   从偏移 0 起顺序发 total_burst_nums_minus1+1 条读命令:每条 WT_AXI_BURST_LEN 拍,偏移每条加
//   AXI_DW*WT_AXI_BURST_LEN/8 字节;最后一条的长度字段取 last_burst_len(上层已经算成拍数减 1)。
//   rd_req_pkt = {len, wt_base_addr[32], 偏移[32]};rd_req_vld = working(start 置位,最后一条命令发出后清零)。
//   只发命令,读回的数据由 conv_dma_wt2buf 收。
//   ⚠ 输入 wt_size_in_bits 没有人读。
//   ⚠ total_transfer_nums==0 时 burst_cnt_is_max_now 恒为 0:这时一旦 start,working 不会自己清零。
//=================================================================
module conv_dma_wt_cmd #
(
    parameter TOUT                  = 8,                       // 输出通道并行度,一组 TOUT 个通道(默认档 8,CNN 档 32)
    parameter DAT_DW                = 8,                       // 激活位宽:INT8 档 8,FP 档 16
    parameter Tb                    = 1,                       // 并行份数,恒 1
    parameter WT_AXI_BURST_LEN      = `WT_AXI_BURST_LEN,       // 一条权重读命令最多几拍(128)
    parameter log2_AXI_BURST_LEN    = `log2_AXI_BURST_LEN,     // 读写命令长度字段的位宽(128 拍 → 7)
    parameter log2_WT_AXI_BURST_LEN = `log2_WT_AXI_BURST_LEN,  // 权重读命令长度字段的位宽(128 拍 → 7)
    parameter AXI_DW                = DAT_DW * TOUT * Tb       // 对外 AXI 数据宽 = DAT_DW·TOUT 位,一拍 = 一个像素的 TOUT 个激活
)
(
    input                                 clk,                      // 时钟
    input                                 rst_n,                    // 复位,低有效

    // from CSR
    input                                 start,                    // 启动脉冲,一拍
    input  [31:0]                         wt_size_in_bits,          // 权重总位数(CSR reg12),没有人读
    input  [32-1:0]                       total_transfer_nums,      // 权重一共几拍(一拍 AXI_DW 位)
    input  [32-1:0]                       total_burst_nums_minus1,  // 权重读命令条数减 1
    input  [log2_WT_AXI_BURST_LEN-1:0]    last_burst_len,           // 最后一条权重读命令的拍数减 1
    input  [32-1:0]                       wt_base_addr,             // 权重在 DRAM 的基址,字节(CSR reg11;reg14 拆分时是本趟的)

    // rd CMD to MCIF
    output                                rd_req_vld,               // MCIF 读请求:有效
    input                                 rd_req_rdy,               // MCIF 读请求:就绪
    output [log2_AXI_BURST_LEN+32+32-1:0] rd_req_pkt                // 读命令 {拍数-1, 基址[31:0], 偏移[31:0]}
);

reg  [32-1:0] burst_cnt;
reg  [32-1:0] burst_cnt_bias;
wire          burst_cnt_is_max_now = (total_transfer_nums == 0 ? 0 : (burst_cnt == total_burst_nums_minus1));
wire          burst_cnt_will_update_now = rd_req_vld & rd_req_rdy;
always @(posedge clk or negedge rst_n)
    if (~rst_n)
    begin
        burst_cnt <= 0;
        burst_cnt_bias <= 0;
    end
    else
        if (burst_cnt_will_update_now)
        begin
            if (burst_cnt_is_max_now)
            begin
                burst_cnt <= 0;
                burst_cnt_bias <= 0;
            end
            else
            begin
                burst_cnt <= burst_cnt + 1;
                burst_cnt_bias <= burst_cnt_bias + (AXI_DW * WT_AXI_BURST_LEN) / 8;
            end
        end
reg  working;
wire done = burst_cnt_will_update_now & burst_cnt_is_max_now;
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        working <= 1'b0;
    else
        if (start)
            working <= 1'b1;
        else
            if (done)
                working <= 1'b0;

assign rd_req_vld = working;
wire [31:0]                      cmd_addr = burst_cnt_bias;
wire [log2_WT_AXI_BURST_LEN-1:0] cmd_len = burst_cnt_is_max_now ? last_burst_len : (WT_AXI_BURST_LEN - 1);
assign rd_req_pkt = {cmd_len, wt_base_addr, cmd_addr};

endmodule
