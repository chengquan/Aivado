`include "MATRIX_defines.vh"
//=================================================================
// ln_mean_var_sram —— 每个像素的 {mean, 1/σ}(各 FP20,共 40 位)的片上缓存,深度 AXI_BURST_LEN。
//   名字里的 deviation 存的是标准差的倒数(端口名 recip_deviation_*)。
//   谁例化它:ln_top(u_onchip_sram)。它例化:common_misc_center_buf(u_center_buf)。
//   写口:stage1 每算完一个像素写一次(dat_in_vld;wr_addr = 段内像素号)。
//   读口:stage2 给 rd_en / rd_addr,下一拍 dat_out_vld = 1 并给出 mean_dat_out / recip_deviation_dat_out;
//         dat_out_vld = 0 时两个输出强制为 0。
//   地址口是 log2_Matrix_pixel 位宽,只用到低 log2_AXI_BURST_LEN 位(一段最多 AXI_BURST_LEN 个像素)。
//=================================================================

module ln_mean_var_sram
#(
    parameter AXI_BURST_LEN      = `AXI_BURST_LEN,       // 缓存深度 = 一段最多几个像素(默认 128)
    parameter MAX_Matrix_FP_DW   = `MAX_Matrix_FP_DW,    // 内部浮点 FP20 的位宽(20)
    parameter log2_AXI_BURST_LEN = `log2_AXI_BURST_LEN,  // 缓存地址位宽 = log2(AXI_BURST_LEN)
    parameter log2_Matrix_pixel  = `log2_Matrix_pixel    // 行数 / 像素数字段的位宽,宏 log2_Matrix_pixel(16)
)
(
    input clk,         // 时钟
    input rst_n,       // 复位,低有效

    // dat from stage-1
    input dat_in_vld,  // 写使能:stage1 每算完一个像素一拍
     input [MAX_Matrix_FP_DW-1:0] mean_dat_in,             // mean(FP20),存在高 20 位
     input [MAX_Matrix_FP_DW-1:0] recip_deviation_dat_in,  // 1/σ(FP20),存在低 20 位
    input  [log2_Matrix_pixel-1:0] wr_addr,                  // 段内像素号,只用低 log2_AXI_BURST_LEN 位

    input                          rd_en,                    // 读使能,下一拍出数
    input  [log2_Matrix_pixel-1:0] rd_addr,                  // 段内像素号,只用低 log2_AXI_BURST_LEN 位
    output [MAX_Matrix_FP_DW-1:0]  mean_dat_out,             // rd_en 的下一拍给出;无效时为 0
    output [MAX_Matrix_FP_DW-1:0]  recip_deviation_dat_out,  // rd_en 的下一拍给出;无效时为 0
    output                         dat_out_vld               // = rd_en 延 1 拍
);

wire [MAX_Matrix_FP_DW*2-1:0] wr_dat = {mean_dat_in, recip_deviation_dat_in};
wire [MAX_Matrix_FP_DW*2-1:0] rd_dat;
wire                          rd_dat_vld;


common_misc_center_buf  #
(
   .DATA_WIDTH (MAX_Matrix_FP_DW * 2),
   .DEPTH      (AXI_BURST_LEN),
   .log2_DEPTH (log2_AXI_BURST_LEN)
)u_center_buf
(
    .clk        (clk),
    .rst_n      (rst_n),

    // Wr Port
    .wr_en      (dat_in_vld),
    .wr_addr    (wr_addr[log2_AXI_BURST_LEN-1:0]),
    .wr_dat     (wr_dat),

    // Rd Port
    .rd_en      (rd_en),
    .rd_addr    (rd_addr[log2_AXI_BURST_LEN-1:0]),
    .rd_dat_vld (rd_dat_vld),
    .rd_dat     (rd_dat)
);

assign mean_dat_out = rd_dat_vld ? rd_dat[MAX_Matrix_FP_DW*2-1:MAX_Matrix_FP_DW*1] : 0;
assign recip_deviation_dat_out = rd_dat_vld ? rd_dat[MAX_Matrix_FP_DW*1-1:0] : 0;
assign dat_out_vld = rd_dat_vld;

endmodule
