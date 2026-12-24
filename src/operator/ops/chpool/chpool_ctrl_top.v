`include "MATRIX_defines.vh"
//=================================================================
// chpool_ctrl_top —— 通道池化的外层:算通道组数,把 m 个 token 按 TOUT 个一段切开,逐段调用 chpool_top。
//
// 功能:m 个 token × n 个通道,对每个 token 把它的 n 个通道加起来乘 inv_n(= 1/n,软件给);
//   一段里 TOUT 个 token 的均值拼成一拍输出(第 i 个 token → 输出拍的第 i 路)。
//
// 谁例化它:chpool_shell(实例名 u_ctrl_top)。
// 它例化:common_misc_vld_shift(u_addr_shift:把每段的 start 延迟 2 拍)、chpool_top(实例名 u_top)。
//
// 接口:
//   chpool_start       一拍脉冲(common_mcif_share 放行之后的启动)。
//   chpool_working     start 置 1,chpool_wdma_done 清 0。
//   chpool_wdma_done   一拍:最后一段写完(= 最后一段时的 chpool2mcif_wr_rsp_complete)。
//   in_base … inv_n         chpool_csr 的配置字段(含义见 docs/csr/chpool_csr.md),运行期间必须保持不变。
//   chpool2mcif_rd_* / mcif2chpool_rd_* / chpool_rd_fifo_pop / chpool2mcif_wr_req_*   直通 chpool_top(包格式见 common_mcif_share.v 头注)。
//   chpool2mcif_wr_rsp_complete   每段写完的一拍脉冲;只在这里用,推进段计数。
//
// in_gstride 是输入里「相邻通道组之间」的字节距离。通道组数 n_groups = ⌈n / TOUT⌉ 由这里算(13 位:n ≤ 65535 时
//   最多 4096 组;CSR v1 的 ch_div_tout 只取低 12 位,4096 组时截成 0,改进清单 §22 的 3b)。
//
// 分段:第 k 段处理 token k*TOUT … k*TOUT+TOUT-1,最后一段是余下的 ((m-1) mod TOUT) + 1 个。
//   每过一段,输入基址加 TOUT × 每拍字节数,输出基址加 每拍字节数(每段只写 1 拍)。
//   start 或上一段的 wr_rsp_complete 之后 2 拍,给 chpool_top 一个 start(此时本段的基址已经寄存好)。
//=================================================================

module chpool_ctrl_top
#(
    parameter TOUT               = 16,                     // 一拍的通道数;例化方显式传(默认值不起作用,档位从顶层来)
    parameter LOG2_TOUT          = $clog2(TOUT),              // log2(TOUT),随 TOUT 算出
    parameter AXI_DW             = `MAX_DAT_DW * TOUT * `Tb,  // 一拍 AXI 数据的位宽 = TOUT 个 FP16
    parameter PIXEL_DATA_BYTES   = (AXI_DW >> 3),             // 一拍 AXI 数据的字节数(AXI_DW / 8)
    parameter MAX_DAT_DW         = `MAX_DAT_DW,               // 一个数据元素的位宽(FP16 = 16)
    parameter Tb                 = `Tb,                       // 数据宽的倍数,宏 Tb 恒为 1
    parameter log2_AXI_BURST_LEN = `log2_AXI_BURST_LEN,       // 命令包里 len 字段的位宽 = log2(AXI_BURST_LEN)
    parameter log2_Matrix_ch     = `log2_Matrix_ch,           // 通道数字段的位宽,宏 log2_Matrix_ch(16)
    parameter log2_Matrix_pixel  = `log2_Matrix_pixel         // 行数 / 像素数字段的位宽,宏 log2_Matrix_pixel(16)
)
(
    input                                           clk,                         // 时钟
    input                                           rst_n,                       // 复位,低有效

    // from CSR
    input                                           chpool_start,                // 一拍:common_mcif_share 放行后的启动
    output reg                                      chpool_working,              // 电平:start 置 1,最后一段写完清 0
    output                                          chpool_wdma_done,            // 一拍:最后一段写完

    input      [31:0]                               in_base,                     // addr:输入基址(字节)
    input      [31:0]                               in_gstride,                  // addr:输入里相邻通道组之间的字节距离
    input      [31:0]                               out_base,                    // addr:输出基址(字节)
    input      [15:0]                               m,                           // shape: token 数
    input      [15:0]                               n,                           // shape:通道数(元素个数)
    input      [19:0]                               inv_n,                       // shape:1 / n(FP20)

    // rd CMD to MCIF
    output                                          chpool2mcif_rd_req_vld,      // MCIF 读请求:有效
    input                                           chpool2mcif_rd_req_rdy,      // MCIF 读请求:就绪
    output     [log2_AXI_BURST_LEN+32+32-1:0]       chpool2mcif_rd_req_pkt,      // {len = 拍数-1, 基址[31:0], 偏移[31:0]},MCIF 读 基址+偏移

    // rd response from MCIF
    input                                           mcif2chpool_rd_resp_vld,     // MCIF 读响应(数据):有效
    output                                          mcif2chpool_rd_resp_rdy,     // MCIF 读响应(数据):就绪
    input      [AXI_DW-1:0]                         mcif2chpool_rd_resp_pkt,     // 一拍读数据:一个 token 的 TOUT 个 FP16 通道
    output                                          chpool_rd_fifo_pop,          // 每收下一拍给一拍,归还 MCIF 的读 credit

    // write path to MCIF
    output                                          chpool2mcif_wr_req_vld,      // MCIF 写请求(命令 / 数据):有效
    input                                           chpool2mcif_wr_req_rdy,      // MCIF 写请求(命令 / 数据):就绪
    output     [2+log2_AXI_BURST_LEN+32+AXI_DW-1:0] chpool2mcif_wr_req_pkt,      // 最高位 1 = 命令 {1, 0…, 基址[31:0], nonposted, len, 偏移[31:0]};0 = 数据拍 {0…, 数据}
    input                                           chpool2mcif_wr_rsp_complete  // 一拍:本段写完,推进到下一段
);

