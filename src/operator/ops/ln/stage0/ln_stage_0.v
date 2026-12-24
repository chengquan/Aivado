`include "MATRIX_defines.vh"
//=================================================================
// ln_stage_0 —— LayerNorm 的第 0 级:把 γ(权重)和 β(偏置)从内存读进两块片上缓存,供 stage2 按通道组读。
//
// 谁例化它:ln_top(u_stage_0)。
// 它例化:common_misc_center_buf ×2(u_wt_buf、u_bias_buf);`ifdef T22NM 时改用硬宏 tpsram_2048x64m4b。
//
// 流程:start 之后先读 γ 再读 β,各 n_groups 拍(一拍 = 一个通道组的 TOUT 个 FP16),每条读命令最多 AXI_BURST_LEN 拍。
//   β 紧跟在 γ 后面:读 β 时偏移多加 n_groups × TOUT × 2 字节。
//   读命令一侧(cmd_burst_cnt / cmd_wt_or_bias_cnt)与收数据一侧(ch_cnt / burst_cnt / wt_or_bias_cnt)各有一套计数器。
//   stage0_working = 两侧任一侧还没做完;stage0_done = 最后一拍 β 被收下的那一拍。
//
// 接口:
//   LN2mcif_rd_req_* / mcif2LN_rd_resp_* / ln_rd_fifo_pop   接的是「权重读口」(在 ln_top 里连到 LN2mcif_rd_wt_*)。
//                 收数据一侧在工作期间一直 ready,不反压。
//   rd_wt_en / rd_wt_addr → wt_rd_dat、rd_wt_vld          γ 缓存读口:给地址的下一拍出数据(同步读)。
//   rd_bias_en / rd_bias_addr → bias_rd_dat、rd_bias_vld   β 缓存读口,同上。
//   model_sw + mem2_* / mem3_*   model_sw = 1 时两块缓存的读写口改由 mem2(γ)/ mem3(β)端口驱动,
//                 内部的写入和 stage2 的读都被切断(rd_*_vld = 0、*_rd_dat = 0);model_sw = 0 时 mem*_rdata = 0。
//                 mem 口固定 128 位:写入只驱动低 128 位,读出取低 128 位。
//
// 宏:T22NM 选流片硬宏分支(每块缓存 2 个 64 位宽片 × 4 个 2048 深的 bank)。该分支的读数据固定 128 位,
//   AXI_DW > 128 时不够宽(分支里自己记了 TODO)。common/TOP_defines.vh 里那行 `define T22NM 是注释掉的。
//
// 目录:
//   1. working / done
//   2. 读命令
//   3. 收数据,生成两块缓存的写口
//   4. γ 缓存:model_sw 选择 + common_misc_center_buf(或 T22NM 硬宏)
//   5. β 缓存:同第 4 节(wt → bias,mem2 → mem3)
//=================================================================

