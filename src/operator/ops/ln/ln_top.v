`include "MATRIX_defines.vh"
//=================================================================
// ln_top —— LayerNorm 一段(w 方向 ≤ AXI_BURST_LEN 个像素)的三级流程 + 片上均值缓存 + 输出 FIFO + 写回。
//
// 谁例化它:ln_ctrl_top(实例名 u_top)。
// 它例化:ln_stage_0(u_stage_0)、ln_stage_1(u_stage_1)、ln_mean_var_sram(u_onchip_sram)、
//   ln_stage_2(u_stage_2)、common_misc_hs_fifo(u_hs_fifo_cacc_out)、common_dma_wr(u_wdma,写回)。
//
// 三级首尾相接(上一级的 done 脉冲就是下一级的 start):
//   stage0   从权重读口读 γ、β,存进 ln_stage_0 里的两块片上缓存。
//   stage1   从数据读口把输入读一遍,算出每个像素的 mean 和 1/σ,写进 u_onchip_sram(地址 = 段内像素号)。
//   stage2   把输入再读一遍,逐拍读出 mean、1/σ、γ、β,算 (x - mean) * γ * (1/σ) + β,经 FIFO 交给 u_wdma 写回。
//   stage2_working 取自 u_wdma 的 busy(从 stage2 的 start 到它收完最后一拍数据)。
//
// 接口:
//   ln_start            一拍脉冲,启动本段的 stage0。本模块没有 working / done 输出:一段是否做完由 ln_ctrl_top 看写完成脉冲。
//   gb_base … seg_m_valid、inv_n、Layer_Norm_mode、rms   来自 ln_ctrl_top 的配置(含义见那个文件的头注)。
//   ln2mcif_rd_dat_*    数据读口:按 {stage2, stage1, stage0}_working 选 stage1 或 stage2 的请求;stage0 期间与空闲时静默。
//   ln2mcif_rd_gb_*     权重读口:只有 stage0 用。
//   ln2mcif_wr_req_*    写口,直通 u_wdma。
//   model_sw / mem2_* / mem3_*   直通 ln_stage_0。
//
// 反压:stage2 的运算流水没有反压,靠 credit 保证 FIFO 不溢出 —— FIFO 深度 = LN_credit_cnt;ln_ctrl 每收一拍输入扣一个 credit,
//   FIFO 每被 u_wdma 取走一拍(credit_vld)还一个,credit 为 0 时不再收输入。common_misc_hs_fifo 的 data_in_rdy 因此悬空。
//
// 目录:
//   1. 各级的 start / done / working
//   2. 读口分配(权重读口给 stage0;数据读口在 stage1 / stage2 之间选)
//   3. 级间连线(SRAM 读口、γ / β 读口、结果流)
//   4. stage0:γ / β 缓存
//   5. stage1:mean 与 1/σ → 片上 SRAM
//   6. stage2:逐元素计算
//   7. 输出 FIFO 与写回
//=================================================================

module ln_top
#(
    parameter TOUT               = 16,                     // 一拍的通道数;例化方显式传(默认值不起作用,档位从顶层来)
    parameter LOG2_TOUT          = $clog2(TOUT),              // log2(TOUT),随 TOUT 算出
    parameter AXI_DW             = `MAX_DAT_DW * TOUT * `Tb,  // 一拍 AXI 数据的位宽 = TOUT 个 FP16
    parameter LN_credit_cnt      = `LN_credit_cnt,            // 输出 FIFO 深度 = credit 初值,宏 LN_credit_cnt(8)
    parameter MAX_DAT_DW         = `MAX_DAT_DW,               // 一个数据元素的位宽(FP16 = 16)
    parameter MAX_Matrix_FP_DW   = `MAX_Matrix_FP_DW,         // 内部浮点 FP20 的位宽(20)
    parameter log2_AXI_BURST_LEN = `log2_AXI_BURST_LEN,       // 命令包里 len 字段的位宽 = log2(AXI_BURST_LEN)
    parameter log2_Matrix_ch     = `log2_Matrix_ch,           // 通道数字段的位宽,宏 log2_Matrix_ch(16)
    parameter log2_Matrix_pixel  = `log2_Matrix_pixel         // 行数 / 像素数字段的位宽,宏 log2_Matrix_pixel(16)
)
(
    input                                           clk,                         // 时钟
    input                                           rst_n,                       // 复位,低有效
    input                                           rms,                    // 1 = RMSNorm(方差不减均值²、均值记 0),0 = LayerNorm

    // from CSR
    input                                           ln_start,                    // 本段的启动脉冲(来自 ln_ctrl_top)

    input      [31:0]                               gb_base,                // CSR gb_base
    input      [31:0]                               in_base,        // CSR in_base
    input      [31:0]                               in_gstride,   // CSR in_gstride
    input      [31:0]                               out_base,       // CSR out_base
    input      [31:0]                               out_gstride,  // CSR out_gstride
    input      [log2_Matrix_ch-LOG2_TOUT:0]         n_groups,               // ⌈CSR n / 16⌉
    input      [log2_Matrix_pixel-1:0]              seg_m,                        // 本段的像素数(CSR m 切段后)
    input      [log2_Matrix_pixel-1:0]              seg_m_valid,                    // 本段的有效像素数(CSR m_valid 切段后)
    input      [31:0]                               inv_n,               // CSR inv_n:1/n 的 FP20 编码

    // rd CMD to MCIF
    output reg                                      ln2mcif_rd_dat_req_vld,      // MCIF 读请求(特征数据那一路):有效
    input                                           ln2mcif_rd_dat_req_rdy,      // MCIF 读请求(特征数据那一路):就绪
    output reg [log2_AXI_BURST_LEN+32+32-1:0]       ln2mcif_rd_dat_req_pkt,      // {len = 拍数-1, 基址[31:0], 偏移[31:0]},MCIF 读 基址+偏移
    // rd response from MCIF
    input                                           mcif2ln_rd_dat_resp_vld,     // MCIF 读响应(特征数据那一路):有效
    output reg                                      mcif2ln_rd_dat_resp_rdy,     // MCIF 读响应(特征数据那一路):就绪
    input      [AXI_DW-1:0]                         mcif2ln_rd_dat_resp_pkt,     // 一拍读数据:一个像素的 TOUT 个 FP16
    output reg                                      ln2mcif_rd_dat_fifo_pop,     // 每收下一拍给一拍,归还 MCIF 的读 credit

    // rd CMD to MCIF
    output                                          ln2mcif_rd_gb_req_vld,       // MCIF 读请求(权重那一路):有效
    input                                           ln2mcif_rd_gb_req_rdy,       // MCIF 读请求(权重那一路):就绪
    output     [log2_AXI_BURST_LEN+32+32-1:0]       ln2mcif_rd_gb_req_pkt,       // {len = 拍数-1, 基址[31:0], 偏移[31:0]},MCIF 读 基址+偏移
    // rd response from MCIF
    input                                           mcif2ln_rd_gb_resp_vld,      // MCIF 读响应(权重那一路):有效
    output                                          mcif2ln_rd_gb_resp_rdy,      // MCIF 读响应(权重那一路):就绪
    input      [AXI_DW-1:0]                         mcif2ln_rd_gb_resp_pkt,      // 一拍:一个通道组的 TOUT 个 FP16 γ 或 β
    output                                          ln2mcif_rd_gb_fifo_pop,      // 每收下一拍给一拍,归还 MCIF 的读 credit

    // write path to MCIF
    output                                          ln2mcif_wr_req_vld,          // MCIF 写请求(命令 / 数据):有效
    input                                           ln2mcif_wr_req_rdy,          // MCIF 写请求(命令 / 数据):就绪
    output     [2+log2_AXI_BURST_LEN+32+AXI_DW-1:0] ln2mcif_wr_req_pkt,          // 最高位 1 = 命令 {1, 0…, 基址[31:0], nonposted, len, 偏移[31:0]};0 = 数据拍 {0…, 数据}

    // revised by chengquan
    input                                           model_sw,                    // 1 = LN 的 γ / β 缓存读写口交给 mem2 / mem3
    // ============================================================
    // ACC MEM2: 128(W) x 8192(D) = 128KB
    // ============================================================
    input                                           mem2_wen,                    // γ 缓存写使能(model_sw = 1 时生效)
    input      [12:0]                               mem2_waddr,                  // γ 缓存写地址(通道组号)
    input      [127:0]                              mem2_wdata,                  // 写入一项;AXI_DW > 128 时高位写 0
    input                                           mem2_ren,                    // γ 缓存读使能(model_sw = 1 时生效)
    input      [12:0]                               mem2_raddr,                  // γ 缓存读地址(通道组号)
    output     [127:0]                              mem2_rdata,                  // 读出项的低 128 位,ren 的下一拍;model_sw = 0 时为 0

    // ============================================================
    // ACC MEM3: 128(W) x 8192(D) = 128KB
    // ============================================================
    input                                           mem3_wen,                    // β 缓存写使能(model_sw = 1 时生效)
    input      [12:0]                               mem3_waddr,                  // β 缓存写地址(通道组号)
    input      [127:0]                              mem3_wdata,                  // 写入一项;AXI_DW > 128 时高位写 0
    input                                           mem3_ren,                    // β 缓存读使能(model_sw = 1 时生效)
    input      [12:0]                               mem3_raddr,                  // β 缓存读地址(通道组号)
    output     [127:0]                              mem3_rdata                   // 读出项的低 128 位,ren 的下一拍;model_sw = 0 时为 0

);

// h 方向只有 1 行(CSR v2 删掉了 h_in;stage1 / stage2 的读写计数仍按「h × w × 通道组」三层写,h 层恒为 1)。
wire [log2_Matrix_pixel-1:0] h_in = {{(log2_Matrix_pixel-1){1'b0}}, 1'b1};

//=== 1. 各级的 start / done / working ===============================
wire [MAX_Matrix_FP_DW-1:0]  mean_delay;
wire                         recip_deviation_vld;
wire [MAX_Matrix_FP_DW-1:0]  recip_deviation;
wire [log2_Matrix_pixel-1:0] wr_mean_addr;

wire stage0_done;
wire stage0_working;
wire stage1_start = stage0_done;
wire stage1_working;
wire stage1_done;
wire stage2_start = stage1_done;
wire stage2_working;

//=== 2. 读口分配 =====================================================
// rd CMD to MCIF
wire                                stage0_ln2mcif_rd_gb_req_vld, stage1_ln2mcif_rd_dat_req_vld, stage2_ln2mcif_rd_dat_req_vld;
wire                                stage0_ln2mcif_rd_gb_req_rdy, stage1_ln2mcif_rd_dat_req_rdy, stage2_ln2mcif_rd_dat_req_rdy;
wire [log2_AXI_BURST_LEN+32+32-1:0] stage0_ln2mcif_rd_gb_req_pkt, stage1_ln2mcif_rd_dat_req_pkt, stage2_ln2mcif_rd_dat_req_pkt;
// rd response from MCIF
wire              stage0_mcif2ln_rd_gb_resp_vld, stage1_mcif2ln_rd_dat_resp_vld, stage2_mcif2ln_rd_dat_resp_vld;
wire              stage0_mcif2ln_rd_gb_resp_rdy, stage1_mcif2ln_rd_dat_resp_rdy, stage2_mcif2ln_rd_dat_resp_rdy;
wire [AXI_DW-1:0] stage0_mcif2ln_rd_gb_resp_pkt, stage1_mcif2ln_rd_dat_resp_pkt, stage2_mcif2ln_rd_dat_resp_pkt;
wire              stage0_ln2mcif_rd_gb_fifo_pop, stage1_ln2mcif_rd_dat_fifo_pop, stage2_ln2mcif_rd_dat_fifo_pop;

assign stage0_ln2mcif_rd_gb_req_rdy = stage0_working & ln2mcif_rd_gb_req_rdy;
assign stage1_ln2mcif_rd_dat_req_rdy = stage1_working & ln2mcif_rd_dat_req_rdy;
assign stage2_ln2mcif_rd_dat_req_rdy = stage2_working & ln2mcif_rd_dat_req_rdy;

assign stage0_mcif2ln_rd_gb_resp_vld = stage0_working & mcif2ln_rd_gb_resp_vld;
assign stage1_mcif2ln_rd_dat_resp_vld = stage1_working & mcif2ln_rd_dat_resp_vld;
assign stage2_mcif2ln_rd_dat_resp_vld = stage2_working & mcif2ln_rd_dat_resp_vld;

assign stage0_mcif2ln_rd_gb_resp_pkt = stage0_working ? mcif2ln_rd_gb_resp_pkt : 0;
assign stage1_mcif2ln_rd_dat_resp_pkt = stage1_working ? mcif2ln_rd_dat_resp_pkt : 0;
assign stage2_mcif2ln_rd_dat_resp_pkt = stage2_working ? mcif2ln_rd_dat_resp_pkt : 0;


// rd CMD to MCIF
assign ln2mcif_rd_gb_req_vld = stage0_ln2mcif_rd_gb_req_vld ;
assign ln2mcif_rd_gb_req_pkt = stage0_ln2mcif_rd_gb_req_pkt ;
assign mcif2ln_rd_gb_resp_rdy = stage0_mcif2ln_rd_gb_resp_rdy;
assign ln2mcif_rd_gb_fifo_pop = stage0_ln2mcif_rd_gb_fifo_pop     ;

always @(*)
    case ({stage2_working, stage1_working, stage0_working})
    3'b001: begin
            ln2mcif_rd_dat_req_vld  = 0;
            ln2mcif_rd_dat_req_pkt  = 0;
            mcif2ln_rd_dat_resp_rdy = 0;
            ln2mcif_rd_dat_fifo_pop      = 0;
            end
    3'b010: begin
            ln2mcif_rd_dat_req_vld  = stage1_ln2mcif_rd_dat_req_vld;
            ln2mcif_rd_dat_req_pkt  = stage1_ln2mcif_rd_dat_req_pkt;
            mcif2ln_rd_dat_resp_rdy = stage1_mcif2ln_rd_dat_resp_rdy;
            ln2mcif_rd_dat_fifo_pop      = stage1_ln2mcif_rd_dat_fifo_pop;
            end
    3'b100: begin
            ln2mcif_rd_dat_req_vld  = stage2_ln2mcif_rd_dat_req_vld;
            ln2mcif_rd_dat_req_pkt  = stage2_ln2mcif_rd_dat_req_pkt;
            mcif2ln_rd_dat_resp_rdy = stage2_mcif2ln_rd_dat_resp_rdy;
            ln2mcif_rd_dat_fifo_pop      = stage2_ln2mcif_rd_dat_fifo_pop;
            end
    default: begin
            ln2mcif_rd_dat_req_vld  = 0;
            ln2mcif_rd_dat_req_pkt  = 0;
            mcif2ln_rd_dat_resp_rdy = 0;
            ln2mcif_rd_dat_fifo_pop      = 0;
            end
    endcase


//=== 3. 级间连线(SRAM 读口、γ / β 读口、结果流) ===============================
wire                         rd_mean_en;
wire [log2_Matrix_pixel-1:0] rd_mean_addr;
wire [MAX_Matrix_FP_DW-1:0]  mean;
wire [MAX_Matrix_FP_DW-1:0]  recip_deviation_rd_dat;
wire                         mean_vld;

wire [log2_Matrix_ch-LOG2_TOUT-1:0] rd_wt_addr;
wire                                rd_wt_en;
wire [log2_Matrix_ch-LOG2_TOUT-1:0] rd_bias_addr;
wire                                rd_bias_en;
wire [AXI_DW-1:0]                   bias_rd_dat;
wire [AXI_DW-1:0]                   wt_rd_dat;
wire                                rd_wt_vld;
wire                                rd_bias_vld;

wire              credit_vld;
wire [AXI_DW-1:0] stage2_out;
wire              stage2_out_vld;

wire [AXI_DW-1:0] dat2wdma_out;
wire              dat2wdma_vld;
wire              dat2wdma_rdy;

//=== 4. stage0:γ / β 缓存 ==========================================
wire LN_stage0_start = ln_start;
// get the gama and beta
ln_stage_0 #(
    .TOUT               (TOUT),
    .log2_AXI_BURST_LEN (log2_AXI_BURST_LEN),
    .log2_Matrix_ch     (log2_Matrix_ch),
    .log2_Matrix_pixel  (log2_Matrix_pixel)
) u_stage_0
(
    .clk                 (clk),
    .rst_n               (rst_n),

    .start               (LN_stage0_start),
    .gb_base        (gb_base),
    .n_groups       (n_groups),

    // rd CMD to MCIF
    .ln2mcif_rd_req_vld  (stage0_ln2mcif_rd_gb_req_vld),
    .ln2mcif_rd_req_pkt  (stage0_ln2mcif_rd_gb_req_pkt),
    .ln2mcif_rd_req_rdy  (stage0_ln2mcif_rd_gb_req_rdy),
    .mcif2ln_rd_resp_vld (stage0_mcif2ln_rd_gb_resp_vld),
    .mcif2ln_rd_resp_rdy (stage0_mcif2ln_rd_gb_resp_rdy),
    .mcif2ln_rd_resp_pkt (stage0_mcif2ln_rd_gb_resp_pkt),
    .ln_rd_fifo_pop      (stage0_ln2mcif_rd_gb_fifo_pop),

    .stage0_working      (stage0_working),
    .stage0_done         (stage0_done),

    .rd_wt_addr          (rd_wt_addr),
    .rd_wt_en            (rd_wt_en),
    .rd_bias_addr        (rd_bias_addr),
    .rd_bias_en          (rd_bias_en),
    .bias_rd_dat         (bias_rd_dat),
    .wt_rd_dat           (wt_rd_dat),
    .rd_wt_vld           (rd_wt_vld),
    .rd_bias_vld         (rd_bias_vld),

    // revised by chengquan
    .model_sw            (model_sw),
    // ============================================================
    // MEM2: 128(W) x 8192(D)
    // ============================================================
    .mem2_wen            (mem2_wen),
    .mem2_waddr          (mem2_waddr),
    .mem2_wdata          (mem2_wdata),
    .mem2_ren            (mem2_ren),
    .mem2_raddr          (mem2_raddr),
    .mem2_rdata          (mem2_rdata),

    // ============================================================
    // MEM3: 128(W) x 8192(D)
    // ============================================================
    .mem3_wen            (mem3_wen),
    .mem3_waddr          (mem3_waddr),
    .mem3_wdata          (mem3_wdata),
    .mem3_ren            (mem3_ren),
    .mem3_raddr          (mem3_raddr),
    .mem3_rdata          (mem3_rdata)

);

//=== 5. stage1:mean 与 1/σ → 片上 SRAM ==============================
// calculate the mean and variance
ln_stage_1 #(
    .TOUT               (TOUT),
    .MAX_DAT_DW         (MAX_DAT_DW),
    .MAX_Matrix_FP_DW   (MAX_Matrix_FP_DW),
    .log2_AXI_BURST_LEN (log2_AXI_BURST_LEN),
    .log2_Matrix_ch     (log2_Matrix_ch),
    .log2_Matrix_pixel  (log2_Matrix_pixel)
) u_stage_1
(
    .clk                       (clk),
    .rst_n                     (rst_n),

    .start                     (stage1_start),
    .rms                  (rms),
    .n_groups             (n_groups),
    .h_in                      (h_in),
    .seg_m                      (seg_m),
    .inv_n             (inv_n),
    .in_base      (in_base),
    .in_gstride (in_gstride),

    // rd CMD to MCIF
    .ln2mcif_rd_req_vld        (stage1_ln2mcif_rd_dat_req_vld),
    .ln2mcif_rd_req_pkt        (stage1_ln2mcif_rd_dat_req_pkt),
    .ln2mcif_rd_req_rdy        (stage1_ln2mcif_rd_dat_req_rdy),
    .mcif2ln_rd_resp_vld       (stage1_mcif2ln_rd_dat_resp_vld),
    .mcif2ln_rd_resp_rdy       (stage1_mcif2ln_rd_dat_resp_rdy),
    .mcif2ln_rd_resp_pkt       (stage1_mcif2ln_rd_dat_resp_pkt),
    .ln_rd_fifo_pop            (stage1_ln2mcif_rd_dat_fifo_pop),


    .recip_deviation           (recip_deviation),
    .mean_delay                (mean_delay),
    .recip_deviation_vld       (recip_deviation_vld),

    .wr_mean_addr              (wr_mean_addr),

    .stage1_working            (stage1_working),
    .stage1_done               (stage1_done)

);


ln_mean_var_sram #(
    .MAX_Matrix_FP_DW   (MAX_Matrix_FP_DW),
    .log2_AXI_BURST_LEN (log2_AXI_BURST_LEN),
    .log2_Matrix_pixel  (log2_Matrix_pixel)
) u_onchip_sram
(
    .clk                     (clk),
    .rst_n                   (rst_n),

    .dat_in_vld              (recip_deviation_vld),
    .mean_dat_in             (mean_delay),
    .recip_deviation_dat_in  (recip_deviation),
    .wr_addr                 (wr_mean_addr),

    .rd_en                   (rd_mean_en),
    .rd_addr                 (rd_mean_addr),
    .mean_dat_out            (mean),
    .recip_deviation_dat_out (recip_deviation_rd_dat),
    .dat_out_vld             (mean_vld)
);

//=== 6. stage2:逐元素计算 =============================================
// LN operation
ln_stage_2 #(
    .TOUT               (TOUT),
    .MAX_DAT_DW         (MAX_DAT_DW),
    .log2_AXI_BURST_LEN (log2_AXI_BURST_LEN),
    .log2_Matrix_ch     (log2_Matrix_ch),
    .log2_Matrix_pixel  (log2_Matrix_pixel),
    .MAX_Matrix_FP_DW   (MAX_Matrix_FP_DW)
) u_stage_2
(
    .clk                       (clk),
    .rst_n                     (rst_n),
    .Layer_Norm_mode           (1'b1),                         // 恒减均值:RMSNorm 时均值本来就记成 0

    .start                     (stage2_start),
    .n_groups             (n_groups),
    .h_in                      (h_in),
    .seg_m                      (seg_m),
    .seg_m_valid                  (seg_m_valid),

    .in_base      (in_base),
    .in_gstride (in_gstride),

    // rd CMD to MCIF
    .ln2mcif_rd_req_vld        (stage2_ln2mcif_rd_dat_req_vld),
    .ln2mcif_rd_req_pkt        (stage2_ln2mcif_rd_dat_req_pkt),
    .ln2mcif_rd_req_rdy        (stage2_ln2mcif_rd_dat_req_rdy),
    .mcif2ln_rd_resp_vld       (stage2_mcif2ln_rd_dat_resp_vld),
    .mcif2ln_rd_resp_rdy       (stage2_mcif2ln_rd_dat_resp_rdy),
    .mcif2ln_rd_resp_pkt       (stage2_mcif2ln_rd_dat_resp_pkt),
    .ln_rd_fifo_pop            (stage2_ln2mcif_rd_dat_fifo_pop),

    .rd_mean_en                (rd_mean_en),
    .rd_mean_addr              (rd_mean_addr),
    .mean                      (mean),
    .mean_vld                  (mean_vld),
    .recip_deviation           (recip_deviation_rd_dat),

    .rd_wt_en                  (rd_wt_en),
    .rd_wt_addr                (rd_wt_addr),
    .rd_bias_en                (rd_bias_en),
    .rd_bias_addr              (rd_bias_addr),
    .bias                      (bias_rd_dat),
    .wt                        (wt_rd_dat),
    .wt_vld                    (rd_wt_vld),
    .bias_vld                  (rd_bias_vld),

    .dat_out                   (stage2_out),
    .dat_out_vld               (stage2_out_vld),
    .credit_vld                (credit_vld)

);

//=== 7. 输出 FIFO 与写回 ==============================================
assign credit_vld = dat2wdma_vld & dat2wdma_rdy;
common_misc_hs_fifo #
(
    .DATA_WIDTH      (AXI_DW),
    .FIFO_DEPTH      (LN_credit_cnt),
    .log2_FIFO_DEPTH ($clog2(LN_credit_cnt))
)u_hs_fifo_cacc_out
(
    .clk          (clk),
    .rst_n        (rst_n),

    .data_in_vld  (stage2_out_vld),
    .data_in      (stage2_out),
    .data_in_rdy  (),

    .data_out_vld (dat2wdma_vld),
    .data_out     (dat2wdma_out),
    .data_out_rdy (dat2wdma_rdy)
);

// 写回:公共写 DMA,三层(内 → 外):通道组(偏移 += out_gstride)→ w 方向的突发 → h 行(偏移 += feature_out_line_stride)。
//   busy 就是 stage2_working(stage2 start 置、最后一拍写数据握手清)。
wire [15:0] wr_ch_n = n_groups;  // 通道组数,补到 16 位
common_dma_wr #(
    .AXI_DW    (TOUT * MAX_DAT_DW),
    .LEN_W     (log2_AXI_BURST_LEN),
    .NLVL      (3),
    .BLVL      (1),
    .CW        (16)
) u_wdma (
    .clk        (clk),
    .rst_n      (rst_n),
    .start      (stage2_start),
    .busy       (stage2_working),
    .base       (out_base),
    .lvl_n      ({h_in, seg_m, wr_ch_n}),
    .lvl_stride ({32'd0, 32'd0, out_gstride}),
    .len_fix    ({log2_AXI_BURST_LEN{1'b0}}),
    .dat_in_vld (dat2wdma_vld),
    .dat_in_rdy (dat2wdma_rdy),
    .dat_in_dat (dat2wdma_out),
    .wr_req_vld (ln2mcif_wr_req_vld),
    .wr_req_rdy (ln2mcif_wr_req_rdy),
    .wr_req_pkt (ln2mcif_wr_req_pkt),
    .done       ()
);

endmodule
