`include "CONV_defines.vh"
//=================================================================
// conv_buf_pace —— 取数侧的两个闸门:dat_ch_go(放行激活读)、wt_ch_go(放行权重读)。
//   被 conv_buf 例化;两个 go 分别进 conv_buf_dat_ack / conv_buf_wt_ack,与到它们各自的 rdy 里。
//
//   1) 权重先行计数 wt_group_ahead_cnt(0..2):已经请求、还没被激活侧用掉的权重套数
//      (一套 = 一个 tap 的那一组权重行)。权重读完一套(rd_wt_last_comb)加 1,
//      激活侧扫完一条像素条的一个 tap(rd_stripe_pix_loop_end_comb)减 1。
//      计数不为 0 才放行激活读;计数小于 2 才放行权重读 —— 权重最多领先两套(上限 2 是写死在 2 位宽里的)。
//   2) 信用 credit_cnt,初值 FSM_CREDIT_NUM(默认 TOUT+1):每放行一个 CHinKyKx_max_now_comb 为 1 的
//      激活读(即会产生一拍输出的那个)减 1,credit_vld(下游输出 FIFO 出队一拍)加 1。
//      信用为 0 时两个 go 都为 0。MAC 到输出 FIFO 之间没有反压,不溢出靠的就是它。
//=================================================================
module conv_buf_pace #
(
    parameter TOUT                = 8,                      // 输出通道并行度,一组 TOUT 个通道(默认档 8,CNN 档 32)
    parameter FSM_CREDIT_NUM      = TOUT + 1,               // 信用初值 = 最多允许几拍输出在途(默认 TOUT+1)
    parameter LOG2_FSM_CREDIT_NUM = $clog2(FSM_CREDIT_NUM)  // clog2(FSM_CREDIT_NUM);信用计数器比它多 1 位
)
(
    input  clk,                          // 时钟
    input  rst_n,                        // 复位,低有效

    // for Backpressure
    input  rd_feature_data_vld,          // 激活读请求握手,与 rdy 同为 1 才算放行了一次
    input  rd_feature_data_rdy,          // 激活读请求握手,与 vld 同为 1 才算放行了一次
    input  CHinKyKx_max_now_comb,        // 当前这一步处在最后一个 tap(这次读会出一拍结果),组合
    input  credit_vld,                   // MAC 输出 FIFO 出队一拍,还一个信用

    input  rd_stripe_pix_loop_end_comb,  // 本条、本 tap 最后一个像素的读请求握手那拍,组合
    input  rd_wt_last_comb,              // 读完一个 tap 整组权重的那次握手,组合

    output dat_ch_go,                    // 1 = 放行激活读:权重已领先且信用不为 0
    output wt_ch_go                      // 1 = 放行权重读:领先不到两套且信用不为 0
);

reg [1:0] wt_group_ahead_cnt;  // the current number of wt_group in Conv.
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        wt_group_ahead_cnt <= 2'd0;
    else
        case ({rd_wt_last_comb, rd_stripe_pix_loop_end_comb})
            2'b01: wt_group_ahead_cnt <= wt_group_ahead_cnt - 2'd1;
            2'b10: wt_group_ahead_cnt <= wt_group_ahead_cnt + 2'd1;
        endcase

reg  [LOG2_FSM_CREDIT_NUM:0] credit_cnt;
wire                         FSM_go = |credit_cnt;  // credit_cnt!=0

assign dat_ch_go = (|wt_group_ahead_cnt) & FSM_go; // wt_group_ahead_cnt=1 or 2, get enough wt, no need to update wt
assign wt_ch_go = ~wt_group_ahead_cnt[1] & FSM_go; // wt_group_ahead_cnt=0 or 1, wt is not enough

wire credit_cnt_decrease = rd_feature_data_vld & rd_feature_data_rdy & CHinKyKx_max_now_comb;
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        credit_cnt <= FSM_CREDIT_NUM;
    else
        case ({credit_cnt_decrease, credit_vld})
        2'b01: begin if (credit_cnt != FSM_CREDIT_NUM) credit_cnt <= credit_cnt + 1; end
        2'b10: credit_cnt <= credit_cnt - 1;
        endcase


endmodule
