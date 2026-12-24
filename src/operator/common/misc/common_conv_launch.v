//=================================================================
// common_conv_launch —— 卷积算子(convfp / convi8)从「CSR 的一个 start」到「各部件的启动脉冲」之间的那点逻辑。
//
// 谁例化它:ops/conv/conv_top.v、ops/conv/conv_top.v(实例名都是 u_launch)。不例化别的模块。
//   寄存器堆是生成的 convfp_csr / convi8_csr;寄存器堆以外、启动相关的这几件事放在这里,两个算子共用一份。
//
// 做什么:
//   1. 启动。start(CSR 的一拍)延迟 LAUNCH_DELAY 拍后,按 mode.launch 的 8 个位各出一拍启动脉冲。
//      为什么要延迟:算子核里有几个由配置派生的量是两级寄存器(例如权重总拍数 → 突发数),
//      配置写完到这些量稳定要两拍。CSR 的 start 紧跟着 CTRL 的写,所以在这里延迟 3 拍,保证派生量已经是新配置的。
//   2. 模式位。Conv_mode / BN_mode / ResAdd_mode 由各自的启动脉冲置位、wdma_done 清零。
//   3. 性能计数。四个部件(特征图 DMA / 权重 DMA / 激活侧 FSM / 权重侧 FSM)各自工作期间的时钟数,start 清零。
//      经 CSR 的只读状态寄存器读出,每次 start 从 0 数。
//   4. 配置错误。fsm_dat 启动那一拍把算子核组合出来的 cfg_err_i 锁下来(到下一次启动才变),
//      不为 0 时给一拍 err_o,CSR 据此置 STATUS.err。
//=================================================================
module common_conv_launch #(
    parameter LAUNCH_DELAY = 3  // start 到启动脉冲的拍数(≥ 1)
) (
    input             clk,                 // 时钟
    input             rst_n,               // 复位,低有效
    // ---- 来自 CSR ----
    input             start,               // CTRL.start,一拍
    input             launch_dma_dat,      // mode.launch:这次要启动哪些部件
    input             launch_dma_wt,
    input             launch_buf_init,
    input             launch_fsm_dat,
    input             launch_fsm_wt,
    input             launch_wdma,
    input             launch_bn,
    input             launch_resadd,
    input             dma_dat_reuse,       // mode.reuse:沿用 SRAM 里上一次的特征图(DMA 不搬,也不会有 done)
    input             dma_wt_reuse,        // mode.reuse:沿用上一次的权重
    // ---- 启动脉冲,各一拍 ----
    output reg        dma_DAT_start,
    output reg        dma_WT_start,
    output reg        buf_init,
    output reg        fsm_dat_start,
    output reg        fsm_wt_start,
    output reg        wdma_start,
    output reg        BN_start,
    output reg        ResAdd_start,
    // ---- 来自算子核的完成脉冲 ----
    input             dma_dat_done,        // 特征图收完
    input             dma_wt_done,         // 权重收完
    input             fsm_dat_done,        // 激活侧最后一步读请求握手
    input             fsm_wt_done,         // 权重侧最后一步读请求握手
    input             wdma_done,           // 一趟写回完成;清模式位
    input      [7:0]  cfg_err_i,           // 配置错误(算子核组合给出,位的含义见例化处)
    // ---- 模式位(电平) ----
    output reg        Conv_mode,           // dma_DAT_start 置、wdma_done 清;数据通路里没有作用
    output reg        BN_mode,             // 1 = 走 BN 级
    output reg        ResAdd_mode,         // 1 = 走残差级
    output            BN_ResAdd_mode,      // = BN_mode & ResAdd_mode
    // ---- 给 CSR 的状态 ----
    output reg [31:0] dma_dat_cycles,      // 特征图 DMA 工作的时钟数
    output reg [31:0] dma_wt_cycles,       // 权重 DMA 工作的时钟数
    output reg [31:0] fsm_dat_cycles,      // 激活侧 FSM 工作的时钟数
    output reg [31:0] fsm_wt_cycles,       // 权重侧 FSM 工作的时钟数
    output reg [7:0]  cfg_err,             // 锁存的配置错误
    output reg        err_o                // 一拍:这次启动的配置错误不为 0
);

