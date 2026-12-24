`include "MATRIX_defines.vh"
//=================================================================
// softmax_ctrl_top —— Softmax 的外层:算通道组数 + 行方向按 AXI_BURST_LEN_SOFTMAX 行一段切开、再对 head 循环,逐段调用 softmax_top。
//
// 功能:数据按 head → 通道组 → 行 排布,一拍 AXI 数据 = 某一行的 TOUT 个通道(FP16)。对每一行在通道方向做 softmax。
//   可选的因果掩码(mask_en):第 r 行只保留前 mask_offset + r + 1 个通道,其余按最负值处理(见 softmax_dat2buf.v)。
//
// 谁例化它:softmax_shell(实例名 u_ctrl_top)。它例化:softmax_top(实例名 u_top)。
//   testbench 按 …u_ctrl_top.u_top.u_dat2buf 这样的路径探内部信号,这两个实例名不要改。
//
// 接口:
//   start / working / wdma_done   一拍启动(common_mcif_share 放行之后);working 由 start 置位、wdma_done 清 0;
//                    wdma_done = 最后一个 head 最后一段写完的那一拍。
//   argmax_pack      透传 softmax_s0_top 的 {行最大值 FP16, 通道号 16 位},进 softmax_csr 的状态寄存器 argmax。
//   mask_en … mask_offset   softmax_csr 的配置字段(含义见 docs/csr/softmax_csr.md),运行期间必须保持不变。
//   softmax2mcif_rd_* / mcif2softmax_rd_* / softmax2mcif_rd_fifo_pop / softmax2mcif_wr_req_*   直通 softmax_top。
//   softmax2mcif_wr_rsp_complete   每段写完的一拍脉冲;只在这里用,推进段计数。
//
// in_gstride / out_gstride 是「相邻通道组之间」的字节距离;hstride(相邻 head)输入输出共用。
//   head 的偏移在这里算进段基址,softmax_top 没有 head 跨度口。
//
// 分段:row_seg_cnt 数行方向的段(每段最多 AXI_BURST_LEN_SOFTMAX 行,最后一段是余数),head_cnt 数 head。
//   段基址 = 基址 + head 号 × head 跨度 + 段号 × AXI_BURST_LEN_SOFTMAX × 每拍字节数,寄存之后给 softmax_top。
//   start 或上一段的 wr_rsp_complete 之后 2 拍,给 softmax_top 一个 start(此时段基址和本段行数已经寄存好)。
//=================================================================

module softmax_ctrl_top
#(
    parameter TOUT                       = 16,                        // 一拍的通道数;例化方显式传(默认值不起作用,档位从顶层来)
    parameter LOG2_TOUT                  = $clog2(TOUT),                 // log2(TOUT),随 TOUT 算出
    parameter AXI_DW                     = `MAX_DAT_DW * TOUT * `Tb,     // 一拍 AXI 数据的位宽 = TOUT 个 FP16
    parameter PIXEL_DATA_BYTES           = (AXI_DW >> 3),                // 一拍 AXI 数据的字节数(AXI_DW / 8)
    parameter AXI_BURST_LEN_SOFTMAX      = `AXI_BURST_LEN_SOFTMAX,       // Softmax 一段最多几行,也是按行寄存器组的项数(默认 128)
    parameter MAX_DAT_DW                 = `MAX_DAT_DW,                  // 一个数据元素的位宽(FP16 = 16)
    parameter log2_AXI_BURST_LEN         = `log2_AXI_BURST_LEN,          // 命令包里 len 字段的位宽 = log2(AXI_BURST_LEN)
    parameter log2_AXI_BURST_LEN_SOFTMAX = `log2_AXI_BURST_LEN_SOFTMAX,  // 段内行号的位宽 = log2(AXI_BURST_LEN_SOFTMAX)
    parameter log2_Matrix_ch             = `log2_Matrix_ch,              // 通道数字段的位宽,宏 log2_Matrix_ch(16)
    parameter log2_Matrix_pixel          = `log2_Matrix_pixel            // 行数 / 像素数字段的位宽,宏 log2_Matrix_pixel(16)
)
(
    input                                           clk,                          // 时钟
    input                                           rst_n,                        // 复位,低有效

    // from softmax_shell
    input                                           start,                        // 一拍:common_mcif_share 放行后的启动
    output reg                                      working,                      // 电平:start 置 1,最后一段写完清 0
    output                                          wdma_done,                    // 一拍:最后一个 head 的最后一段写完
    output     [31:0]                               argmax_pack,                  // 透传 S0 的行 argmax {maxFP16,idx16}

    input                                           mask_en,                      // mode.mask_en:1 = 因果掩码
    input      [31:0]                               in_base,                      // addr:输入基址
    input      [31:0]                               in_gstride,                   // addr:输入里相邻通道组之间的字节距离
    input      [31:0]                               out_base,                     // addr:输出基址
    input      [31:0]                               out_gstride,                  // addr:输出里相邻通道组之间的字节距离
    input      [31:0]                               hstride,                      // addr:相邻 head 的字节距离,输入输出都用它
    input      [15:0]                               m,                            // shape:每个 head 的行数(query 数),按 AXI_BURST_LEN_SOFTMAX 切段
    input      [15:0]                               n,                            // shape:一行的长度(key 数);通道组数 ⌈n/TOUT⌉ 由这里算
    input      [15:0]                               heads,                        // shape:head 数
    input      [15:0]                               mask_offset,                  // shape:掩码时第 r 行保留前 mask_offset + r + 1 个

    // rd CMD to MCIF
    output                                          softmax2mcif_rd_req_vld,      // MCIF 读请求:有效
    input                                           softmax2mcif_rd_req_rdy,      // MCIF 读请求:就绪
    output     [log2_AXI_BURST_LEN+32+32-1:0]       softmax2mcif_rd_req_pkt,      // {len = 拍数-1, 基址[31:0], 偏移[31:0]},MCIF 读 基址+偏移

    // rd response from MCIF
    input                                           mcif2softmax_rd_resp_vld,     // MCIF 读响应(数据):有效
    output                                          mcif2softmax_rd_resp_rdy,     // MCIF 读响应(数据):就绪
    input      [AXI_DW-1:0]                         mcif2softmax_rd_resp_pkt,     // 一拍读数据:一行的 TOUT 个 FP16 通道
    output                                          softmax2mcif_rd_fifo_pop,     // 每收下一拍给一拍,归还 MCIF 的读 credit

    // write path to MCIF
    output                                          softmax2mcif_wr_req_vld,      // MCIF 写请求(命令 / 数据):有效
    input                                           softmax2mcif_wr_req_rdy,      // MCIF 写请求(命令 / 数据):就绪
    output     [2+log2_AXI_BURST_LEN+32+AXI_DW-1:0] softmax2mcif_wr_req_pkt,      // 最高位 1 = 命令 {1, 0…, 基址[31:0], nonposted, len, 偏移[31:0]};0 = 数据拍 {0…, 数据}
    input                                           softmax2mcif_wr_rsp_complete  // 一拍:本段写完,推进到下一段
);

always @(posedge clk or negedge rst_n)
    if (~rst_n)
        working <= 1'b0;
    else
        if (start)
            working <= 1'b1;
        else
            if (wdma_done)
                working <= 1'b0;
///////////////////////////////////////////////////////////

// 通道组数 ⌈n / TOUT⌉:n 最大 65535 -> 4096 组,要 log2_Matrix_ch - LOG2_TOUT + 1 = 13 位
//   (只取 12 位的话 4096 组截成 0)。
wire [log2_Matrix_ch:0]             n_plus = {1'b0, n} + (TOUT - 1);
wire [log2_Matrix_ch-LOG2_TOUT:0]   n_groups = n_plus[log2_Matrix_ch:LOG2_TOUT];

wire [log2_Matrix_pixel-1:0] m_minus1 = m - 1;
wire [log2_Matrix_pixel-1:0] row_seg_count_minus1 = m_minus1 >> log2_AXI_BURST_LEN_SOFTMAX;

wire                         last_seg_done;
reg  [log2_Matrix_pixel-1:0] row_seg_cnt;
wire                         row_seg_cnt_will_update_now = softmax2mcif_wr_rsp_complete & (!last_seg_done);
wire                         row_seg_cnt_is_max_now = (row_seg_cnt == row_seg_count_minus1);
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        row_seg_cnt <= 0;
    else
        if (last_seg_done)
            row_seg_cnt <= 0;
        else
            if (row_seg_cnt_will_update_now)
            begin
                if (row_seg_cnt_is_max_now)
                    row_seg_cnt <= 0;
                else
                    row_seg_cnt <= row_seg_cnt + 1;
            end


wire [log2_Matrix_pixel-1:0] seg_m = row_seg_cnt_is_max_now ?
                        (1 + m_minus1[log2_AXI_BURST_LEN_SOFTMAX-1:0]) : AXI_BURST_LEN_SOFTMAX;

reg  [log2_Matrix_ch-1:0] head_cnt;
wire                      head_cnt_will_update_now = row_seg_cnt_will_update_now & row_seg_cnt_is_max_now;
wire                      head_cnt_is_max_now = (head_cnt == heads - 1);
assign last_seg_done = softmax2mcif_wr_rsp_complete & head_cnt_is_max_now & row_seg_cnt_is_max_now;
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        head_cnt <= 0;
    else
        if (last_seg_done)
            head_cnt <= 0;
        else
            if (head_cnt_will_update_now)
            begin
                if (head_cnt_is_max_now)
                    head_cnt <= 0;
                else
                    head_cnt <= head_cnt + 1;
            end

wire [32-1:0]                seg_offset = (row_seg_cnt << (log2_AXI_BURST_LEN_SOFTMAX + $clog2(PIXEL_DATA_BYTES)));
// 输入、输出两个段基址加的都是 hstride(head 跨度)。
wire [32-1:0] head_offset = hstride * head_cnt;

wire [31:0] seg_in_base_nxt = in_base + head_offset + seg_offset;
wire [31:0] seg_out_base_nxt = out_base + head_offset + seg_offset;

reg row_seg_cnt_will_update_now_d1;
always @(posedge clk or negedge rst_n)
    if (~rst_n)    row_seg_cnt_will_update_now_d1 <= 0;
    else           row_seg_cnt_will_update_now_d1 <= row_seg_cnt_will_update_now;


reg [31:0] seg_in_base;
reg [31:0] seg_out_base;
always @(posedge clk or negedge rst_n)
    if (~rst_n)
    begin
        seg_in_base <= 0;
        seg_out_base <= 0;
    end
    else
        if (start | last_seg_done)
            begin
                seg_in_base <= in_base ;
                seg_out_base <= out_base;
            end
        else
            if (row_seg_cnt_will_update_now_d1)
                begin
                    seg_in_base <= seg_in_base_nxt ;
                    seg_out_base <= seg_out_base_nxt;
                end

reg softmax_start_d1, softmax_start_d2;
always @(posedge clk or negedge rst_n)
    if (~rst_n)
    begin
        softmax_start_d1 <= 0;
        softmax_start_d2 <= 0;
    end
    else
    begin
        softmax_start_d1 <= start | row_seg_cnt_will_update_now;
        softmax_start_d2 <= softmax_start_d1;
    end

reg  [log2_Matrix_pixel-1:0] seg_m_d1  ; always @(posedge clk)seg_m_d1 <= seg_m;
reg  [log2_Matrix_pixel-1:0] row_seg_cnt_d1; always @(posedge clk)row_seg_cnt_d1 <= row_seg_cnt;



wire seg_start = softmax_start_d2;
assign wdma_done = last_seg_done;

softmax_top #(
    .TOUT                       (TOUT),
    .AXI_BURST_LEN_SOFTMAX      (AXI_BURST_LEN_SOFTMAX),
    .MAX_DAT_DW                 (MAX_DAT_DW),
    .log2_AXI_BURST_LEN         (log2_AXI_BURST_LEN),
    .log2_AXI_BURST_LEN_SOFTMAX (log2_AXI_BURST_LEN_SOFTMAX),
    .log2_Matrix_ch             (log2_Matrix_ch),
    .log2_Matrix_pixel          (log2_Matrix_pixel)
) u_top
(
    .clk                      (clk),
    .rst_n                    (rst_n),

    // from datapath
    .start                    (seg_start),
    .argmax_pack              (argmax_pack),  // R1

    // to datapath
    .mask_en                  (mask_en),
    .in_base                  (seg_in_base),
    .in_gstride               (in_gstride),
    .out_base                 (seg_out_base),
    .out_gstride              (out_gstride),

    .n_groups                 (n_groups),
    .seg_m                    (seg_m_d1),
    .n                        (n),
    .mask_offset              (mask_offset),

    // rd CMD to MCIF
    .softmax2mcif_rd_req_vld  (softmax2mcif_rd_req_vld),
    .softmax2mcif_rd_req_rdy  (softmax2mcif_rd_req_rdy),
    .softmax2mcif_rd_req_pkt  (softmax2mcif_rd_req_pkt),

    // rd response from MCIF
    .seg_idx              (row_seg_cnt_d1),
    .mcif2softmax_rd_resp_vld (mcif2softmax_rd_resp_vld),
    .mcif2softmax_rd_resp_rdy (mcif2softmax_rd_resp_rdy),
    .mcif2softmax_rd_resp_pkt (mcif2softmax_rd_resp_pkt),
    .softmax2mcif_rd_fifo_pop (softmax2mcif_rd_fifo_pop),

    // write path to MCIF
    .softmax2mcif_wr_req_vld  (softmax2mcif_wr_req_vld),
    .softmax2mcif_wr_req_rdy  (softmax2mcif_wr_req_rdy),
    .softmax2mcif_wr_req_pkt  (softmax2mcif_wr_req_pkt)
);


endmodule