module ln_stage_0
#(
    parameter TOUT               = 16,                     // 一拍的通道数;例化方显式传(默认值不起作用,档位从顶层来)
    parameter LOG2_TOUT          = $clog2(TOUT),              // log2(TOUT),随 TOUT 算出
    parameter AXI_DW             = `MAX_DAT_DW * TOUT * `Tb,  // 一拍 AXI 数据的位宽 = TOUT 个 FP16
    parameter AXI_BURST_LEN      = `AXI_BURST_LEN,            // 一条突发最多几拍,也是一段的最大长度(默认 128)
    parameter log2_AXI_BURST_LEN = `log2_AXI_BURST_LEN,       // 命令包里 len 字段的位宽 = log2(AXI_BURST_LEN)
    parameter log2_MAX_BN_DW     = `log2_MAX_BN_DW,           // log2(γ / β 元素位宽 16) = 4,算 β 偏移用
    parameter log2_Matrix_ch     = `log2_Matrix_ch,           // 通道数字段的位宽,宏 log2_Matrix_ch(16)
    parameter log2_Matrix_pixel  = `log2_Matrix_pixel         // 行数 / 像素数字段的位宽,宏 log2_Matrix_pixel(16)
)
(
    input                                      clk,                  // 时钟
    input                                      rst_n,                // 复位,低有效

    // from CSR
    input                                      start,                // 一拍:本段 stage0 开始(= ln_top 的 ln_start)
    input       [log2_Matrix_ch-LOG2_TOUT:0]   n_groups,        // 通道组数 = γ、β 各读几拍
    input       [31:0]                         gb_base,         // CSR gb_base:γ 的基址,β 紧跟在后

    // rd CMD to MCIF
    output                                     ln2mcif_rd_req_vld,   // MCIF 读请求:有效
    input                                      ln2mcif_rd_req_rdy,   // MCIF 读请求:就绪
    output      [log2_AXI_BURST_LEN+32+32-1:0] ln2mcif_rd_req_pkt,   // {len, 基址 gb_base, 偏移};读 β 时偏移多加 n_groups × TOUT × 2 字节

    // rd response from MCIF
    input                                      mcif2ln_rd_resp_vld,  // MCIF 读响应(数据):有效
    output                                     mcif2ln_rd_resp_rdy,  // = 收数据期间恒 1,不反压
    input       [AXI_DW-1:0]                   mcif2ln_rd_resp_pkt,  // 一拍:一个通道组的 TOUT 个 FP16 γ 或 β
    output                                     ln_rd_fifo_pop,       // 每收下一拍给一拍,归还 MCIF 的读 credit

    output                                     stage0_working,       // 电平:发命令、收数据任一侧没做完
    output                                     stage0_done,          // 一拍:最后一拍 β 收下

    input       [log2_Matrix_ch-LOG2_TOUT-1:0] rd_wt_addr,           // γ 缓存读地址 = 通道组号
    input                                      rd_wt_en,             // γ 缓存读使能,下一拍出数据
    output      [AXI_DW-1:0]                   wt_rd_dat,            // γ:一个通道组的 TOUT 个 FP16;model_sw = 1 时为 0
    output wire                                rd_wt_vld,            // rd_wt_en 延 1 拍;model_sw = 1 时为 0

    input       [log2_Matrix_ch-LOG2_TOUT-1:0] rd_bias_addr,         // β 缓存读地址 = 通道组号
    input                                      rd_bias_en,           // β 缓存读使能,下一拍出数据
    output      [AXI_DW-1:0]                   bias_rd_dat,          // β:一个通道组的 TOUT 个 FP16;model_sw = 1 时为 0
    output wire                                rd_bias_vld,          // rd_bias_en 延 1 拍;model_sw = 1 时为 0

    input                                      model_sw,             // 1 = LN 的 γ / β 缓存读写口交给 mem2 / mem3
    // ============================================================
    // ACC MEM2: 128(W) x 8192(D) = 128KB
    // ============================================================
    input                                      mem2_wen,             // γ 缓存写使能(model_sw = 1 时生效)
    input       [12:0]                         mem2_waddr,           // γ 缓存写地址(通道组号)
    input       [127:0]                        mem2_wdata,           // 写入一项;AXI_DW > 128 时高位写 0
    input                                      mem2_ren,             // γ 缓存读使能(model_sw = 1 时生效)
    input       [12:0]                         mem2_raddr,           // γ 缓存读地址(通道组号)
    output      [127:0]                        mem2_rdata,           // 读出项的低 128 位,ren 的下一拍;model_sw = 0 时为 0

    // ============================================================
    // ACC MEM3: 128(W) x 8192(D) = 128KB
    // ============================================================
    input                                      mem3_wen,             // β 缓存写使能(model_sw = 1 时生效)
    input       [12:0]                         mem3_waddr,           // β 缓存写地址(通道组号)
    input       [127:0]                        mem3_wdata,           // 写入一项;AXI_DW > 128 时高位写 0
    input                                      mem3_ren,             // β 缓存读使能(model_sw = 1 时生效)
    input       [12:0]                         mem3_raddr,           // β 缓存读地址(通道组号)
    output      [127:0]                        mem3_rdata            // 读出项的低 128 位,ren 的下一拍;model_sw = 0 时为 0
);

//=== 1. working / done ===========================================
wire dma_done;
reg  dma_working;
reg  wr_SRAM_working;
wire wr_SRAM_done;
assign stage0_working = dma_working | wr_SRAM_working;
assign stage0_done = wr_SRAM_done;

always @(posedge clk or negedge rst_n)
    if (~rst_n)
        dma_working <= 1'b0;
    else
        if (start)
            dma_working <= 1'b1;
        else
            if (dma_done)
                dma_working <= 1'b0;

always @(posedge clk or negedge rst_n)
    if (~rst_n)
        wr_SRAM_working <= 1'b0;
    else
        if (start)
            wr_SRAM_working <= 1'b1;
        else
            if (wr_SRAM_done)
                wr_SRAM_working <= 1'b0;

//=== 2. 读命令 ======================================================
//////// DMA  start////////
reg  [log2_Matrix_ch-LOG2_TOUT:0] cmd_burst_cnt;
wire                              cmd_burst_cnt_is_max_now = ( cmd_burst_cnt == ((n_groups - 1) >> log2_AXI_BURST_LEN) );
wire                              cmd_burst_cnt_will_update_now = ln2mcif_rd_req_vld & ln2mcif_rd_req_rdy;
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        cmd_burst_cnt <= 0;
    else
        if (cmd_burst_cnt_will_update_now)
        begin
            if (cmd_burst_cnt_is_max_now)
                cmd_burst_cnt <= 0;
            else
                cmd_burst_cnt <= cmd_burst_cnt + 1;
        end

reg  [1:0] cmd_wt_or_bias_cnt;
wire       cmd_wt_or_bias_cnt_is_max_now = ( cmd_wt_or_bias_cnt == 1 );
wire       cmd_wt_or_bias_cnt_will_update_now = cmd_burst_cnt_is_max_now & cmd_burst_cnt_will_update_now;
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        cmd_wt_or_bias_cnt <= 0;
    else
        if (cmd_wt_or_bias_cnt_will_update_now)
        begin
            if (cmd_wt_or_bias_cnt_is_max_now)
                cmd_wt_or_bias_cnt <= 0;
            else
                cmd_wt_or_bias_cnt <= cmd_wt_or_bias_cnt + 1;
        end

assign ln2mcif_rd_req_vld = dma_working;
assign dma_done = cmd_wt_or_bias_cnt_is_max_now & cmd_wt_or_bias_cnt_will_update_now;

wire [log2_AXI_BURST_LEN-1:0] cmd_len = cmd_burst_cnt_is_max_now ? (n_groups[log2_AXI_BURST_LEN-1:0] - 1) : (AXI_BURST_LEN - 1);
wire [31:0]                   cmd_addr = (cmd_burst_cnt << (log2_MAX_BN_DW - 3 + LOG2_TOUT + log2_AXI_BURST_LEN)) +
                    (cmd_wt_or_bias_cnt == 0 ? 0 : (n_groups << (log2_MAX_BN_DW - 3 + LOG2_TOUT)));


assign ln2mcif_rd_req_pkt = {cmd_len, gb_base, cmd_addr};

//////// DMA  end ////////

//=== 3. 收数据,生成两块缓存的写口 ============================================
//////// dat2SRAM ////////
wire [log2_AXI_BURST_LEN-1:0] current_burst_len;
reg  [log2_Matrix_pixel-1:0]  ch_cnt;
wire                          ch_cnt_will_update_now = mcif2ln_rd_resp_vld & mcif2ln_rd_resp_rdy;
wire                          ch_cnt_is_max_now = (ch_cnt == current_burst_len);
always @(posedge clk or negedge rst_n)
begin
    if (~rst_n)
        ch_cnt <= 0;
    else
        if (ch_cnt_will_update_now)
        begin
            if (ch_cnt_is_max_now)
                ch_cnt <= 0;
            else
                ch_cnt <= ch_cnt + 1;
        end
end

reg  [log2_Matrix_pixel-1:0] burst_cnt;
wire                         burst_cnt_will_update_now = ch_cnt_will_update_now & ch_cnt_is_max_now;
wire                         burst_cnt_is_max_now = (burst_cnt == ((n_groups - 1) >> log2_AXI_BURST_LEN));
always @(posedge clk or negedge rst_n)
begin
    if (~rst_n)
        burst_cnt <= 0;
    else
        if (burst_cnt_will_update_now)
        begin
            if (burst_cnt_is_max_now)
                burst_cnt <= 0;
            else
                burst_cnt <= burst_cnt + 1;
        end
end


assign current_burst_len = burst_cnt_is_max_now ? (n_groups[log2_AXI_BURST_LEN-1:0] - 1) : (AXI_BURST_LEN - 1);

reg  [1:0] wt_or_bias_cnt;
wire       wt_or_bias_cnt_is_max_now = ( wt_or_bias_cnt == 1 );
wire       wt_or_bias_cnt_will_update_now = burst_cnt_will_update_now & burst_cnt_is_max_now;
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        wt_or_bias_cnt <= 0;
    else
        if (wt_or_bias_cnt_will_update_now)
        begin
            if (wt_or_bias_cnt_is_max_now)
                wt_or_bias_cnt <= 0;
            else
                wt_or_bias_cnt <= wt_or_bias_cnt + 1;
        end

assign mcif2ln_rd_resp_rdy = wr_SRAM_working;
assign ln_rd_fifo_pop = mcif2ln_rd_resp_vld & mcif2ln_rd_resp_rdy;

wire                                wr_en = mcif2ln_rd_resp_vld & mcif2ln_rd_resp_rdy;
wire [log2_Matrix_ch-LOG2_TOUT-1:0] wr_addr = ch_cnt + burst_cnt * AXI_BURST_LEN;
assign wr_SRAM_done = wt_or_bias_cnt_is_max_now & wt_or_bias_cnt_will_update_now;

/////// SRAM ////////
wire                                wt_wr_en = wt_or_bias_cnt == 0 & wr_en;
wire [log2_Matrix_ch-LOG2_TOUT-1:0] wt_wr_addr = wr_addr;
wire [AXI_DW-1:0]                   wt_wr_dat = mcif2ln_rd_resp_pkt;

wire                                bias_wr_en = wt_or_bias_cnt == 1 & wr_en;
wire [log2_Matrix_ch-LOG2_TOUT-1:0] bias_wr_addr = wr_addr;
wire [AXI_DW-1:0]                   bias_wr_dat = mcif2ln_rd_resp_pkt;

//=== 4. γ 缓存:model_sw 选择 + common_misc_center_buf(或 T22NM 硬宏) ================
// ============================================================
// WT buffer access mux
// model_sw = 0: original u_wt_buf path
// model_sw = 1: mem2 access path
// ============================================================

wire              wt_wr_en_mux;
wire [12:0]       wt_wr_addr_mux;
wire [AXI_DW-1:0] wt_wr_dat_mux;  // 随 Tout 扩宽(128@Tout8 / 256@Tout16),原 [127:0] 截断 gamma lane8..15

wire        wt_rd_en_mux;
wire [12:0] wt_rd_addr_mux;

wire              wt_rd_vld_mux;
wire [AXI_DW-1:0] wt_rd_dat_mux;  // 同上


// ------------------------------------------------------------
// Write mux
// ------------------------------------------------------------
assign wt_wr_en_mux = model_sw ? mem2_wen   : wt_wr_en;
assign wt_wr_addr_mux = model_sw ? mem2_waddr : wt_wr_addr;
assign wt_wr_dat_mux = model_sw ? mem2_wdata : wt_wr_dat;


// ------------------------------------------------------------
// Read mux
// ------------------------------------------------------------
assign wt_rd_en_mux = model_sw ? mem2_ren   : rd_wt_en;
assign wt_rd_addr_mux = model_sw ? mem2_raddr : rd_wt_addr;


// ------------------------------------------------------------
// Read data return demux
// ------------------------------------------------------------
assign rd_wt_vld = (!model_sw) ? wt_rd_vld_mux : 1'b0;
assign wt_rd_dat = (!model_sw) ? wt_rd_dat_mux : {AXI_DW{1'b0}};   // 全宽

assign mem2_rdata = model_sw ? wt_rd_dat_mux[127:0] : 128'd0;    // mem2 调试口固定 128,取低 128


// ============================================================
// AXI_DW(W) × 2^(log2_Matrix_ch-LOG2_TOUT)(D);TOUT = 8 时即 128 × 8192
// ============================================================

`ifndef T22NM

