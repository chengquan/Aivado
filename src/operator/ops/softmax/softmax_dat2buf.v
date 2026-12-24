`include "MATRIX_defines.vh"
//=================================================================
// softmax_dat2buf —— Softmax 的读数据接收(三趟共用):收下输入拍、做掩码、给出行号。名字里的 buf 是沿用的,这里没有缓存。
//   谁例化它:softmax_top(u_dat2buf)。
//   testbench 按层次路径引用本模块的 original_dat、original_dat_vld、row、ch_addr,这四个名字不要改。
//
//   输入:rd_resp_*;rd_resp_rdy = working & FSM_go;rd_fifo_pop 每收一拍给一拍。
//     FSM_go:stage0 / stage1 期间恒为 1;stage2 期间 = credit 不为 0(这里没有状态机,名字是沿用的)。
//     credit_cnt 初值 Softmax_delay(= 下游 FIFO 深度),每次 start 重置;stage2 每收一拍减 1,下游每取走一拍(credit_vld)加 1。
//   输出(组合,与收下的那一拍同拍):
//     original_dat_vld / original_dat   ⚠ 名字叫 original,给出的是「掩码之后」的数据。
//     original_dat_addr   段内行号 row_cnt(0…seg_m-1)。
//     row          全局行号 = seg_idx × AXI_BURST_LEN_SOFTMAX + 段内行号;ch_addr = 通道组号。
//   掩码:通道号 ≥「不掩码长度」的那几路换成 16'hFBFF(FP16 最负的有限值)。
//     不掩码长度 unmasked_len = mask_en ? mask_offset + row + 1 : n。
//     mask_en = 0 时它同样起作用:通道号 ≥ n(= token_in)的补齐路也被换成最负值,不参与 max 与 Σ。
//   计数:row_cnt(行)→ ch_cnt(通道组);收满 n_groups × seg_m 拍后 working 清 0。
//   `ifdef SOFTMAX_PROBE / SM_BUF_PROBE:仿真打印。
//=================================================================

module softmax_dat2buf
#(
    parameter TOUT                       = 16,                        // 一拍的通道数;例化方显式传(默认值不起作用,档位从顶层来)
    parameter LOG2_TOUT                  = $clog2(TOUT),                 // log2(TOUT),随 TOUT 算出
    parameter AXI_DW                     = `MAX_DAT_DW * TOUT * `Tb,     // 一拍 AXI 数据的位宽 = TOUT 个 FP16
    parameter AXI_BURST_LEN_SOFTMAX      = `AXI_BURST_LEN_SOFTMAX,       // Softmax 一段最多几行,也是按行寄存器组的项数(默认 128)
    parameter MAX_DAT_DW                 = `MAX_DAT_DW,                  // 一个数据元素的位宽(FP16 = 16)
    parameter Softmax_delay              = `Softmax_delay,               // 输出 FIFO 深度 = credit 初值,宏 Softmax_delay(5)
    parameter log2_AXI_BURST_LEN_SOFTMAX = `log2_AXI_BURST_LEN_SOFTMAX,  // 段内行号的位宽 = log2(AXI_BURST_LEN_SOFTMAX)
    parameter log2_Matrix_ch             = `log2_Matrix_ch,              // 通道数字段的位宽,宏 log2_Matrix_ch(16)
    parameter log2_Matrix_pixel          = `log2_Matrix_pixel            // 行数 / 像素数字段的位宽,宏 log2_Matrix_pixel(16)
)
(
    input                                   clk,                // 时钟
    input                                   rst_n,              // 复位,低有效

    // from CSR
    input                                   start,              // 一拍:每趟开始时给(rdma_start),同时重置 credit
    input                                   stage0_working,     // stage0 期间不看 credit
    input                                   stage1_working,     // stage1 期间不看 credit
    input                                   stage2_working,     // stage2 期间受 credit 限制,收一拍扣一个

    input                                   mask_en,          // CSR mode.mask_en:1 = 因果掩码
    input  [log2_Matrix_pixel-1:0]          seg_m,               // 本段行数
    input  [log2_Matrix_ch-LOG2_TOUT:0]     n_groups,      // 通道组数
    input  [log2_Matrix_ch-1:0]             n,              // CSR n:不掩码时的有效通道数
    input  [log2_Matrix_pixel-1:0]          mask_offset,         // CSR mask_offset:掩码长度 = mask_offset + 全局行号 + 1

    // rd response from MCIF
    input  [log2_Matrix_pixel-1:0]          seg_idx,        // 段号;全局行号 = 段号 × AXI_BURST_LEN_SOFTMAX + 段内行号
    input                                   rd_resp_vld,        // MCIF 读响应(数据):有效
    output                                  rd_resp_rdy,        // = working & FSM_go
    input  [AXI_DW-1:0]                     rd_resp_pkt,        // 一拍读数据:一行的 TOUT 个 FP16 通道
    output                                  rd_fifo_pop,        // 每收下一拍给一拍,归还 MCIF 的读 credit

    output [AXI_DW-1:0]                     original_dat,       // 掩码之后的 TOUT 个 FP16,与收数同拍(组合)
    output                                  original_dat_vld,   // = 收下一拍(组合)
    output [log2_AXI_BURST_LEN_SOFTMAX-1:0] original_dat_addr,  // 段内行号 0…seg_m-1
    output [log2_Matrix_pixel-1:0]          row,         // 全局行号;上层没人读,tb 引用
    output [log2_Matrix_ch-1:0]             ch_addr,            // 通道组号;上层没人读,tb 引用

    input                                   credit_vld          // 下游 FIFO 被取走一拍,credit 加 1
);

