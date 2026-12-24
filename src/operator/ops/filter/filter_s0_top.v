`include "ELEM_defines.vh"
//-----------------------------------------------------------------
// filter_s0_top.v —— Filter 阶段 0:把 1D 卷积的权重从 DDR 读进片上权重缓冲 u_wt_buf,并提供 u_wt_buf 的读口。
//
//   谁例化它:filter_ctrl_top(实例 u_s0_top)。它例化:common_misc_center_buf u_wt_buf(宽 CONV1D_BRAM_WT_WIDTH = 21 × 16 位,
//   深 ELEM_FILTER_WT_DEPTH;同步读,rd_en 的下一拍出数据和 vld)。
//
//   一个「权重组」= CONV1D_Tin(21)个 FP16 = u_wt_buf 的一个字,在 DDR 里占 CONV1D_TIN_DIV_TOUT = ceil(21 / TOUT) 拍。
//   三段逻辑,都由 start 启动:
//     DMA      发读命令,一共读 wt_Tout_slice_num 拍,按 AXI_BURST_LEN 切突发;偏移 = 突发号 × 一个满突发的字节数。
//     Dat2buf  收数(rd_resp_rdy = dat2buf_working,不反压)。beat_in_group_cnt 数组内第几拍,Group_cnt 数第几组;
//              一组的最后一拍到达时,把前几拍(beat_hold)和这一拍拼起来取低 CONV1D_BRAM_WT_WIDTH 位,
//              写进 u_wt_buf[Group_cnt](一组只占一拍时直接取这一拍的低位,见 generate 的两个分支)。
//              收满 wt_group_num 组 → done(= dat2buf_done,组合信号,与最后一拍握手同拍)。
//     WT BUF   读口 rd_wt_en / rd_wt_addr / rd_wt_out / wt_out_vld 给 filter_s1_top 用。
//
//   读多少拍 wt_Tout_slice_num 由 wt_group_num 算出(CSR v2),
//   应当满足 wt_Tout_slice_num = wt_group_num × CONV1D_TIN_DIV_TOUT。
//
// ⚠ u_wt_buf 的写地址是 Group_cnt 截到 ELEM_FILTER_WT_LOG2DEPTH 位:wt_group_num 大于缓冲深度(默认 8)时回绕、
//   覆盖前面的组。深度的算法见 ELEM_defines.vh 里 CONV1D_WT_DEPTH 旁的说明。
// ⚠ 参数 AXI_BURST_LEN 上层没有传,取的是宏;与 log2_AXI_BURST_LEN 要改必须一起改。
//-----------------------------------------------------------------

module filter_s0_top
#(
    parameter TOUT                = 16,                                  // 每拍 AXI 数据里的 FP16 个数(2 的幂;transformer bit 为 16)
    parameter LOG2_TOUT           = $clog2(TOUT),                           // log2(TOUT);除以 TOUT 都写成右移它
    parameter AXI_DW              = `MAX_DAT_DW * TOUT * `Tb,               // 一拍 AXI 数据的位宽 = TOUT 个 FP16
    parameter CONV1D_TIN_DIV_TOUT = (`CONV1D_Tin + TOUT - 1) >> LOG2_TOUT,  // 一个权重组占几拍 = ceil(21 / TOUT),TOUT 为 8/16/32 时 3/2/1
    // Filter weight-BRAM depth knob (threaded from elem_group / filter_shell).
    // Defaults == global macros (zero regression).
    parameter ELEM_FILTER_WT_DEPTH     = `CONV1D_WT_DEPTH,         // u_wt_buf 深度(字数,一字 = 一个权重组)
    parameter ELEM_FILTER_WT_LOG2DEPTH = `log2_CONV1D_WT_DEPTH,    // u_wt_buf 地址位宽;写地址 Group_cnt 截到这么多位
    parameter AXI_BURST_LEN            = `AXI_BURST_LEN,           // 一个满突发的拍数;上层没传,取宏 `AXI_BURST_LEN
    parameter CONV1D_BRAM_WT_WIDTH     = `CONV1D_BRAM_WT_WIDTH,    // u_wt_buf 字宽 = 21 个 FP16 = 336 位
    parameter log2_AXI_BURST_LEN       = `log2_AXI_BURST_LEN,      // 突发长度的 log2,也是包里「拍数-1」字段的位宽
    parameter log2_CONV1D_MAX_WT_NUM   = `log2_CONV1D_MAX_WT_NUM,  // 8;拍数、组数和几个计数器的位宽
    parameter log2_MAX_DAT_DW          = `log2_MAX_DAT_DW          // log2(16) = 4,只用来把拍数换算成字节偏移
)
(
    input                                     clk,                // 时钟
    input                                     rst_n,              // 复位,低有效

    input                                     start,              // 1 拍脉冲(CTRL.subfunc = 0 起跑),同时启动 DMA 段和收数段
    output reg                                working,            // start 置 1、done 清 0;filter_ctrl_top 用它选通 MCIF
    output                                    done,               // 收满 wt_group_num 组那拍(组合,与最后一拍握手同拍)

    input      [32-1:0]                       wt_in_base_addr,    // 权重的字节基址(CSR taps_base)
    input      [log2_CONV1D_MAX_WT_NUM-1:0]   wt_group_num,       // 一共收几组(CSR tap_groups)

    // rd CMD to MCIF
    output                                    rd_req_vld,         // = dma_working,start 后一直举着,最后一条命令握手后落下
    input                                     rd_req_rdy,         // MCIF 读请求:就绪
    output     [log2_AXI_BURST_LEN+32+32-1:0] rd_req_pkt,         // {拍数-1, wt_in_base_addr, 突发号 × 满突发字节数}

    // rd response from MCIF
    input                                     rd_resp_vld,        // MCIF 读响应(数据):有效
    output                                    rd_resp_rdy,        // = dat2buf_working,不反压
    input      [AXI_DW-1:0]                   rd_resp_pkt,        // 一拍权重(TOUT 个 FP16),CONV1D_TIN_DIV_TOUT 拍拼成一组
    output                                    rd_fifo_pop,        // 读响应握手那拍为 1,MCIF 据此归还 1 个读 credit

    input                                     rd_wt_en,           // S1 的 wt_fsm 读 u_wt_buf 的使能
    input      [ELEM_FILTER_WT_LOG2DEPTH-1:0] rd_wt_addr,         // 第几个权重组
    output     [CONV1D_BRAM_WT_WIDTH-1:0]     rd_wt_out,          // rd_wt_en 下一拍出:一组 21 个 FP16,tap k 在 [16k+:16]
    output                                    wt_out_vld          // = rd_wt_en 打一拍
);

