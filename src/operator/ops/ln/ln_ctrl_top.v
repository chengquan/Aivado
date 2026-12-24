`include "MATRIX_defines.vh"
//=================================================================
// ln_ctrl_top —— LayerNorm / RMSNorm 的外层:CSR 别名 + 把 w 方向按 AXI_BURST_LEN 个像素一段切开,逐段调用 ln_top。
//
// 功能:一拍 AXI 数据 = 某个像素的 TOUT 个通道(FP16),一个像素共 n_groups 个通道组。对每个像素在通道方向做归一化:
//   y = (x - mean) * γ * (1/σ) + β。γ / β 按通道给(FP16,从内存读),mean / σ 按像素现算。
//
// 谁例化它:ln_shell(实例名 u_ctrl_top)。它例化:ln_top(实例名 u_top)。
//
// 接口:
//   ln_start / ln_working / ln_wdma_done   一拍启动(common_mcif_share 放行之后);working 由 start 置位、wdma_done 清 0;
//                    wdma_done = 最后一段写完的那一拍。
//   wt_base … rms   ln_csr 的配置字段(含义见 docs/csr/ln_csr.md),运行期间必须保持不变。
//   ln2mcif_rd_dat_* / mcif2ln_rd_dat_*   数据读口(stage1、stage2 各把输入读一遍)。
//   ln2mcif_rd_gb_* / mcif2ln_rd_gb_*     权重读口(stage0 读 γ、β)。
//   ln2mcif_wr_req_*   写口,直通 ln_top;ln2mcif_wr_rsp_complete 是每段写完的一拍脉冲,只在这里用,推进段计数。
//   model_sw / mem2_* / mem3_*   γ / β 片上缓存的旁路读写口,直通到 ln_stage_0。
//
// in/out_surface_stride 在 LN 里是「通道组之间」的字节跨度,in/out_line_stride 是 h 方向的跨度。
//
// 分段:每段处理 w 方向的 AXI_BURST_LEN 个像素(最后一段是余数),每过一段输入 / 输出基址各加 AXI_BURST_LEN × 每拍字节数。
//   start 或上一段的 wr_rsp_complete 的下一拍给 ln_top 一个 start。每一段都完整重跑 stage0…2(γ / β 每段重读一遍)。
//=================================================================

module ln_ctrl_top
#(
    parameter TOUT               = 16,                     // 一拍的通道数;例化方显式传(默认值不起作用,档位从顶层来)
    parameter LOG2_TOUT          = $clog2(TOUT),              // log2(TOUT),随 TOUT 算出
    parameter AXI_DW             = `MAX_DAT_DW * TOUT * `Tb,  // 一拍 AXI 数据的位宽 = TOUT 个 FP16
    parameter PIXEL_DATA_BYTES   = (AXI_DW >> 3),             // 一拍 AXI 数据的字节数(AXI_DW / 8)
    parameter AXI_BURST_LEN      = `AXI_BURST_LEN,            // 一条突发最多几拍,也是一段的最大长度(默认 128)
    parameter MAX_DAT_DW         = `MAX_DAT_DW,               // 一个数据元素的位宽(FP16 = 16)
    parameter log2_AXI_BURST_LEN = `log2_AXI_BURST_LEN,       // 命令包里 len 字段的位宽 = log2(AXI_BURST_LEN)
    parameter log2_Matrix_ch     = `log2_Matrix_ch,           // 通道数字段的位宽,宏 log2_Matrix_ch(16)
    parameter log2_Matrix_pixel  = `log2_Matrix_pixel         // 行数 / 像素数字段的位宽,宏 log2_Matrix_pixel(16)
)
(
    input                                           clk,                      // 时钟
    input                                           rst_n,                    // 复位,低有效

    // from CSR
    input                                           ln_start,                 // 一拍:common_mcif_share 放行后的启动
    output reg                                      ln_working,               // 电平:start 置 1,最后一段写完清 0
    output                                          ln_wdma_done,             // 一拍:最后一段写完

    input      [31:0]                               gb_base,                  // addr:γ 基址,β 紧跟在后
    input      [31:0]                               in_base,                  // addr:输入基址
    input      [31:0]                               in_gstride,               // addr:输入里相邻通道组之间的字节距离
    input      [31:0]                               out_base,                 // addr:输出基址
    input      [31:0]                               out_gstride,              // addr:输出里相邻通道组之间的字节距离
    input      [15:0]                               m,                        // shape:token 数,按 AXI_BURST_LEN 切段
    input      [15:0]                               m_valid,                  // shape:有效 token 数,超出的输出清 0
    input      [15:0]                               n,                        // shape:通道数;组数 ⌈n/TOUT⌉ 由这里算
    input      [19:0]                               inv_n,                    // shape:1 / 有效通道数(FP20)
    input                                           rms,                      // mode.norm.rms:1 = RMSNorm(方差不减均值²,均值记 0)

    // rd CMD to MCIF
    output                                          ln2mcif_rd_dat_req_vld,   // MCIF 读请求(特征数据那一路):有效
    input                                           ln2mcif_rd_dat_req_rdy,   // MCIF 读请求(特征数据那一路):就绪
    output     [log2_AXI_BURST_LEN+32+32-1:0]       ln2mcif_rd_dat_req_pkt,   // {len = 拍数-1, 基址[31:0], 偏移[31:0]},MCIF 读 基址+偏移
    // rd response from MCIF
    input                                           mcif2ln_rd_dat_resp_vld,  // MCIF 读响应(特征数据那一路):有效
    output                                          mcif2ln_rd_dat_resp_rdy,  // MCIF 读响应(特征数据那一路):就绪
    input      [AXI_DW-1:0]                         mcif2ln_rd_dat_resp_pkt,  // 一拍读数据:一个像素的 TOUT 个 FP16
    output                                          ln2mcif_rd_dat_fifo_pop,  // 每收下一拍给一拍,归还 MCIF 的读 credit

    // rd CMD to MCIF
    output                                          ln2mcif_rd_gb_req_vld,    // MCIF 读请求(权重那一路):有效
    input                                           ln2mcif_rd_gb_req_rdy,    // MCIF 读请求(权重那一路):就绪
    output     [log2_AXI_BURST_LEN+32+32-1:0]       ln2mcif_rd_gb_req_pkt,    // {len = 拍数-1, 基址[31:0], 偏移[31:0]},MCIF 读 基址+偏移
    // rd response from MCIF
    input                                           mcif2ln_rd_gb_resp_vld,   // MCIF 读响应(权重那一路):有效
    output                                          mcif2ln_rd_gb_resp_rdy,   // MCIF 读响应(权重那一路):就绪
    input      [AXI_DW-1:0]                         mcif2ln_rd_gb_resp_pkt,   // 一拍:一个通道组的 TOUT 个 FP16 γ 或 β
    output                                          ln2mcif_rd_gb_fifo_pop,   // 每收下一拍给一拍,归还 MCIF 的读 credit

    // write path to MCIF
    output                                          ln2mcif_wr_req_vld,       // MCIF 写请求(命令 / 数据):有效
    input                                           ln2mcif_wr_req_rdy,       // MCIF 写请求(命令 / 数据):就绪
    output     [2+log2_AXI_BURST_LEN+32+AXI_DW-1:0] ln2mcif_wr_req_pkt,       // 最高位 1 = 命令 {1, 0…, 基址[31:0], nonposted, len, 偏移[31:0]};0 = 数据拍 {0…, 数据}
    input                                           ln2mcif_wr_rsp_complete,  // 一拍:本段写完,推进到下一段

    // revised by chengquan
    input                                           model_sw,                 // 1 = LN 的 γ / β 缓存读写口交给 mem2 / mem3
    // ============================================================
    // ACC MEM2: 128(W) x 8192(D) = 128KB
    // ============================================================
    input                                           mem2_wen,                 // γ 缓存写使能(model_sw = 1 时生效)
    input      [12:0]                               mem2_waddr,               // γ 缓存写地址(通道组号)
    input      [127:0]                              mem2_wdata,               // 写入一项;AXI_DW > 128 时高位写 0
    input                                           mem2_ren,                 // γ 缓存读使能(model_sw = 1 时生效)
    input      [12:0]                               mem2_raddr,               // γ 缓存读地址(通道组号)
    output     [127:0]                              mem2_rdata,               // 读出项的低 128 位,ren 的下一拍;model_sw = 0 时为 0

    // ============================================================
    // ACC MEM3: 128(W) x 8192(D) = 128KB
    // ============================================================
    input                                           mem3_wen,                 // β 缓存写使能(model_sw = 1 时生效)
    input      [12:0]                               mem3_waddr,               // β 缓存写地址(通道组号)
    input      [127:0]                              mem3_wdata,               // 写入一项;AXI_DW > 128 时高位写 0
    input                                           mem3_ren,                 // β 缓存读使能(model_sw = 1 时生效)
    input      [12:0]                               mem3_raddr,               // β 缓存读地址(通道组号)
    output     [127:0]                              mem3_rdata                // 读出项的低 128 位,ren 的下一拍;model_sw = 0 时为 0

);
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        ln_working <= 1'b0;
    else
        if (ln_start)
            ln_working <= 1'b1;
        else
            if (ln_wdma_done)
                ln_working <= 1'b0;
