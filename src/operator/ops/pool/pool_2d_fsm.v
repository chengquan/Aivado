`include "POOL_defines.vh"

//=================================================================
// pool_2d_fsm —— 2D 读地址发生器:把 2D ping-pong 缓冲里一个宽度 tile 的 1D 结果【按列】读出来
//                 (每个输出列把这个 tile 的各行依次读一遍),交给 pool_2d_calculation 归约。只出读地址和读使能。
//
//   谁例化它:pool_2d_top(实例 u_2d_fsm)。本模块不例化别的模块。
//
//   顺序(由内到外;每次读推进最内层):
//     h_ky_cnt             tile 内第几行(0..in_height_now−1),也就是纵向窗口内的位置
//     out_w_per_split_cnt  tile 内第几个输出列
//     split_w_cnt / split_h_cnt  宽度 / 高度 tile        ch_cnt  通道组
//   start 置起 pool_2D_fsm_working,全部数完(done)后清零。
//
//   读地址:rd_addr = out_w_per_split_cnt + h_ky_cnt·out_width_now(与 pool_2d_dat2buf 的写地址是同一种排法)。
//   rd_addr_max:这个 tile 总共要读多少次(不是最大地址)= 当前高度 tile 的 height_in × out_width_now,
//     在这里用乘法现算;CSR 40–42 的 *_2D_rd_addr_max 没有接到这里。
//   pingpong_rd_sel:0 读缓冲 0,1 读缓冲 1;每读完一个宽度 tile 翻转一次。
//   纵向窗口 = 整个高度 tile 的 in_height_now 行。本模块里没有 Ky / Sy:纵向的窗口和步进完全由软件怎么切高度 tile 决定。
//
//   握手:buf_rd_dat_vld0/1 = working & pool_2D_dat_in_rdy & 被选中的缓冲的 rdy(= 该缓冲处于读模式)。
//         pool_2D_dat_in_rdy 是 pool_2d_calculation 输入 FIFO 的「不满」。数据在读握手的下一拍从缓冲出来。
//=================================================================
module pool_2d_fsm
#(
    parameter LOG2_TOUT = `POOL_log2Tout  // log2(TOUT),定通道组计数的位宽
)
(
    input                                        clk,                     // 时钟
    input                                        rst_n,                   // 复位,低有效
    input                                        start,                   // pool_start 脉冲(宽 1 拍),置起本级的 working

    // from CSR
    input      [`POOL_log2_W-1:0]                  split_w_num,             // 宽度方向 tile 数,CSR reg 12
    input      [`POOL_log2_CH-LOG2_TOUT-1:0]       CH_in_div_Tout,          // ceil(ch_in/Tout)

    input      [`POOL_log2_W-1:0]                  first_width_out,         // 第一个宽度 tile 的输出列数,CSR reg 16
    input      [`POOL_log2_W-1:0]                  middle_width_out,        // 中间宽度 tile 的输出列数,CSR reg 17
    input      [`POOL_log2_W-1:0]                  last_width_out,          // 最后一个宽度 tile 的输出列数,CSR reg 18

    input      [`POOL_log2_H-1:0]                  split_h_num,             // 高度方向 tile 数,CSR reg 31;须等于 h_out
    input      [`POOL_log2_H-1:0]                  first_height_in,         // 第一个高度 tile 的输入行数,CSR reg 32
    input      [`POOL_log2_H-1:0]                  middle_height_in,        // 中间高度 tile 的输入行数,CSR reg 33
    input      [`POOL_log2_H-1:0]                  last_height_in,          // 最后一个高度 tile 的输入行数,CSR reg 34

    // dat to u_2d_buf
    input                                        buf_rd_dat_rdy0,         // = 2D 缓冲 0 处于读模式
    input                                        buf_rd_dat_rdy1,         // = 2D 缓冲 1 处于读模式
    output                                       buf_rd_dat_vld0,         // 读缓冲 0:working & 下游 FIFO 不满 & rdy0 & 选中缓冲 0
    output                                       buf_rd_dat_vld1,         // 读缓冲 1:working & 下游 FIFO 不满 & rdy1 & 选中缓冲 1
    output     [`POOL_log2_2D_DAT_IN_DEP-1:0] rd_addr,                 // out_w_per_split_cnt + h_ky_cnt·out_width_now(按列读)
    output reg [(`POOL_log2_2D_DAT_IN_DEP+`POOL_log2_K):0] rd_addr_max,  // 这个 tile 要读几次 = height_in × out_width_now,现算
    // pool_2d_calculation 输入 FIFO 的 rdy(不满)
    input                                        pool_2D_dat_in_rdy       // = pool_2d_calculation 输入 FIFO 不满
);

