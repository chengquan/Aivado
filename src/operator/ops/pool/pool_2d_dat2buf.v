`include "POOL_defines.vh"

//=================================================================
// pool_2d_dat2buf —— 1D 结果 → 2D ping-pong 缓冲的写侧。纯数据驱动,没有 start / working 标志。
//
//   谁例化它:pool_2d_top(实例 u_2d_dat2buf)。本模块不例化别的模块。
//
//   做什么:每收下一拍 1D 结果,打一拍后写进当前选中的缓冲:
//     wr_dat / wr_addr 是寄存器;握手的下一拍,被选中的那个缓冲的 wr_dat_vld0 / wr_dat_vld1 高一拍。
//     wr_addr        = out_w_per_split_cnt + h_ky_cnt·out_width_now:
//                      一个宽度 tile 的 in_height_now 行 × out_width_now 列,按行优先存。
//     wr_addr_max0/1 = out_width_now·in_height_now(这个 tile 要写多少个,不是最大地址;
//                      缓冲写到地址 wr_addr_max−1 就转成读模式)。
//     pingpong_wr_sel:0 写缓冲 0,1 写缓冲 1;每写完一个宽度 tile 翻转一次。
//   位置计数(由内到外):out_w_per_split_cnt(tile 内的输出列)→ h_ky_cnt(tile 内的行)
//     → split_w_cnt(宽度 tile)→ split_h_cnt(高度 tile)。
//
//   握手:pool_2D_in_rdy = 两个缓冲 wr_rdy 的「或」(见下面的 ⚠)。
//=================================================================
module pool_2d_dat2buf
#(
    parameter TOUT = `POOL_Tout  // 每拍并行通道数(= 一个像素的字节数),由 pool_top 逐级传下
)
(
    input                                             clk,               // 时钟
    input                                             rst_n,             // 复位,低有效

    // from CSR
    input      [`POOL_log2_W-1:0]                       split_w_num,       // 宽度方向 tile 数,CSR reg 12
    input      [`POOL_log2_W-1:0]                       first_width_out,   // 第一个宽度 tile 的输出列数,CSR reg 16
    input      [`POOL_log2_W-1:0]                       middle_width_out,  // 中间宽度 tile 的输出列数,CSR reg 17
    input      [`POOL_log2_W-1:0]                       last_width_out,    // 最后一个宽度 tile 的输出列数,CSR reg 18

    input      [`POOL_log2_H-1:0]                       split_h_num,       // 高度方向 tile 数,CSR reg 31;须等于 h_out
    input      [`POOL_log2_H-1:0]                       first_height_in,   // 第一个高度 tile 的输入行数,CSR reg 32
    input      [`POOL_log2_H-1:0]                       middle_height_in,  // 中间高度 tile 的输入行数,CSR reg 33
    input      [`POOL_log2_H-1:0]                       last_height_in,    // 最后一个高度 tile 的输入行数,CSR reg 34

    // dat from pool_1D_out_fifo
    input                                             pool_2D_in_vld,    // 入口 FIFO 不空
    input      [TOUT*(`POOL_MAX_DAT_DW+`POOL_log2_K)-1:0] pool_2D_in_pd,     // 一个 1D 结果,TOUT 个 12 位有符号
    output                                            pool_2D_in_rdy,    // = 两个 2D 缓冲 wr_rdy 的「或」;为 1 即让入口 FIFO 出队

    // dat to buf_2D
    input                                             wr_dat_rdy0,       // = 2D 缓冲 0 处于写模式
    input                                             wr_dat_rdy1,       // = 2D 缓冲 1 处于写模式
    output reg                                        wr_dat_vld0,       // 缓冲 0 的写使能:握手且选中缓冲 0 的下一拍高一拍
    output reg [`POOL_log2_2D_DAT_IN_DEP:0]        wr_addr_max0,      // = out_width_now·in_height_now(这个 tile 要写的个数)
    output reg                                        wr_dat_vld1,       // 缓冲 1 的写使能:握手且选中缓冲 1 的下一拍高一拍
    output reg [`POOL_log2_2D_DAT_IN_DEP:0]        wr_addr_max1,      // = out_width_now·in_height_now(这个 tile 要写的个数)
    output reg [`POOL_log2_2D_DAT_IN_DEP-1:0]      wr_addr,           // out_w_per_split_cnt + h_ky_cnt·out_width_now(行优先),打过一拍
    output reg [TOUT*(`POOL_MAX_DAT_DW+`POOL_log2_K)-1:0] wr_dat             // 收下的 1D 结果,打过一拍

);
// 与 pool_1d_dat2buf 同一种写法:对上游的 ready 只看【被选中】的缓冲的 ready(assign 在下面 pingpong_wr_sel 的声明之后)。
//   若用两个缓冲 ready 的「或」:一个宽度 tile 的最后一拍被收下之后的那一拍,pingpong_wr_sel 已经翻到另一个缓冲,
//   刚写完的缓冲还在写模式;这一拍如果另一个缓冲还在读模式、上游又正好有数据,这拍数据会被握手但不会写进任何缓冲。
//   与 1D 侧是同一个模型、同一组定理(formal/AivadoFormal/Pool.lean 的 pp_*)。这里的上游是一个 FIFO,有数就一直 valid,
//   所以用「或」时只要另一个缓冲因下游反压没读完就会丢;仿真(formal/cosim/run_pool.sh)里写数据通道被反压得足够久
//   即可见到(默认那组每拍 94% 概率停顿、或连着停 96 拍;窗口宽 1 那组连着停 32 拍)。

reg [`POOL_log2_W-1:0] out_w_per_split_cnt;
reg [`POOL_log2_W-1:0] split_w_cnt;
reg [`POOL_log2_W-1:0] out_width_now;
always @(*)
begin
    case (split_w_cnt)
                0: out_width_now = first_width_out;
    split_w_num - 1: out_width_now = last_width_out;
          default: out_width_now = middle_width_out;
    endcase
end

wire out_w_per_split_cnt_will_update_now = pool_2D_in_vld & pool_2D_in_rdy;
wire out_w_per_split_cnt_is_max_now = (out_w_per_split_cnt == out_width_now - 1);
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        out_w_per_split_cnt <= 'd0;
    else
        if (out_w_per_split_cnt_will_update_now)
        begin
            if (out_w_per_split_cnt_is_max_now)
                out_w_per_split_cnt <= 'd0;
            else
                out_w_per_split_cnt <= out_w_per_split_cnt + 'd1;
        end

reg [`POOL_log2_H-1:0] split_h_cnt;
reg [`POOL_log2_K-1:0] h_ky_cnt;
reg [`POOL_log2_H-1:0] in_height_now;
always @(*)
begin
    case (split_h_cnt)
                0: in_height_now = first_height_in;
    split_h_num - 1: in_height_now = last_height_in;
          default: in_height_now = middle_height_in;
    endcase
end

wire h_ky_cnt_will_update_now = out_w_per_split_cnt_will_update_now & out_w_per_split_cnt_is_max_now;
wire h_ky_cnt_is_max_now = (h_ky_cnt == in_height_now - 1);

always @(posedge clk or negedge rst_n)
begin
    if (~rst_n)
        h_ky_cnt <= 0;
    else
        if (h_ky_cnt_will_update_now)
        begin
            if (h_ky_cnt_is_max_now)
                h_ky_cnt <= 0;
            else
                h_ky_cnt <= h_ky_cnt + 1;

        end
end

wire split_w_cnt_will_update_now = h_ky_cnt_will_update_now & h_ky_cnt_is_max_now;
wire split_w_cnt_is_max_now = (split_w_cnt == split_w_num - 1);
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        split_w_cnt <= 'd0;
    else
        if (split_w_cnt_will_update_now)
        begin
            if (split_w_cnt_is_max_now)
                split_w_cnt <= 'd0;
            else
                split_w_cnt <= split_w_cnt + 'd1;
        end

wire split_h_cnt_will_update_now = split_w_cnt_will_update_now & split_w_cnt_is_max_now;
wire split_h_cnt_is_max_now = (split_h_cnt == (split_h_num - 1));
always @(posedge clk or negedge rst_n)
begin
    if (~rst_n)
        split_h_cnt <= 0;
    else
        if (split_h_cnt_will_update_now)
        begin
            if (split_h_cnt_is_max_now)
                split_h_cnt <= 0;
            else
                split_h_cnt <= split_h_cnt + 1;
        end
end



reg pingpong_wr_sel;
assign pool_2D_in_rdy = pingpong_wr_sel ? wr_dat_rdy1 : wr_dat_rdy0;
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        pingpong_wr_sel <= 1'd0;
    else
        if (split_w_cnt_will_update_now)
            pingpong_wr_sel <= ~pingpong_wr_sel;

always @(posedge clk or negedge rst_n)
    if (~rst_n)
        wr_dat_vld0 <= 'd0;
    else
        if (pool_2D_in_vld & pool_2D_in_rdy & wr_dat_rdy0 & (~pingpong_wr_sel))
            wr_dat_vld0 <= 1;
        else
            wr_dat_vld0 <= 0;

always @(posedge clk or negedge rst_n)
    if (~rst_n)
        wr_addr_max0 <= 'd0;
    else
        if (pool_2D_in_vld & pool_2D_in_rdy & wr_dat_rdy0 & (~pingpong_wr_sel))
            wr_addr_max0 <= out_width_now * in_height_now;

always @(posedge clk or negedge rst_n)
    if (~rst_n)
        wr_dat_vld1 <= 'd0;
    else
        if (pool_2D_in_vld & pool_2D_in_rdy & wr_dat_rdy1 & pingpong_wr_sel)
            wr_dat_vld1 <= 1;
        else
            wr_dat_vld1 <= 0;

always @(posedge clk or negedge rst_n)
    if (~rst_n)
        wr_addr_max1 <= 'd0;
    else
        if (pool_2D_in_vld & pool_2D_in_rdy & wr_dat_rdy1 & pingpong_wr_sel)
            wr_addr_max1 <= out_width_now * in_height_now;

always @(posedge clk or negedge rst_n)
    if (~rst_n)
        wr_addr <= 'd0;
    else
        if (pool_2D_in_vld & pool_2D_in_rdy)
            wr_addr <= out_w_per_split_cnt + h_ky_cnt * out_width_now;

always @(posedge clk or negedge rst_n)
    if (~rst_n)
        wr_dat <= 'd0;
    else
        if (pool_2D_in_vld & pool_2D_in_rdy)
            wr_dat <= pool_2D_in_pd;


endmodule
