`include "POOL_defines.vh"

//=================================================================
// pool_wdma —— 池化的写回:按池化自己的地址循环给出写命令,命令 / 数据交替和拼包交给公共的 common_dma_wr_frame。
//
//   谁例化它:pool_top(实例 u_wdma)。它例化:common_dma_wr_frame u_frame。
//   为什么不用 common_dma_wr:宽度方向按 tile 切,第一个 / 中间 / 最后一个 tile 的输出列数各不相同,
//     一行的起始列也不是「层号 × 固定步长」,common_dma_nest 的等步长层表达不了;其余部分(状态机、拍计数、包)是公共的。
//
//   接口:
//     pool_2D_out_vld / rdy / pd       来自 pool_2d_calculation,一拍一个输出像素(TOUT 个 INT8)。
//     pool2mcif_wr_req_vld / rdy / pd  MCIF 写口,包格式与其它算子相同(common/mcif/common_mcif_share.v 文件头):
//                                        命令包 {1, 0…, 基址[31:0], nonposted, len, 偏移[31:0]},数据包 {0…, 像素}。
//     pool2mcif_wr_rsp_complete        mcif_wr_1w 给的脉冲;done 直接等于它。
//
//   循环(由内到外):burst 内第几拍(在 u_frame 里)→ col_burst_cnt(当前宽度 tile 这一行里第几个 burst)
//     → split_w_cnt(宽度 tile)→ h_cnt(输出行,0..Hout−1)→ ch_cnt(通道组)。每条命令的最后一拍数据握手(cmd_step)走一步。
//     本模块用 Hout 数行,前面各级用 split_h_num 数高度 tile;每个高度 tile 恰好产出一行输出,所以两个寄存器必须相等。
//   地址:基址 = feature_out_base_addr,偏移 = ch_cnt·surface_stride + h_cnt·line_stride + col_bias·PIXEL_DATA_BYTES,
//     col_bias = 当前宽度 tile 的起始输出列 + col_burst_cnt × 突发长度(输出侧的 tile 不重叠)。
//   nonposted:只在整幅图最后一个 burst 的命令上为 1;mcif 在那个 burst 结束时回 wr_rsp_complete。
//   命令包是标准格式(带基址字段)。
//
// ⚠ done 不是 AXI 的 B 响应:wr_rsp_complete 是最后一个 burst 的 WLAST 握手(见 common/mcif/mcif_wr_1w.v)。
//   done 置起时最后一笔写的 B 响应还没有回来;软件看到 done 后立刻去读结果是否总能读到新数据,未验证。
//=================================================================
module pool_wdma
#(
    parameter TOUT             = `POOL_Tout,                       // 每拍并行通道数(= 一个像素的字节数),由 pool_top 逐级传下
    parameter LOG2_TOUT        = `POOL_log2Tout,                   // log2(TOUT),定通道组计数的位宽
    parameter PIXEL_DATA_BYTES = ((TOUT * `POOL_MAX_DAT_DW) >> 3)  // 一个像素的字节数 = TOUT(每通道 8 位),算地址用
)
(
    input                              clk,                                           // 时钟
    input                              rst_n,                                         // 复位,低有效

    // from CSR
    input                              start,                                         // pool_start 脉冲(宽 1 拍),置起 u_frame 的 busy
    input  [31:0]                      feature_out_base_addr,                         // 输出特征图基地址(字节)
    input  [31:0]                      feature_out_surface_stride_in,                 // 输出相邻通道组的地址跨度(字节)
    input  [31:0]                      feature_out_line_stride_in,                    // 输出相邻行的地址跨度(字节)
    input  [`POOL_log2_CH-LOG2_TOUT-1:0] CH_in_div_Tout,                                // ceil(ch/Tout)
    input  [`POOL_log2_H-1:0]            Hout,                                          // 输出行数;须等于 split_h_num
    input  [`POOL_log2_W-1:0]            split_w_num,                                   // 宽度方向 tile 数
    input  [`POOL_log2_W-1:0]            first_width_out,                               // 第一个宽度 tile 的输出列数
    input  [`POOL_log2_W-1:0]            middle_width_out,                              // 中间宽度 tile 的输出列数
    input  [`POOL_log2_W-1:0]            last_width_out,                                // 最后一个宽度 tile 的输出列数

    // to CSR
    output                             done,                                          // 脉冲:= pool2mcif_wr_rsp_complete(不是 B 响应)

    // dat from core_2D
    input                              pool_2D_out_vld,                               // 一个输出像素有效
    output                             pool_2D_out_rdy,                               // = 收数据态 & pool2mcif_wr_req_rdy
    input  [`POOL_MAX_DAT_DW*TOUT-1:0]   pool_2D_out_pd,                                // 一个输出像素,TOUT 个 INT8

    // write path to MCIF
    output                             pool2mcif_wr_req_vld,                          // 命令态:= busy;数据态:= pool_2D_out_vld
    input                              pool2mcif_wr_req_rdy,                          // MCIF 写请求(命令 / 数据):就绪
    output [2+`POOL_log2AXI_BURST_LEN+32+`POOL_MAX_DAT_DW*TOUT-1:0] pool2mcif_wr_req_pd,  // 最高位 1 = 命令,0 = 数据
    input                              pool2mcif_wr_rsp_complete                      // 一拍:带 nonposted 的那条突发的最后一拍 W 握手
);

wire cmd_step;  // 一拍:当前命令的最后一拍数据握手,地址循环走一步

// 当前宽度 tile 的输出列数
reg [`POOL_log2_W-1:0] out_width_now;
reg [`POOL_log2_W-1:0] split_w_cnt;
always @(*)
    case (split_w_cnt)
                0: out_width_now = first_width_out;
    split_w_num - 1: out_width_now = last_width_out;
          default: out_width_now = middle_width_out;
    endcase

// 一行里的 burst
reg  [`POOL_log2_W-`POOL_log2AXI_BURST_LEN-1:0] col_burst_cnt;
wire col_burst_last = (col_burst_cnt == ((out_width_now - 1) >> `POOL_log2AXI_BURST_LEN));
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        col_burst_cnt <= 0;
    else if (cmd_step)
        col_burst_cnt <= col_burst_last ? 0 : col_burst_cnt + 1'b1;

