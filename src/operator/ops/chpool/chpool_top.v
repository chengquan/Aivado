`include "MATRIX_defines.vh"
//=================================================================
// chpool_top —— 通道池化一段(≤ TOUT 个 token)的数据通路:读 → 每拍求和 → 跨通道组累加并求均值 → 拼成一拍 → 写。
//
// 谁例化它:chpool_ctrl_top(实例名 u_top)。
// 它例化:common_dma_rd u_rdma(发读命令)、chpool_dat2buf(收读数据,每拍 TOUT 路求和)、
//   chpool_mean_acc(u_mean_acc:按 token 跨通道组累加,乘 inv_n,转 FP16)、common_dma_wr u_wdma(写 1 拍)。
//
// 数据排布:一拍 AXI 数据 = 某个 token 的 TOUT 个通道(FP16)。同一个通道组的 seg_m 个 token 连续存放,一条读命令读一个通道组。
//
// 流程:start(一拍)同时启动 rdma / chpool_dat2buf / wdma。rdma 发 n_groups 条读命令(每条 seg_m 拍);
//   chpool_dat2buf 每收一拍给出「该 token 这一组通道的和」(FP20)和 token 号;mean_acc 在最后一个通道组到来时给出该 token 的均值(FP16);
//   本模块按 token 号把均值收进 out_dat_raw 的对应 16 位, token 号 ≥ seg_m 的那几路输出 0;
//   token seg_m-1 的均值到达后置 out_dat_pending,等 wdma 收走这一拍。
//
// 握手:out_dat_vld = pending & rdy —— valid 依赖 ready(rdy 来自 wdma,不反过来依赖 valid,没有组合环)。
//   读响应一侧,chpool_dat2buf 在 working 期间一直 ready,不反压 MCIF。
// 本模块没有 working / done 输出:整个算子的 working 与 done 由 chpool_ctrl_top 用写完成脉冲产生。
//=================================================================

module chpool_top
#(
    parameter TOUT               = 16,                     // 一拍的通道数;例化方显式传(默认值不起作用,档位从顶层来)
    parameter LOG2_TOUT          = $clog2(TOUT),              // log2(TOUT),随 TOUT 算出
    parameter AXI_DW             = `MAX_DAT_DW * TOUT * `Tb,  // 一拍 AXI 数据的位宽 = TOUT 个 FP16
    parameter AXI_BURST_LEN      = `AXI_BURST_LEN,            // chpool_mean_acc 的 tp_memory 项数(默认 128)
    parameter MAX_DAT_DW         = `MAX_DAT_DW,               // 一个数据元素的位宽(FP16 = 16)
    parameter MAX_Matrix_FP_DW   = `MAX_Matrix_FP_DW,         // 内部浮点 FP20 的位宽(20)
    parameter Tb                 = `Tb,                       // 数据宽的倍数,宏 Tb 恒为 1
    parameter log2_AXI_BURST_LEN = `log2_AXI_BURST_LEN,       // 命令包里 len 字段的位宽 = log2(AXI_BURST_LEN)
    parameter log2_CH            = `log2_CH,                  // 通道数字段的位宽,宏 log2_CH(16)
    parameter log2_W             = `log2_W                    // token 数 seg_m 字段的位宽,宏 log2_W(16)
)
(
    input                                       clk,                      // 时钟
    input                                       rst_n,                    // 复位,低有效

    // from CSR
    input                                       start,                    // 一拍:本段启动,同时给 rdma / chpool_dat2buf / wdma

    input  [31:0]                               in_base,                  // 本段输入基址(chpool_ctrl_top 已加好段偏移)
    input  [31:0]                               in_gstride,               // CSR in_gstride:相邻通道组之间的字节跨度
    input  [31:0]                               out_base,                 // 本段输出基址(每段只写 1 拍)

    input  [log2_CH-LOG2_TOUT:0]                n_groups,                 // 输入通道组数 ⌈n/16⌉(13 位)
    input  [MAX_Matrix_FP_DW-1:0]               inv_n,                    // 1 / 通道数(FP20)
    input  [log2_W-1:0]                         seg_m,                    // 本段的 token 数,1…TOUT

    // rd CMD to MCIF
    output                                      chpool2mcif_rd_req_vld,   // MCIF 读请求:有效
    input                                       chpool2mcif_rd_req_rdy,   // MCIF 读请求:就绪
    output [log2_AXI_BURST_LEN+32+32-1:0]       chpool2mcif_rd_req_pkt,   // {len = 拍数-1, 基址[31:0], 偏移[31:0]},MCIF 读 基址+偏移

    // rd response from MCIF
    input                                       mcif2chpool_rd_resp_vld,  // MCIF 读响应(数据):有效
    output                                      mcif2chpool_rd_resp_rdy,  // MCIF 读响应(数据):就绪
    input  [AXI_DW-1:0]                         mcif2chpool_rd_resp_pkt,  // 一拍读数据:一个 token 的 TOUT 个 FP16 通道
    output                                      chpool_rd_fifo_pop,       // 每收下一拍给一拍,归还 MCIF 的读 credit

    // write path to MCIF
    output                                      chpool2mcif_wr_req_vld,   // MCIF 写请求(命令 / 数据):有效
    input                                       chpool2mcif_wr_req_rdy,   // MCIF 写请求(命令 / 数据):就绪
    output [2+log2_AXI_BURST_LEN+32+AXI_DW-1:0] chpool2mcif_wr_req_pkt    // 最高位 1 = 命令 {1, 0…, 基址[31:0], nonposted, len, 偏移[31:0]};0 = 数据拍 {0…, 数据}
);