// 一共读几拍 = 组数 × 每组拍数(在这里算,不由软件另写)。
wire [log2_CONV1D_MAX_WT_NUM-1:0] wt_Tout_slice_num = wt_group_num * CONV1D_TIN_DIV_TOUT;
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        working <= 1'b0;
    else
        if (start)
            working <= 1'b1;
        else
            if (done)
                working <= 1'b0;

///////////////////////////////// DMA  //////////////////////////////////////
reg  dma_working;
wire dma_done;
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        dma_working <= 1'b0;
    else
        if (start)
            dma_working <= 1'b1;
        else
            if (dma_done)
                dma_working <= 1'b0;

reg  [log2_CONV1D_MAX_WT_NUM-1:0] burst_cnt;
wire                              burst_cnt_is_max_now = ( burst_cnt == ((wt_Tout_slice_num - 1) >> log2_AXI_BURST_LEN) );
wire                              burst_cnt_will_update_now = rd_req_vld & rd_req_rdy;
always @(posedge clk or negedge rst_n)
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


assign dma_done = burst_cnt_is_max_now & burst_cnt_will_update_now;
assign rd_req_vld = dma_working;

wire [log2_AXI_BURST_LEN-1:0] cmd_len = burst_cnt_is_max_now ? (wt_Tout_slice_num[log2_AXI_BURST_LEN-1:0] - 1) : (AXI_BURST_LEN - 1);
wire [31:0]                   cmd_addr = burst_cnt << (log2_MAX_DAT_DW - 3 + LOG2_TOUT + log2_AXI_BURST_LEN);

assign rd_req_pkt = {cmd_len, wt_in_base_addr, cmd_addr};


///////////////////////////////  Dat2buf ////////////////////////////////////////
assign rd_fifo_pop = rd_resp_vld & rd_resp_rdy;

reg  dat2buf_working;
wire dat2buf_done;
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        dat2buf_working <= 1'b0;
    else
        if (start)
            dat2buf_working <= 1'b1;
        else
            if (dat2buf_done)
                dat2buf_working <= 1'b0;


