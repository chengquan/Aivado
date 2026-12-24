`include "CONV_defines.vh"
//=================================================================
// conv_dma_dat_line —— 深 AXI_BURST_LEN、宽 TOUT*DAT_DW 位的简单双口 RAM(同步写;读使能有效时下一拍出数据)。
//   conv_dma_dat2buf 的行缓存(实例 mem[j].u_tp_dat_mem);名字里的 tp 是 temp。没有复位。
//=================================================================
module conv_dma_dat_line #
(
    parameter TOUT               = 8,                    // 输出通道并行度,一组 TOUT 个通道(默认档 8,CNN 档 32)
    parameter DAT_DW             = 8,                    // 激活位宽:INT8 档 8,FP 档 16
    parameter Tb                 = 1,                    // 并行份数,恒 1
    parameter log2_AXI_BURST_LEN = `log2_AXI_BURST_LEN,  // 读写命令长度字段的位宽(128 拍 → 7)
    parameter AXI_BURST_LEN      = `AXI_BURST_LEN        // 一条读写命令最多几拍(128)
)
(
    input                               clk,    // 时钟

    input                               wr_en,  // 写使能
    input      [log2_AXI_BURST_LEN-1:0] waddr,  // 写地址 = 这一拍在 burst 内的序号
    input      [TOUT*DAT_DW*Tb-1:0]     wdata,  // 一拍激活:一个像素的 TOUT 个激活(INT8 / FP16)

    input                               rd_en,  // 读使能,下一拍出 rdata
    input      [log2_AXI_BURST_LEN-1:0] raddr,  // 读地址 = 这一拍在 burst 内的序号
    output reg [TOUT*DAT_DW*Tb-1:0]     rdata   // rd_en 之后一拍有效;只在 rd_en 时更新
);

reg [TOUT*DAT_DW*Tb-1:0] mem[AXI_BURST_LEN-1:0];

always @(posedge clk)
    if (wr_en)
        mem[waddr] <= wdata;

always @(posedge clk)
    if (rd_en)
        rdata <= mem[raddr];

endmodule