common_misc_center_buf #
(
   .DATA_WIDTH (AXI_DW),
   .DEPTH      (1 << (log2_Matrix_ch - LOG2_TOUT)),
   .log2_DEPTH (log2_Matrix_ch - LOG2_TOUT)
) u_wt_buf
(
    .clk        (clk),
    .rst_n      (rst_n),

    // Wr Port
    .wr_en      (wt_wr_en_mux),
    .wr_addr    (wt_wr_addr_mux),
    .wr_dat     (wt_wr_dat_mux),

    // Rd Port
    .rd_en      (wt_rd_en_mux),
    .rd_addr    (wt_rd_addr_mux),
    .rd_dat_vld (wt_rd_vld_mux),
    .rd_dat     (wt_rd_dat_mux)
);

`else

// ============================================================
// 128(W) × 8192(D)
// = 2 width slices × 4 depth banks × tpsram_2048x64m4b
// TODO(Tout16 tapeout):本 T22NM 硬宏分支固定 128 宽(2 slice×64),Tout=16 需 gamma/beta
//    256 宽 → 须扩成 4 width-slice + wt_buf_rd_dat_mux/bias_buf_rd_dat_mux 改 [AXI_DW-1:0]。
//    非 T22NM 分支(common_misc_center_buf)已按 AXI_DW 定宽;此硬宏分支仅在 `define T22NM 流片时启用,届时再扩。
// ============================================================