reg  [32-1:0] credit_cnt;
wire          FSM_go = stage0_working | stage1_working | ( (credit_cnt != 0) & stage2_working );

wire credit_cnt_decrease = rd_resp_vld & rd_resp_rdy & stage2_working;
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        credit_cnt <= Softmax_delay;
    else
        if (start)
            credit_cnt <= Softmax_delay;
        else
            case ({credit_cnt_decrease, credit_vld})
                2'b01: begin if (credit_cnt != Softmax_delay) credit_cnt <= credit_cnt + 1; end
                2'b10: credit_cnt <= credit_cnt - 1;
            endcase


assign rd_fifo_pop = rd_resp_vld & rd_resp_rdy;

reg  [log2_AXI_BURST_LEN_SOFTMAX-1:0] row_cnt;
wire                                  row_cnt_will_update_now = rd_resp_vld & rd_resp_rdy;
wire                                  row_cnt_is_max_now = (row_cnt == seg_m - 1);
always @(posedge clk or negedge rst_n)
begin
    if (~rst_n)
        row_cnt <= 0;
    else
        if (row_cnt_will_update_now)
        begin
            if (row_cnt_is_max_now)
                row_cnt <= 0;
            else
                row_cnt <= row_cnt + 1;
        end
end


reg  [log2_Matrix_ch-1:0] ch_cnt;
wire                      ch_cnt_will_update_now = row_cnt_will_update_now & row_cnt_is_max_now;
wire                      ch_cnt_is_max_now = (ch_cnt == n_groups - 1);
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

reg  working;
wire done = ch_cnt_will_update_now & ch_cnt_is_max_now;
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        working <= 1'b0;
    else
        if (start)
            working <= 1'b1;
        else
            if (done)
                working <= 1'b0;

assign rd_resp_rdy = FSM_go & working;
/////////////////////////////////////////////////////////////

assign original_dat_addr = row_cnt;
assign row = (seg_idx * AXI_BURST_LEN_SOFTMAX + row_cnt);
assign ch_addr = ch_cnt;
assign original_dat_vld = rd_resp_vld & rd_resp_rdy;


wire [log2_Matrix_pixel-1:0] unmasked_len = mask_en ? (mask_offset + row + 1) : n;
wire [log2_Matrix_pixel-1:0] current_ch_addr_min = ch_addr << LOG2_TOUT;
wire [log2_Matrix_pixel-1:0] current_ch_addr_max = current_ch_addr_min + TOUT - 1;
// 下面这个 always 的三个分支结果相同,mask_start_ch 恒等于 unmasked_len
// (current_ch_addr_min / max 只出现在不影响结果的条件里)。
reg [log2_Matrix_pixel-1:0] mask_start_ch;
always @(*)
begin
    if (unmasked_len < current_ch_addr_min)
        mask_start_ch = mask_en ? unmasked_len : n;
    else
        if (unmasked_len > current_ch_addr_max)
            mask_start_ch = mask_en ? (mask_offset + row + 1) : n;
        else
            mask_start_ch = mask_en ? unmasked_len : n;
end

reg [MAX_DAT_DW*TOUT-1:0] masked_dat;
genvar i;
generate
    for (i = 0; i < TOUT; i = i + 1)
    begin:mask
        always @(*)
        begin
            if ((i + (ch_addr << LOG2_TOUT)) >= mask_start_ch)
                masked_dat[MAX_DAT_DW*i+:MAX_DAT_DW] = 16'b1_11110_1111111111;
            else
                masked_dat[MAX_DAT_DW*i+:MAX_DAT_DW] = rd_resp_pkt[MAX_DAT_DW*i+:MAX_DAT_DW];
        end
    end
endgenerate

assign original_dat = masked_dat;

`ifdef SOFTMAX_PROBE
always @(posedge clk)
    if (original_dat_vld)
        $display("[s2b] pixel=%0d ch_grp=%0d dat=%h", row, ch_addr, masked_dat);
`endif

`ifdef SM_BUF_PROBE
// What ACTUALLY enters the accelerator buffer, separating the raw DMA read
// (rd_resp_pkt) from the post-mask value (masked_dat/original_dat). Lets us tell
// "DMA delivered wrong data to the burst-last row" from "compute went wrong".
// Focus on burst boundary rows (pixel 30/31/32 and 62/63/64) to cut noise.
always @(posedge clk)
    if (original_dat_vld &&
        (row == 30 || row == 31 || row == 32 ||
         row == 62 || row == 63 || row == 64))
        $display("[sm-buf] pixel=%0d ch_grp=%0d rawDMA=%h ->buf=%h",
                 row, ch_addr, rd_resp_pkt, masked_dat);
`endif

endmodule