reg  [log2_CONV1D_MAX_WT_NUM-1:0] beat_in_group_cnt;
wire                              beat_in_group_cnt_is_max_now = (beat_in_group_cnt == CONV1D_TIN_DIV_TOUT - 1);
wire                              beat_in_group_cnt_will_update_now = rd_resp_vld & rd_resp_rdy;
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        beat_in_group_cnt <= 0;
    else
        if (beat_in_group_cnt_will_update_now)
        begin
            if (beat_in_group_cnt_is_max_now)
                beat_in_group_cnt <= 0;
            else
                beat_in_group_cnt <= beat_in_group_cnt + 1;
        end

reg  [log2_CONV1D_MAX_WT_NUM-1:0] Group_cnt;
wire                              Group_cnt_is_max_now = (Group_cnt == wt_group_num - 1);
wire                              Group_cnt_will_update_now = beat_in_group_cnt_is_max_now & beat_in_group_cnt_will_update_now;
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        Group_cnt <= 0;
    else
        if (Group_cnt_will_update_now)
        begin
            if (Group_cnt_is_max_now)
                Group_cnt <= 0;
            else
                Group_cnt <= Group_cnt + 1;
        end

assign rd_resp_rdy = dat2buf_working;
assign dat2buf_done = Group_cnt_is_max_now & Group_cnt_will_update_now;
assign done = dat2buf_done;

/////////////////////////////// WT BUF /////////////////////////////////////

wire [CONV1D_BRAM_WT_WIDTH-1:0]     wr_wt_dat;
wire                                wr_wt_en;
wire [ELEM_FILTER_WT_LOG2DEPTH-1:0] wr_wt_addr;

// Tout 档位适配:CONV1D_TIN_DIV_TOUT = ceil(CONV1D_Tin/Tout)。
//   多 beat 攒拼(>1)时把前 N-1 beat 攒进 prev_beats,末 beat 拼 {rd_resp_pkt,prev_beats} 取低 336bit。
//   但 T32 下该值=1(单 beat 512bit 已含全部 21 权重 336bit):
//     · reg [AXI_DW*(1-1)-1:0]prev_beats = reg[-1:0] 在 Verilog 是【2bit】(非零宽)!
//       → {rd_resp_pkt,prev_beats} 会把权重整体左移 2bit,全部权重错。
//   故按 TIN_DIV_TOUT 是否=1 走两条静态分支:=1 直取 rd_resp_pkt 低位,>1 才攒拼。
generate
if (CONV1D_TIN_DIV_TOUT == 1)
begin:wt_single_beat
    assign wr_wt_dat = rd_resp_pkt[CONV1D_BRAM_WT_WIDTH-1:0];
end
else
begin:wt_multi_beat
    reg [AXI_DW*(CONV1D_TIN_DIV_TOUT-1)-1:0] prev_beats;
    reg [AXI_DW-1:0]                         beat_hold [CONV1D_TIN_DIV_TOUT-2:0];
    genvar i;
    for (i = 0; i <= CONV1D_TIN_DIV_TOUT - 2; i = i + 1)
    begin:mem_in
        always @(posedge clk)
            if (rd_resp_vld & rd_resp_rdy & (beat_in_group_cnt == i))
                beat_hold[i] <= rd_resp_pkt;

        always @(*)
            prev_beats[AXI_DW*i+:AXI_DW] = beat_hold[i];
    end
    wire [AXI_DW*CONV1D_TIN_DIV_TOUT-1:0] group_dat = {rd_resp_pkt, prev_beats};
    assign wr_wt_dat = group_dat[CONV1D_BRAM_WT_WIDTH-1:0];
end
endgenerate

assign wr_wt_en = rd_resp_vld & rd_resp_rdy & (beat_in_group_cnt == CONV1D_TIN_DIV_TOUT - 1);
assign wr_wt_addr = Group_cnt;

// 8(D)*336(W)= 1KB
common_misc_center_buf #
(
   .DATA_WIDTH (CONV1D_BRAM_WT_WIDTH),
   .DEPTH      (ELEM_FILTER_WT_DEPTH),
   .log2_DEPTH (ELEM_FILTER_WT_LOG2DEPTH)
)u_wt_buf
(
    .clk        (clk),
    .rst_n      (rst_n),

    // Wr Port
    .wr_en      (wr_wt_en),
    .wr_addr    (wr_wt_addr),
    .wr_dat     (wr_wt_dat),

    // Rd Port
    .rd_en      (rd_wt_en),
    .rd_addr    (rd_wt_addr),
    .rd_dat_vld (wt_out_vld),
    .rd_dat     (rd_wt_out)
);

endmodule
