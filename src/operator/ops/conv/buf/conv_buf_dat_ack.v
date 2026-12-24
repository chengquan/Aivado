`include "CONV_defines.vh"
//=================================================================
// conv_buf_dat_ack(文件名是 conv_buf_dat_ack.v)—— 产生激活读请求的 rd_feature_data_rdy。被 conv_buf 例化。
//   rdy = vld & 已经有数据搬进来过 & dat_ch_go & 请求的行可用。
//   「行可用」= 请求的行号 ≤ DMA 报上来的已搬完行号(wr_dat_hin_num),或者这一行是 padding
//   (行号的符号位为 1,或 ≥ Hin)。所以搬运和计算可以重叠:行搬到哪,FSM 就能读到哪。
//   buf_init 且 dma_dat_reuse=0 时进度清零;dma_dat_reuse=1 时保留上一次的进度。
//   ⚠ wr_dat_hin_num_now 装的是行号,位宽用的是 log2_W(与 log2_H 现在相等)。
//=================================================================
module conv_buf_dat_ack #
(
    parameter log2_H = `log2_H,  // 高度 / 行号的位宽
    parameter log2_W = `log2_W   // 宽度 / 列号的位宽
)
(
    input               clk,                  // 时钟
    input               rst_n,                // 复位,低有效

    // from CSR
    input               buf_init,             // 取数进度清零脉冲(CSR reg33 bit2)
    input  [log2_H-1:0] Hin,                  // 输入高度,像素(CSR reg4)
    input               dma_dat_reuse,        // 1 = 不搬激活,沿用 SRAM 里上一次的(CSR reg25 bit1)

    // row information from DMA
    input               wr_dat_hin_num_updt,  // 一拍:wr_dat_hin_num 这一行已全部写进 SRAM
    input  [log2_H-1:0] wr_dat_hin_num,       // 刚搬完的行号,与 _updt 同拍有效

    // 'go' from conv_buf_pace
    input               dat_ch_go,            // 1 = 放行激活读:权重已领先且信用不为 0

    // axis from FSM
    input               rd_feature_data_vld,
    input  [log2_H:0]   rd_feature_hin,       // 读坐标:输入行号,多 1 位当符号位(负数是 padding)
    output              rd_feature_data_rdy,  // = vld & 行已搬到(或是 padding)& dat_ch_go,组合

    // 配置错误寄存器(reg 39):只读地引出两个状态,给 conv_top 判断「沿用(reuse)的前提成不成立」
    output              dat_loaded,           // = existing_data:激活 SRAM 里已有一次装载的数据
    output [log2_W-1:0] dat_rows_now          // = wr_dat_hin_num_now:已写完的最新行号
);

reg              existing_data;
reg [log2_W-1:0] wr_dat_hin_num_now;
always @(posedge clk or negedge rst_n)
    if (~rst_n)
    begin
        wr_dat_hin_num_now <= 'd0;
        existing_data <= 1'b0;
    end
    else
        if (buf_init & (~dma_dat_reuse))
        begin
            wr_dat_hin_num_now <= 'd0;
            existing_data <= 1'b0;
        end
        else
            if (wr_dat_hin_num_updt)
            begin
                wr_dat_hin_num_now <= wr_dat_hin_num;
                existing_data <= 1'b1;
            end

wire rd_hin_avail = (rd_feature_hin[log2_H-1:0] <= wr_dat_hin_num_now) | rd_feature_hin[log2_H] | (rd_feature_hin[log2_H-1:0] >= Hin);
assign rd_feature_data_rdy = rd_feature_data_vld & existing_data & dat_ch_go & rd_hin_avail;
assign dat_loaded   = existing_data;
assign dat_rows_now = wr_dat_hin_num_now;

endmodule