// 宽度 tile
wire split_w_step = cmd_step & col_burst_last;
wire split_w_last = (split_w_cnt == split_w_num - 1);
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        split_w_cnt <= 0;
    else if (split_w_step)
        split_w_cnt <= split_w_last ? 0 : split_w_cnt + 1'b1;

// 输出行
reg  [`POOL_log2_H-1:0] h_cnt;
reg  [31:0]           h_bias;
wire h_step = split_w_step & split_w_last;
wire h_last = (h_cnt == Hout - 1);
always @(posedge clk or negedge rst_n)
    if (~rst_n) begin
        h_cnt  <= 0;
        h_bias <= 0;
    end else if (h_step) begin
        h_cnt  <= h_last ? 0 : h_cnt + 1'b1;
        h_bias <= h_last ? 0 : h_bias + feature_out_line_stride_in;
    end

// 通道组
reg  [`POOL_log2_CH-1:0] ch_cnt;
reg  [31:0]            ch_bias;
wire ch_step = h_step & h_last;
wire ch_last = (ch_cnt == CH_in_div_Tout - 1);
always @(posedge clk or negedge rst_n)
    if (~rst_n) begin
        ch_cnt  <= 0;
        ch_bias <= 0;
    end else if (ch_step) begin
        ch_cnt  <= ch_last ? 0 : ch_cnt + 1'b1;
        ch_bias <= ch_last ? 0 : ch_bias + feature_out_surface_stride_in;
    end

// 当前命令
wire [`POOL_log2_W-1:0]            col_bias = ((split_w_cnt == 0) ? 0 : ((split_w_cnt - 1) * middle_width_out + first_width_out))
                                          + {col_burst_cnt, {`POOL_log2AXI_BURST_LEN{1'b0}}};
wire [`POOL_log2AXI_BURST_LEN-1:0] cmd_len  = col_burst_last ? (out_width_now[`POOL_log2AXI_BURST_LEN-1:0] - 1) : (`POOL_AXI_BURST_LEN - 1);
wire [31:0]                      cmd_ofs  = ch_bias + h_bias + col_bias * PIXEL_DATA_BYTES;
wire                             cmd_last = ch_last & h_last & split_w_last & col_burst_last;

common_dma_wr_frame #(
    .AXI_DW (`POOL_MAX_DAT_DW * TOUT),
    .LEN_W  (`POOL_log2AXI_BURST_LEN)
) u_frame (
    .clk        (clk),
    .rst_n      (rst_n),
    .start      (start),
    .busy       (),
    .cmd_base   (feature_out_base_addr),
    .cmd_ofs    (cmd_ofs),
    .cmd_len    (cmd_len),
    .cmd_last   (cmd_last),
    .cmd_step   (cmd_step),
    .dat_in_vld (pool_2D_out_vld),
    .dat_in_rdy (pool_2D_out_rdy),
    .dat_in_dat (pool_2D_out_pd),
    .wr_req_vld (pool2mcif_wr_req_vld),
    .wr_req_rdy (pool2mcif_wr_req_rdy),
    .wr_req_pkt (pool2mcif_wr_req_pd),
    .done       ()
);

assign done = pool2mcif_wr_rsp_complete;

endmodule