localparam WT_BUF_W_SLICE_NUM = 2;
localparam WT_BUF_D_BANK_NUM  = 4;
localparam WT_BUF_SRAM_AW     = 11;  // 2048 depth
localparam WT_BUF_BANK_SEL_W  = 2;   // 4 banks

wire [WT_BUF_BANK_SEL_W-1:0] wt_buf_wr_bank;
wire [WT_BUF_SRAM_AW-1:0]    wt_buf_wr_addr_in_bank;

wire [WT_BUF_BANK_SEL_W-1:0] wt_buf_rd_bank;
wire [WT_BUF_SRAM_AW-1:0]    wt_buf_rd_addr_in_bank;


// ------------------------------------------------------------
// Use muxed address
// ------------------------------------------------------------
assign wt_buf_wr_bank = wt_wr_addr_mux[12:11];
assign wt_buf_wr_addr_in_bank = wt_wr_addr_mux[10:0];

assign wt_buf_rd_bank = wt_rd_addr_mux[12:11];
assign wt_buf_rd_addr_in_bank = wt_rd_addr_mux[10:0];


// SRAM output: [depth bank][width slice]
wire [63:0] wt_buf_sram_qb [0:WT_BUF_D_BANK_NUM-1][0:WT_BUF_W_SLICE_NUM-1];