always @(posedge clk or negedge rst_n)
    if (~rst_n)
        chpool_working <= 1'b0;
    else
        if (chpool_start)
            chpool_working <= 1'b1;
        else
            if (chpool_wdma_done)
                chpool_working <= 1'b0;

///////////////////////////////////////////////////////////

// 通道组数 ⌈n / TOUT⌉:n 最大 65535 -> 4096 组,要 log2_Matrix_ch - LOG2_TOUT + 1 = 13 位。
wire [log2_Matrix_ch:0]           n_plus = {1'b0, n} + (TOUT - 1);
wire [log2_Matrix_ch-LOG2_TOUT:0] n_groups = n_plus[log2_Matrix_ch:LOG2_TOUT];

reg  [31:0]                  seg_in_base;
reg  [31:0]                  seg_out_base;
wire [log2_Matrix_pixel-1:0] m_minus1 = m - 1;
wire [log2_Matrix_pixel-1:0] seg_count_minus1 = m_minus1 >> LOG2_TOUT;

wire last_seg_done;
assign chpool_wdma_done = last_seg_done;

reg  [log2_Matrix_pixel-1:0] seg_cnt;
wire                         seg_cnt_will_update_now = (chpool_start | chpool2mcif_wr_rsp_complete) & (!last_seg_done);
wire                         seg_cnt_is_max_now = (seg_cnt == seg_count_minus1);
assign last_seg_done = chpool2mcif_wr_rsp_complete & seg_cnt_is_max_now;
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        seg_cnt <= 0;
    else
        if (chpool_start | last_seg_done)
            seg_cnt <= 0;
        else
            if (chpool2mcif_wr_rsp_complete & (!last_seg_done))
                seg_cnt <= seg_cnt + 1;

wire [log2_Matrix_pixel-1:0] seg_m = seg_cnt_is_max_now ? (m_minus1[LOG2_TOUT-1:0] + 1) : TOUT;
wire [log2_Matrix_pixel-1:0] seg_in_step = (1 << (LOG2_TOUT + $clog2(PIXEL_DATA_BYTES)));

always @(posedge clk or negedge rst_n)
    if (~rst_n)
    begin
        seg_in_base <= 0;
        seg_out_base <= 0;
    end
    else
        if (chpool_start | last_seg_done)
            begin
                seg_in_base <= in_base ;
                seg_out_base <= out_base;
            end
        else
            if (chpool2mcif_wr_rsp_complete & (!last_seg_done))
                begin
                    seg_in_base <= seg_in_base + seg_in_step;
                    seg_out_base <= seg_out_base + PIXEL_DATA_BYTES;
                end

wire seg_start;
common_misc_vld_shift #
(
   .DATA_WIDTH (1),
   .DEPTH      (2)
)u_addr_shift
(
   .clk      (clk),
   .rst_n    (rst_n),
   .data_in  (seg_cnt_will_update_now),
   .data_out (seg_start)
);


chpool_top #(.TOUT(TOUT), .MAX_DAT_DW(MAX_DAT_DW), .Tb(Tb), .log2_AXI_BURST_LEN(log2_AXI_BURST_LEN)) u_top
(
    .clk                     (clk),
    .rst_n                   (rst_n),

    // from datapath
    .start                   (seg_start),

    // to datapath
    .in_base                 (seg_in_base),
    .in_gstride              (in_gstride),
    .out_base                (seg_out_base),

    .n_groups                (n_groups),
    .seg_m                   (seg_m),
    .inv_n                   (inv_n),

    // rd CMD to MCIF
    .chpool2mcif_rd_req_vld  (chpool2mcif_rd_req_vld),
    .chpool2mcif_rd_req_rdy  (chpool2mcif_rd_req_rdy),
    .chpool2mcif_rd_req_pkt  (chpool2mcif_rd_req_pkt),

    // rd response from MCIF
    .mcif2chpool_rd_resp_vld (mcif2chpool_rd_resp_vld),
    .mcif2chpool_rd_resp_rdy (mcif2chpool_rd_resp_rdy),
    .mcif2chpool_rd_resp_pkt (mcif2chpool_rd_resp_pkt),
    .chpool_rd_fifo_pop      (chpool_rd_fifo_pop),

    // write path to MCIF
    .chpool2mcif_wr_req_vld  (chpool2mcif_wr_req_vld),
    .chpool2mcif_wr_req_rdy  (chpool2mcif_wr_req_rdy),
    .chpool2mcif_wr_req_pkt  (chpool2mcif_wr_req_pkt)
);


endmodule
