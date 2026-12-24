`include "CONV_defines.vh"
//=================================================================
// conv_post_res —— 后处理链的残差级。被 conv_post_top 例化(u_activation_resadd_top)。
//   例化:common_dma_rd u_resadd_rdma(残差的读命令)、u_hs_fifo_resadd : common_misc_hs_fifo(读回的残差,深 AXI_BURST_LEN)、
//         u_resadd_calculation : conv_post_res_calc(INT8 档饱和整数加 / 乘,FP 档 FP16 加 / 乘)。
//
//   ResAdd_mode=0:in_dat_* 组合直连 out_dat_*。
//   ResAdd_mode=1:in_dat(卷积输出,每通道 16 位槽)与 FIFO 里的残差(紧密排列的激活,AXI_DW 位)逐拍配对,
//     两路都有效才一起前进;结果仍是 16 位槽。全程 vld/rdy。
//   ResAdd_rd_fifo_pop:残差每被消费一拍给一次(MCIF 读口靠它把信用加回去)。
//   残差的读顺序必须与卷积输出的顺序一致(像素条在外、通道组在内),由读命令 u_resadd_rdma 的层次(通道组在内、像素条在外)保证;
//   残差在 DRAM 里必须是没有行 padding 的(行间距 = Wout × 一个像素的字节数),两档相同。
//=================================================================
module conv_post_res #
(
    parameter PREC               = "INT8",                // 档,传给 conv_post_res_calc
    parameter TOUT               = 8,                    // 输出通道并行度,一组 TOUT 个通道(默认档 8,CNN 档 32)
    parameter LOG2_TOUT          = $clog2(TOUT),         // log2(TOUT);分组靠移位,TOUT 须是 2 的幂
    parameter DAT_DW             = 8,                    // 激活位宽:INT8 档 8,FP 档 16
    parameter Tb                 = 1,                    // 并行份数,恒 1
    parameter AXI_DW             = DAT_DW * TOUT * Tb,   // 对外 AXI 数据宽 = DAT_DW·TOUT 位,一拍 = 一个像素的 TOUT 个激活
    parameter AXI_BURST_LEN      = `AXI_BURST_LEN,       // 残差 FIFO 的深度(128)
    parameter MAX_BN_DW          = `MAX_BN_DW,           // 输出每通道一个槽的位宽(16),INT8 档 INT8 符号扩展在低 8 位、FP 档一个 FP16
    parameter log2_AXI_BURST_LEN = `log2_AXI_BURST_LEN,  // 读写命令长度字段的位宽(128 拍 → 7)
    parameter log2_CH            = `log2_CH,             // 通道数 / 通道号的位宽
    parameter log2_H             = `log2_H,              // 高度 / 行号的位宽
    parameter log2_W             = `log2_W               // 宽度 / 列号的位宽
)
(
    input                                 clk,                         // 时钟
    input                                 rst_n,                       // 复位,低有效
    input                                 start,                       // 残差读启动脉冲(CSR reg33 bit10)
    input                                 ResAdd_mode,                 // 1 = 走残差级,0 = 直通;电平,ResAdd_start 置位、写回完成清零
    input                                 ew_mode,                     // 残差级:0 = 饱和加,1 = 饱和乘(CSR reg16 bit1)

    // from REG
    input  [log2_W-1:0]                   Wout,                        // 输出宽度,像素(CSR reg5)
    input  [log2_H-1:0]                   Hout,                        // 输出高度,像素(CSR reg6)
    input  [log2_CH-LOG2_TOUT-1:0]        CHout_div_Tout,              // 输出通道组数 = ceil(CHout / TOUT)
    input  [31:0]                         ResAdd_dat_base_addr,        // 残差在 DRAM 的基址,字节(CSR reg27)
    input  [31:0]                         ResAdd_surface_stride_in,    // 残差面间距:相邻两组 TOUT 通道相隔几字节(取 CSR reg31)
    input  [31:0]                         ResAdd_line_stride_in,       // 残差行间距(取 CSR reg32),没有人读
    input                                 ResAdd_relu_en,              // 1 = 残差运算之后负数截 0(CSR reg28 bit0)

    // rd CMD to MCIF (res)
    output                                dma2mcif_ResAdd_rd_req_vld,  // MCIF 读请求:有效
    input                                 dma2mcif_ResAdd_rd_req_rdy,  // MCIF 读请求:就绪
    output [log2_AXI_BURST_LEN+32+32-1:0] dma2mcif_ResAdd_rd_req_pkt,  // 读命令 {拍数-1, 基址[31:0], 偏移[31:0]}

    // from ResAdd_RD
    input                                 mcif2ResAdd_rd_resp_vld,     // MCIF 读响应(数据):有效
    output                                mcif2ResAdd_rd_resp_rdy,     // MCIF 读响应(数据):就绪
    input  [AXI_DW-1:0]                   mcif2ResAdd_rd_resp_pkt,     // 读回的一拍残差:一个像素的 TOUT 个激活(INT8 / FP16),通道 0 在低位
    output                                ResAdd_rd_fifo_pop,          // 残差每被消费一拍给一拍,还 MCIF 一个信用

    // from BN
    input                                 in_dat_vld,
    input  [MAX_BN_DW*TOUT*Tb-1:0]        in_dat,                      // TOUT 个 MAX_BN_DW 位的槽,通道 0 在低位,INT8 符号扩展
    output                                in_dat_rdy,                  // 就绪:本级能收 in_dat(与 in_dat_vld 同拍为 1 才算收下)

    // to wdma
    output                                out_dat_vld,
    output [TOUT*Tb*MAX_BN_DW-1:0]        out_dat,                     // TOUT 个 MAX_BN_DW 位的槽,通道 0 在低位,INT8 符号扩展
    input                                 out_dat_rdy                  // 就绪:下游(wdma)能收 out_dat
);

// 残差读命令:公共读 DMA,两层(内 → 外):通道组(偏移 += ResAdd_surface_stride_in)→ 像素条
//   (突发层:effect_pixel = Wout·Hout 个像素按 TOUT 个一条切,最后一条是余数,偏移每条加 TOUT × 每拍字节数)。
//   与写回的次序相同(每个像素条先把全部通道组读完)。ResAdd_line_stride_in 不用。
wire [31:0] res_pixels = Wout * Hout;     // 输出像素数(与 common_dma_rd 的计数器同宽)
wire [31:0] res_ch_n   = CHout_div_Tout;  // 通道组数,补到 32 位
common_dma_rd #(
    .LEN_W     (log2_AXI_BURST_LEN),
    .BURST_LEN (TOUT),
    .PIX_BYTES ((DAT_DW * TOUT * Tb) / 8),
    .NLVL      (2),
    .BLVL      (1),
    .CW        (32)
) u_resadd_rdma (
    .clk        (clk),
    .rst_n      (rst_n),
    .start      (start),
    .busy       (),
    .base       (ResAdd_dat_base_addr),
    .lvl_n      ({res_pixels, res_ch_n}),
    .lvl_stride ({32'd0, ResAdd_surface_stride_in}),
    .len_fix    ({log2_AXI_BURST_LEN{1'b0}}),
    .rd_req_vld (dma2mcif_ResAdd_rd_req_vld),
    .rd_req_rdy (dma2mcif_ResAdd_rd_req_rdy),
    .rd_req_pkt (dma2mcif_ResAdd_rd_req_pkt),
    .done       ()
);


wire              hs_fifo_ResAdd_data_out_vld;
wire [AXI_DW-1:0] hs_fifo_ResAdd_data_out_dat;
wire              hs_fifo_ResAdd_data_out_rdy;
assign ResAdd_rd_fifo_pop = hs_fifo_ResAdd_data_out_vld & hs_fifo_ResAdd_data_out_rdy;

common_misc_hs_fifo #
(
    .DATA_WIDTH      (AXI_DW),
    .FIFO_DEPTH      (AXI_BURST_LEN),
    .log2_FIFO_DEPTH (log2_AXI_BURST_LEN)
)u_hs_fifo_resadd
(
    .clk          (clk),
    .rst_n        (rst_n),

    .data_in_vld  (mcif2ResAdd_rd_resp_vld),
    .data_in      (mcif2ResAdd_rd_resp_pkt),
    .data_in_rdy  (mcif2ResAdd_rd_resp_rdy),

    .data_out_vld (hs_fifo_ResAdd_data_out_vld),
    .data_out     (hs_fifo_ResAdd_data_out_dat),
    .data_out_rdy (hs_fifo_ResAdd_data_out_rdy)
);
wire                           ResAdd_in_dat_vld;
wire [(MAX_BN_DW*TOUT)*Tb-1:0] ResAdd_in_dat;
wire                           ResAdd_in_dat_rdy;

wire                           ResAdd_out_dat_vld;
wire [(MAX_BN_DW*TOUT)*Tb-1:0] ResAdd_out_dat;
wire                           ResAdd_out_dat_rdy;
conv_post_res_calc #(.PREC(PREC), .TOUT(TOUT), .DAT_DW(DAT_DW), .Tb(Tb),
               .MAX_BN_DW(MAX_BN_DW), .AXI_DW(AXI_DW)) u_resadd_calculation
(
    .clk         (clk),
    .rst_n       (rst_n),

    // from CSR
    .ew_mode     (ew_mode),  // 0: add, 1: mul(只有 1 位)
    .relu_en     (ResAdd_relu_en),

    // main data stream
    .s0_dat_vld  (ResAdd_in_dat_vld),
    .s0_dat_dat  (ResAdd_in_dat),
    .s0_dat_rdy  (ResAdd_in_dat_rdy),

    .s1_dat_vld  (hs_fifo_ResAdd_data_out_vld),
    .s1_dat_dat  (hs_fifo_ResAdd_data_out_dat),
    .s1_dat_rdy  (hs_fifo_ResAdd_data_out_rdy),

    // data stream
    .dat_out_vld (ResAdd_out_dat_vld),
    .dat_out_dat (ResAdd_out_dat),
    .dat_out_rdy (ResAdd_out_dat_rdy)
);
assign ResAdd_in_dat_vld = ResAdd_mode ? in_dat_vld        : 0;
assign ResAdd_in_dat = ResAdd_mode ? in_dat            : 0;
assign out_dat_vld = ResAdd_mode ? ResAdd_out_dat_vld : in_dat_vld;
assign out_dat = ResAdd_mode ? ResAdd_out_dat    : in_dat;
assign in_dat_rdy = ResAdd_mode ? ResAdd_in_dat_rdy : out_dat_rdy;
assign ResAdd_out_dat_rdy = ResAdd_mode ? out_dat_rdy       : 0;

endmodule