// 读命令:公共读 DMA,一层:每个通道组一条命令(偏移 += in_gstride),拍数 = seg_m(没有突发层,seg_m ≤ AXI_BURST_LEN)。
wire [15:0] rd_ch_n = n_groups;  // 通道组数,补到 16 位
common_dma_rd #(
    .LEN_W     (log2_AXI_BURST_LEN),
    .PIX_BYTES (AXI_DW / 8),
    .NLVL      (1),
    .BLVL      (-1),
    .CW        (16)
) u_rdma (
    .clk        (clk),
    .rst_n      (rst_n),
    .start      (start),
    .busy       (),
    .base       (in_base),
    .lvl_n      (rd_ch_n),
    .lvl_stride (in_gstride),
    .len_fix    (seg_m[log2_AXI_BURST_LEN-1:0] - 1'b1),
    .rd_req_vld (chpool2mcif_rd_req_vld),
    .rd_req_rdy (chpool2mcif_rd_req_rdy),
    .rd_req_pkt (chpool2mcif_rd_req_pkt),
    .done       ()
);

wire                        Tout_sum_vld;
wire [LOG2_TOUT-1:0]        Tout_sum_addr;
wire [MAX_Matrix_FP_DW-1:0] Tout_sum_dat;

wire grp_loop_end;
wire last_grp_now;
wire last_loop_end;

chpool_dat2buf #(.TOUT(TOUT), .log2_CH(log2_CH), .MAX_Matrix_FP_DW(MAX_Matrix_FP_DW), .log2_W(log2_W)) u_dat2buf
(
    .clk           (clk),
    .rst_n         (rst_n),

    // from CSR
    .start         (start),
    .seg_m         (seg_m),
    .n_groups      (n_groups),

    .rd_resp_vld   (mcif2chpool_rd_resp_vld),
    .rd_resp_pkt   (mcif2chpool_rd_resp_pkt),
    .rd_resp_rdy   (mcif2chpool_rd_resp_rdy),
    .rd_fifo_pop   (chpool_rd_fifo_pop),

    .Tout_sum_vld  (Tout_sum_vld),
    .Tout_sum_addr (Tout_sum_addr),
    .Tout_sum_dat  (Tout_sum_dat),

    .grp_loop_end  (grp_loop_end),
    .last_grp_now  (last_grp_now),
    .last_loop_end (last_loop_end)
);
wire                  pixel_mean_vld;
wire [MAX_DAT_DW-1:0] pixel_mean_dat;
wire [LOG2_TOUT-1:0]  pixel_mean_addr;

chpool_mean_acc #
(.TOUT(TOUT), .NUM(1), .IN_DW(MAX_Matrix_FP_DW), .DEPTH(AXI_BURST_LEN), .MAX_DAT_DW(MAX_DAT_DW))u_mean_acc
(
    .clk           (clk),
    .rst_n         (rst_n),
    .dat_i         (Tout_sum_dat),
    .dat_i_addr    (Tout_sum_addr),
    .inv_n         (inv_n),
    .dat_vld_i     (Tout_sum_vld),

    .grp_loop_end  (grp_loop_end),
    .last_grp_now  (last_grp_now),
    .last_loop_end (last_loop_end),

    .dat_out_vld   (pixel_mean_vld),
    .dat_out_addr  (pixel_mean_addr),
    .dat_out       (pixel_mean_dat)
);

///////////////////////////////////////////////////////

reg                          out_dat_pending;
reg [MAX_DAT_DW*TOUT*Tb-1:0] out_dat_raw;

wire                          out_dat_vld;
reg  [MAX_DAT_DW*TOUT*Tb-1:0] out_dat;
wire                          out_dat_rdy;

always @(posedge clk or negedge rst_n)
    if (!rst_n)
        out_dat_pending <= 0;
    else
        if (out_dat_vld & out_dat_rdy)
            out_dat_pending <= 0;
        else
            if ((pixel_mean_addr == seg_m - 1) & pixel_mean_vld)
                out_dat_pending <= 1;

assign out_dat_vld = out_dat_pending & out_dat_rdy;

genvar i;
generate
    for (i = 0; i < TOUT; i = i + 1)
    begin:out
        always @(posedge clk)
        begin
            if ((i == pixel_mean_addr) & pixel_mean_vld)
                out_dat_raw[MAX_DAT_DW*i+:MAX_DAT_DW] <= pixel_mean_dat;
        end

        always @(*)
            if (i < seg_m)
                out_dat[MAX_DAT_DW*i+:MAX_DAT_DW] = out_dat_raw[MAX_DAT_DW*i+:MAX_DAT_DW];
            else
                out_dat[MAX_DAT_DW*i+:MAX_DAT_DW] = 0;
    end
endgenerate

// 写回:公共写 DMA,一条一拍的命令(结果只有一拍:TOUT 个通道的池化值),写在 out_base。
common_dma_wr #(
    .AXI_DW (AXI_DW),
    .LEN_W  (log2_AXI_BURST_LEN),
    .NLVL   (1),
    .BLVL   (0),
    .CW     (16)
) u_wdma (
    .clk        (clk),
    .rst_n      (rst_n),
    .start      (start),
    .busy       (),
    .base       (out_base),
    .lvl_n      (16'd1),
    .lvl_stride (32'd0),
    .len_fix    ({log2_AXI_BURST_LEN{1'b0}}),
    .dat_in_vld (out_dat_vld),
    .dat_in_rdy (out_dat_rdy),
    .dat_in_dat (out_dat),
    .wr_req_vld (chpool2mcif_wr_req_vld),
    .wr_req_rdy (chpool2mcif_wr_req_rdy),
    .wr_req_pkt (chpool2mcif_wr_req_pkt),
    .done       ()
);

endmodule