//////////////////////////////////////////

// 通道组数 ⌈n / TOUT⌉:n 最大 65535 -> 4096 组,要 log2_Matrix_ch - LOG2_TOUT + 1 = 13 位
//   (只取 12 位的话 4096 组截成 0)。
wire [log2_Matrix_ch:0]             n_plus = {1'b0, n} + (TOUT - 1);
wire [log2_Matrix_ch-LOG2_TOUT:0]   n_groups = n_plus[log2_Matrix_ch:LOG2_TOUT];
// rms 只管 stage1:方差不减均值²、存下来的均值记 0(ln_variance_calculation.v);stage2 恒减均值(RMSNorm 时减的是 0)。
//   所以模式只需一位:LN / RMS 两种之外的组合都没有意义。

reg  [31:0]                  seg_in_base;
reg  [31:0]                  seg_out_base;
wire [log2_Matrix_pixel-1:0] m_minus1 = m - 1;
wire [log2_Matrix_pixel-1:0] m_valid_minus1 = m_valid - 1;
wire [log2_Matrix_pixel-1:0] seg_count_minus1 = m_minus1 >> log2_AXI_BURST_LEN;

wire                         last_seg_done;
reg  [log2_Matrix_pixel-1:0] seg_cnt;
wire                         seg_cnt_will_update_now = (ln_start | ln2mcif_wr_rsp_complete) & (!last_seg_done);
wire                         seg_cnt_is_max_now = (seg_cnt == seg_count_minus1);
assign last_seg_done = ln2mcif_wr_rsp_complete & seg_cnt_is_max_now;
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        seg_cnt <= 0;
    else
        if (ln_start | last_seg_done)
            seg_cnt <= 0;
        else
            if (ln2mcif_wr_rsp_complete & (!last_seg_done))
                seg_cnt <= seg_cnt + 1;

wire [log2_Matrix_pixel-1:0] seg_m = seg_cnt_is_max_now ? (m_minus1[log2_AXI_BURST_LEN-1:0] + 1)    : AXI_BURST_LEN;
// 这一段的有效像素数 = clamp(original_pixel_in − 这一段的起点, 0, 这一段的像素数)。
//   必须按段 clamp:有效像素数的边界可以落在任何一段里(150 个像素、original_pixel_in = 100 时,边界在第 0 段,
//   像素 100…149 要清 0),不能只在最后一段取余数。对拍集合 run_ln.sh 6。
//   original_pixel_in = original_w_in(现有固件都这么写)时每段的有效像素数就是这一段的像素数。
wire [log2_Matrix_pixel-1:0] seg_first_token = seg_cnt << log2_AXI_BURST_LEN;
wire [log2_Matrix_pixel-1:0] seg_valid_left = (m_valid > seg_first_token) ? (m_valid - seg_first_token) : {log2_Matrix_pixel{1'b0}};
wire [log2_Matrix_pixel-1:0] seg_m_valid = (seg_valid_left < seg_m) ? seg_valid_left : seg_m;
wire [log2_Matrix_pixel-1:0] seg_step = (1 << (log2_AXI_BURST_LEN + $clog2(PIXEL_DATA_BYTES)));

always @(posedge clk or negedge rst_n)
    if (~rst_n)
    begin
        seg_in_base <= 0;
        seg_out_base <= 0;
    end
    else
        if (ln_start | last_seg_done)
            begin
                seg_in_base <= in_base ;
                seg_out_base <= out_base;
            end
        else
            if (ln2mcif_wr_rsp_complete & (!last_seg_done))
                begin
                    seg_in_base <= seg_in_base + seg_step;
                    seg_out_base <= seg_out_base + seg_step;
                end

reg seg_start;
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        seg_start <= 0;
    else
        seg_start <= seg_cnt_will_update_now;

assign ln_wdma_done = last_seg_done;

ln_top #(
    .TOUT               (TOUT),
    .MAX_DAT_DW         (MAX_DAT_DW),
    .log2_AXI_BURST_LEN (log2_AXI_BURST_LEN),
    .log2_Matrix_ch     (log2_Matrix_ch),
    .log2_Matrix_pixel  (log2_Matrix_pixel)
) u_top
(
    .clk                        (clk),
    .rst_n                      (rst_n),

    // to datapath
    .ln_start                   (seg_start),

    .gb_base                    (gb_base),
    .in_base                    (seg_in_base),
    .in_gstride                 (in_gstride),
    .out_base                   (seg_out_base),
    .out_gstride                (out_gstride),
    .n_groups                   (n_groups),
    .seg_m                      (seg_m),
    .seg_m_valid                (seg_m_valid),
    .inv_n                      ({12'd0, inv_n}),
    .rms                        (rms),

    // rd CMD to MCIF
    .ln2mcif_rd_dat_req_vld     (ln2mcif_rd_dat_req_vld),
    .ln2mcif_rd_dat_req_rdy     (ln2mcif_rd_dat_req_rdy),
    .ln2mcif_rd_dat_req_pkt     (ln2mcif_rd_dat_req_pkt),
    // rd response from MCIF
    .mcif2ln_rd_dat_resp_vld    (mcif2ln_rd_dat_resp_vld),
    .mcif2ln_rd_dat_resp_rdy    (mcif2ln_rd_dat_resp_rdy),
    .mcif2ln_rd_dat_resp_pkt    (mcif2ln_rd_dat_resp_pkt),
    .ln2mcif_rd_dat_fifo_pop    (ln2mcif_rd_dat_fifo_pop),

    // rd CMD to MCIF
    .ln2mcif_rd_gb_req_vld      (ln2mcif_rd_gb_req_vld),
    .ln2mcif_rd_gb_req_rdy      (ln2mcif_rd_gb_req_rdy),
    .ln2mcif_rd_gb_req_pkt      (ln2mcif_rd_gb_req_pkt),
    // rd response from MCIF
    .mcif2ln_rd_gb_resp_vld     (mcif2ln_rd_gb_resp_vld),
    .mcif2ln_rd_gb_resp_rdy     (mcif2ln_rd_gb_resp_rdy),
    .mcif2ln_rd_gb_resp_pkt     (mcif2ln_rd_gb_resp_pkt),
    .ln2mcif_rd_gb_fifo_pop     (ln2mcif_rd_gb_fifo_pop),

    // write path to MCIF
    .ln2mcif_wr_req_vld         (ln2mcif_wr_req_vld),
    .ln2mcif_wr_req_rdy         (ln2mcif_wr_req_rdy),
    .ln2mcif_wr_req_pkt         (ln2mcif_wr_req_pkt),

    // revised by chengquan
    .model_sw                   (model_sw),
    // ============================================================
    // MEM2: 128(W) x 8192(D)
    // ============================================================
    .mem2_wen                   (mem2_wen),
    .mem2_waddr                 (mem2_waddr),
    .mem2_wdata                 (mem2_wdata),
    .mem2_ren                   (mem2_ren),
    .mem2_raddr                 (mem2_raddr),
    .mem2_rdata                 (mem2_rdata),

    // ============================================================
    // MEM3: 128(W) x 8192(D)
    // ============================================================
    .mem3_wen                   (mem3_wen),
    .mem3_waddr                 (mem3_waddr),
    .mem3_wdata                 (mem3_wdata),
    .mem3_ren                   (mem3_ren),
    .mem3_raddr                 (mem3_raddr),
    .mem3_rdata                 (mem3_rdata)

);

endmodule