reg [WT_BUF_BANK_SEL_W-1:0] wt_buf_rd_bank_d;


// ------------------------------------------------------------
// Delay read bank select
// ------------------------------------------------------------
always @(posedge clk or negedge rst_n) begin
    if (~rst_n)
        wt_buf_rd_bank_d <= {WT_BUF_BANK_SEL_W{1'b0}};
    else if (wt_rd_en_mux)
        wt_buf_rd_bank_d <= wt_buf_rd_bank;
end


// ------------------------------------------------------------
// Read valid
// ------------------------------------------------------------
reg wt_rd_vld_mux_r;

always @(posedge clk or negedge rst_n) begin
    if (~rst_n)
        wt_rd_vld_mux_r <= 1'b0;
    else
        wt_rd_vld_mux_r <= wt_rd_en_mux;
end

assign wt_rd_vld_mux = wt_rd_vld_mux_r;


// ------------------------------------------------------------
// SRAM instances
// ------------------------------------------------------------
genvar wt_buf_bank_id;
genvar wt_buf_w_id;

generate
    for (wt_buf_bank_id = 0; wt_buf_bank_id < WT_BUF_D_BANK_NUM; wt_buf_bank_id = wt_buf_bank_id + 1) begin : gen_wt_buf_depth_bank
        for (wt_buf_w_id = 0; wt_buf_w_id < WT_BUF_W_SLICE_NUM; wt_buf_w_id = wt_buf_w_id + 1) begin : gen_wt_buf_width_slice

            wire wt_buf_bank_wr_en;
            wire wt_buf_bank_rd_en;

            assign wt_buf_bank_wr_en = wt_wr_en_mux &&
                                       (wt_buf_wr_bank == wt_buf_bank_id[WT_BUF_BANK_SEL_W-1:0]);

            assign wt_buf_bank_rd_en = wt_rd_en_mux &&
                                       (wt_buf_rd_bank == wt_buf_bank_id[WT_BUF_BANK_SEL_W-1:0]);

            tpsram_2048x64m4b u_wtmem (
                .QB       (wt_buf_sram_qb[wt_buf_bank_id][wt_buf_w_id]),

                // Port A: write
                .ADRA     (wt_buf_wr_addr_in_bank),
                .DA       (wt_wr_dat_mux[64*wt_buf_w_id +: 64]),
                .WEA      (wt_buf_bank_wr_en),
                .MEA      (wt_buf_bank_wr_en),

                .CLK      (clk),

                .RME      (1'b0),
                .RM       (4'b0011),
                .WA       (2'b10),
                .WPULSE   (3'b000),
                .TEST_RNM (1'b0),
                .LS       (1'b0),
                .BC0      (1'b0),
                .BC1      (1'b1),
                .BC2      (1'b0),

                // Port B: read
                .ADRB     (wt_buf_rd_addr_in_bank),
                .MEB      (wt_buf_bank_rd_en),

                .TEST1    (1'b0),
                .TESTRWM  (1'b0)
            );

        end
    end
endgenerate


// ------------------------------------------------------------
// Read data mux
// ------------------------------------------------------------
reg [127:0] wt_buf_rd_dat_mux;

always @(*) begin
    wt_buf_rd_dat_mux = 128'd0;

    case (wt_buf_rd_bank_d)
        2'd0: begin
            wt_buf_rd_dat_mux[ 0 +: 64] = wt_buf_sram_qb[0][0];
            wt_buf_rd_dat_mux[64 +: 64] = wt_buf_sram_qb[0][1];
        end

        2'd1: begin
            wt_buf_rd_dat_mux[ 0 +: 64] = wt_buf_sram_qb[1][0];
            wt_buf_rd_dat_mux[64 +: 64] = wt_buf_sram_qb[1][1];
        end

        2'd2: begin
            wt_buf_rd_dat_mux[ 0 +: 64] = wt_buf_sram_qb[2][0];
            wt_buf_rd_dat_mux[64 +: 64] = wt_buf_sram_qb[2][1];
        end

        2'd3: begin
            wt_buf_rd_dat_mux[ 0 +: 64] = wt_buf_sram_qb[3][0];
            wt_buf_rd_dat_mux[64 +: 64] = wt_buf_sram_qb[3][1];
        end

        default: begin
            wt_buf_rd_dat_mux = 128'd0;
        end
    endcase
end

assign wt_rd_dat_mux = wt_buf_rd_dat_mux;

`endif

//=== 5. β 缓存:同第 4 节(wt → bias,mem2 → mem3) =======================
// ============================================================
// BIAS buffer access mux
// model_sw = 0: original u_bias_buf path
// model_sw = 1: mem3 access path
// ============================================================

wire              bias_wr_en_mux;
wire [12:0]       bias_wr_addr_mux;
wire [AXI_DW-1:0] bias_wr_dat_mux;  // 随 Tout 扩宽,原 [127:0] 截断 beta lane8..15

wire        bias_rd_en_mux;
wire [12:0] bias_rd_addr_mux;

wire              bias_rd_vld_mux;
wire [AXI_DW-1:0] bias_rd_dat_mux;  // 同上


// ------------------------------------------------------------
// Write mux
// ------------------------------------------------------------
assign bias_wr_en_mux = model_sw ? mem3_wen   : bias_wr_en;
assign bias_wr_addr_mux = model_sw ? mem3_waddr : bias_wr_addr;
assign bias_wr_dat_mux = model_sw ? mem3_wdata : bias_wr_dat;


// ------------------------------------------------------------
// Read mux
// ------------------------------------------------------------
assign bias_rd_en_mux = model_sw ? mem3_ren   : rd_bias_en;
assign bias_rd_addr_mux = model_sw ? mem3_raddr : rd_bias_addr;


// ------------------------------------------------------------
// Read data return demux
// ------------------------------------------------------------
assign rd_bias_vld = (!model_sw) ? bias_rd_vld_mux : 1'b0;
assign bias_rd_dat = (!model_sw) ? bias_rd_dat_mux : {AXI_DW{1'b0}};   // 全宽

assign mem3_rdata = model_sw ? bias_rd_dat_mux[127:0] : 128'd0;    // mem3 调试口固定 128,取低 128


// ============================================================
// AXI_DW(W) × 2^(log2_Matrix_ch-LOG2_TOUT)(D);TOUT = 8 时即 128 × 8192
// ============================================================

`ifndef T22NM

common_misc_center_buf #
(
   .DATA_WIDTH (AXI_DW),
   .DEPTH      (1 << (log2_Matrix_ch - LOG2_TOUT)),
   .log2_DEPTH (log2_Matrix_ch - LOG2_TOUT)
) u_bias_buf
(
    .clk        (clk),
    .rst_n      (rst_n),

    // Wr Port
    .wr_en      (bias_wr_en_mux),
    .wr_addr    (bias_wr_addr_mux),
    .wr_dat     (bias_wr_dat_mux),

    // Rd Port
    .rd_en      (bias_rd_en_mux),
    .rd_addr    (bias_rd_addr_mux),
    .rd_dat_vld (bias_rd_vld_mux),
    .rd_dat     (bias_rd_dat_mux)
);

`else

// ============================================================
// 128(W) × 8192(D)
// = 2 width slices × 4 depth banks × tpsram_2048x64m4b
// ============================================================

localparam BIAS_BUF_W_SLICE_NUM = 2;
localparam BIAS_BUF_D_BANK_NUM  = 4;
localparam BIAS_BUF_SRAM_AW     = 11;  // 2048 depth
localparam BIAS_BUF_BANK_SEL_W  = 2;   // 4 banks

wire [BIAS_BUF_BANK_SEL_W-1:0] bias_buf_wr_bank;
wire [BIAS_BUF_SRAM_AW-1:0]    bias_buf_wr_addr_in_bank;

wire [BIAS_BUF_BANK_SEL_W-1:0] bias_buf_rd_bank;
wire [BIAS_BUF_SRAM_AW-1:0]    bias_buf_rd_addr_in_bank;


// ------------------------------------------------------------
// Use muxed address
// ------------------------------------------------------------
assign bias_buf_wr_bank = bias_wr_addr_mux[12:11];
assign bias_buf_wr_addr_in_bank = bias_wr_addr_mux[10:0];

assign bias_buf_rd_bank = bias_rd_addr_mux[12:11];
assign bias_buf_rd_addr_in_bank = bias_rd_addr_mux[10:0];


// SRAM output: [depth bank][width slice]
wire [63:0] bias_buf_sram_qb [0:BIAS_BUF_D_BANK_NUM-1][0:BIAS_BUF_W_SLICE_NUM-1];

reg [BIAS_BUF_BANK_SEL_W-1:0] bias_buf_rd_bank_d;


// ------------------------------------------------------------
// Delay read bank select
// ------------------------------------------------------------
always @(posedge clk or negedge rst_n) begin
    if (~rst_n)
        bias_buf_rd_bank_d <= {BIAS_BUF_BANK_SEL_W{1'b0}};
    else if (bias_rd_en_mux)
        bias_buf_rd_bank_d <= bias_buf_rd_bank;
end


// ------------------------------------------------------------
// Read valid
// ------------------------------------------------------------
reg bias_rd_vld_mux_r;

always @(posedge clk or negedge rst_n) begin
    if (~rst_n)
        bias_rd_vld_mux_r <= 1'b0;
    else
        bias_rd_vld_mux_r <= bias_rd_en_mux;
end

assign bias_rd_vld_mux = bias_rd_vld_mux_r;


// ------------------------------------------------------------
// SRAM instances
// ------------------------------------------------------------
genvar bias_buf_bank_id;
genvar bias_buf_w_id;

generate
    for (bias_buf_bank_id = 0; bias_buf_bank_id < BIAS_BUF_D_BANK_NUM; bias_buf_bank_id = bias_buf_bank_id + 1) begin : gen_bias_buf_depth_bank
        for (bias_buf_w_id = 0; bias_buf_w_id < BIAS_BUF_W_SLICE_NUM; bias_buf_w_id = bias_buf_w_id + 1) begin : gen_bias_buf_width_slice

            wire bias_buf_bank_wr_en;
            wire bias_buf_bank_rd_en;

            assign bias_buf_bank_wr_en = bias_wr_en_mux &&
                                         (bias_buf_wr_bank == bias_buf_bank_id[BIAS_BUF_BANK_SEL_W-1:0]);

            assign bias_buf_bank_rd_en = bias_rd_en_mux &&
                                         (bias_buf_rd_bank == bias_buf_bank_id[BIAS_BUF_BANK_SEL_W-1:0]);

            tpsram_2048x64m4b u_biasmem (
                .QB       (bias_buf_sram_qb[bias_buf_bank_id][bias_buf_w_id]),

                // Port A: write
                .ADRA     (bias_buf_wr_addr_in_bank),
                .DA       (bias_wr_dat_mux[64*bias_buf_w_id +: 64]),
                .WEA      (bias_buf_bank_wr_en),
                .MEA      (bias_buf_bank_wr_en),

                .CLK      (clk),

                .RME      (1'b0),
                .RM       (4'b0011),
                .WA       (2'b10),
                .WPULSE   (3'b000),
                .TEST_RNM (1'b0),
                .LS       (1'b0),
                .BC0      (1'b0),
                .BC1      (1'b1),
                .BC2      (1'b0),

                // Port B: read
                .ADRB     (bias_buf_rd_addr_in_bank),
                .MEB      (bias_buf_bank_rd_en),

                .TEST1    (1'b0),
                .TESTRWM  (1'b0)
            );

        end
    end
endgenerate


// ------------------------------------------------------------
// Read data mux
// ------------------------------------------------------------
reg [127:0] bias_buf_rd_dat_mux;

always @(*) begin
    bias_buf_rd_dat_mux = 128'd0;

    case (bias_buf_rd_bank_d)
        2'd0: begin
            bias_buf_rd_dat_mux[ 0 +: 64] = bias_buf_sram_qb[0][0];
            bias_buf_rd_dat_mux[64 +: 64] = bias_buf_sram_qb[0][1];
        end

        2'd1: begin
            bias_buf_rd_dat_mux[ 0 +: 64] = bias_buf_sram_qb[1][0];
            bias_buf_rd_dat_mux[64 +: 64] = bias_buf_sram_qb[1][1];
        end

        2'd2: begin
            bias_buf_rd_dat_mux[ 0 +: 64] = bias_buf_sram_qb[2][0];
            bias_buf_rd_dat_mux[64 +: 64] = bias_buf_sram_qb[2][1];
        end

        2'd3: begin
            bias_buf_rd_dat_mux[ 0 +: 64] = bias_buf_sram_qb[3][0];
            bias_buf_rd_dat_mux[64 +: 64] = bias_buf_sram_qb[3][1];
        end

        default: begin
            bias_buf_rd_dat_mux = 128'd0;
        end
    endcase
end

assign bias_rd_dat_mux = bias_buf_rd_dat_mux;

`endif

endmodule