//=== 1. 启动 ==========================================================
reg [LAUNCH_DELAY-1:0] start_d;
always @(posedge clk or negedge rst_n)
    if (~rst_n) start_d <= {LAUNCH_DELAY{1'b0}};
    else        start_d <= {start_d[LAUNCH_DELAY-2:0], start};
wire go = start_d[LAUNCH_DELAY-1];

always @(posedge clk or negedge rst_n)
    if (~rst_n) begin
        dma_DAT_start <= 1'b0; dma_WT_start <= 1'b0; buf_init   <= 1'b0; fsm_dat_start <= 1'b0;
        fsm_wt_start  <= 1'b0; wdma_start   <= 1'b0; BN_start   <= 1'b0; ResAdd_start  <= 1'b0;
    end else begin
        dma_DAT_start <= go & launch_dma_dat;
        dma_WT_start  <= go & launch_dma_wt;
        buf_init      <= go & launch_buf_init;
        fsm_dat_start <= go & launch_fsm_dat;
        fsm_wt_start  <= go & launch_fsm_wt;
        wdma_start    <= go & launch_wdma;
        BN_start      <= go & launch_bn;
        ResAdd_start  <= go & launch_resadd;
    end

//=== 2. 模式位 ========================================================
always @(posedge clk or negedge rst_n)
    if (~rst_n) begin
        Conv_mode <= 1'b0; BN_mode <= 1'b0; ResAdd_mode <= 1'b0;
    end else begin
        if (dma_DAT_start)  Conv_mode   <= 1'b1; else if (wdma_done) Conv_mode   <= 1'b0;
        if (BN_start)       BN_mode     <= 1'b1; else if (wdma_done) BN_mode     <= 1'b0;
        if (ResAdd_start)   ResAdd_mode <= 1'b1; else if (wdma_done) ResAdd_mode <= 1'b0;
    end
assign BN_ResAdd_mode = BN_mode & ResAdd_mode;

//=== 3. 性能计数 ======================================================
// 工作电平:启动置、完成清。沿用时 DMA 不搬、不会有 done,所以不置。
reg dma_dat_busy, dma_wt_busy, fsm_dat_busy, fsm_wt_busy;
always @(posedge clk or negedge rst_n)
    if (~rst_n) begin
        dma_dat_busy <= 1'b0; dma_wt_busy <= 1'b0; fsm_dat_busy <= 1'b0; fsm_wt_busy <= 1'b0;
    end else begin
        if (dma_DAT_start & ~dma_dat_reuse) dma_dat_busy <= 1'b1; else if (dma_dat_done) dma_dat_busy <= 1'b0;
        if (dma_WT_start  & ~dma_wt_reuse)  dma_wt_busy  <= 1'b1; else if (dma_wt_done)  dma_wt_busy  <= 1'b0;
        if (fsm_dat_start)                  fsm_dat_busy <= 1'b1; else if (fsm_dat_done) fsm_dat_busy <= 1'b0;
        if (fsm_wt_start)                   fsm_wt_busy  <= 1'b1; else if (fsm_wt_done)  fsm_wt_busy  <= 1'b0;
    end

always @(posedge clk or negedge rst_n)
    if (~rst_n) begin
        dma_dat_cycles <= 32'd0; dma_wt_cycles <= 32'd0; fsm_dat_cycles <= 32'd0; fsm_wt_cycles <= 32'd0;
    end else if (start) begin
        dma_dat_cycles <= 32'd0; dma_wt_cycles <= 32'd0; fsm_dat_cycles <= 32'd0; fsm_wt_cycles <= 32'd0;
    end else begin
        if (dma_dat_busy) dma_dat_cycles <= dma_dat_cycles + 32'd1;
        if (dma_wt_busy)  dma_wt_cycles  <= dma_wt_cycles  + 32'd1;
        if (fsm_dat_busy) fsm_dat_cycles <= fsm_dat_cycles + 32'd1;
        if (fsm_wt_busy)  fsm_wt_cycles  <= fsm_wt_cycles  + 32'd1;
    end

//=== 4. 配置错误 ======================================================
// [3](权重不足一拍)只在这次真的要搬权重时才算。
wire [7:0] cfg_err_now = {cfg_err_i[7:4], cfg_err_i[3] & dma_WT_start, cfg_err_i[2:0]};
always @(posedge clk or negedge rst_n)
    if (~rst_n) begin
        cfg_err <= 8'd0;
        err_o   <= 1'b0;
    end else begin
        if (fsm_dat_start) cfg_err <= cfg_err_now;
        err_o <= fsm_dat_start & (|cfg_err_now);
    end

endmodule