wire                  buf_rd_dat_vld;
reg  [`POOL_log2_H-1:0] split_h_cnt;
reg  [`POOL_log2_H-1:0] in_height_now;
always @(*)
begin
    case (split_h_cnt)
                0: in_height_now = first_height_in;
    split_h_num - 1: in_height_now = last_height_in;
          default: in_height_now = middle_height_in;
    endcase
end

reg [`POOL_log2_K-1:0] h_ky_cnt;
// ⚠ 计数器的推进条件用的是两个缓冲 rdy 的「或」,而真正发出的读使能(文件末尾的 buf_rd_dat_vld0/1)只给被选中的缓冲。
//   一旦出现「未选中的缓冲可读、被选中的不可读」,计数器会前进而没有读发生。
//   已证明这种情形不会出现(formal/AivadoFormal/Pool.lean 的 pp_rd_or:读写两侧的不变式成立时,「有一个可读」和
//   「被选中的可读」是一回事),前提是写侧还没有丢过数;仿真里监视器数这种拍,一直是 0(formal/cosim/lean_pool_monitor.v)。
//   (pool_1d_fsm 的同一处用的是 vld0&rdy0 | vld1&rdy1,没有这个差别。)
wire h_ky_cnt_will_update_now = buf_rd_dat_vld & (buf_rd_dat_rdy0 | buf_rd_dat_rdy1);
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

wire out_w_per_split_cnt_will_update_now = h_ky_cnt_will_update_now & h_ky_cnt_is_max_now;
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



wire split_w_cnt_will_update_now = out_w_per_split_cnt_will_update_now & out_w_per_split_cnt_is_max_now;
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

reg  [`POOL_log2_CH-LOG2_TOUT-1:0] ch_cnt;
wire                             ch_cnt_will_update_now = split_h_cnt_will_update_now & split_h_cnt_is_max_now;
wire                             ch_cnt_is_max_now = (ch_cnt == CH_in_div_Tout - 1);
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

reg  pool_2D_fsm_working;
wire done;
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        pool_2D_fsm_working <= 1'b0;
    else
        if (start)
            pool_2D_fsm_working <= 1'b1;
        else
            if (done)
                pool_2D_fsm_working <= 1'b0;

// ⚠ 同 pool_1d_fsm:发读只看下游 FIFO「这一拍不满」,而读出的数据下一拍才进 FIFO;FIFO 只剩 1 个空位、
//   上一拍发的读还在路上时仍会再发一个读,它到达时 FIFO 已满。
//   若下游不留空位,写数据通道连着停 32~48 拍就会在这里丢一个像素,之后输出错、算子等不到 done
//   (formal/cosim/run_pool.sh;模型和定理见 formal/AivadoFormal/Pool.lean 第 5 节)。
//   所以防护放在下游:pool_2d_calculation 给出的 pool_2D_dat_in_rdy 留一个空位,这里只看 rdy 即可。
assign buf_rd_dat_vld = pool_2D_fsm_working & pool_2D_dat_in_rdy;
assign done = ch_cnt_will_update_now & ch_cnt_is_max_now;

always @(*)
begin
    case (split_h_cnt)
                0: rd_addr_max = first_height_in * out_width_now;
    split_h_num - 1: rd_addr_max = last_height_in * out_width_now;
          default: rd_addr_max = middle_height_in * out_width_now;
    endcase
end

assign rd_addr = out_w_per_split_cnt + h_ky_cnt * out_width_now;

reg pingpong_rd_sel;
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        pingpong_rd_sel <= 1'd0;
    else
        if (split_w_cnt_will_update_now)
            pingpong_rd_sel <= ~pingpong_rd_sel;

assign buf_rd_dat_vld0 = (buf_rd_dat_vld & buf_rd_dat_rdy0 & (~pingpong_rd_sel));
assign buf_rd_dat_vld1 = (buf_rd_dat_vld & buf_rd_dat_rdy1 & pingpong_rd_sel);

endmodule
