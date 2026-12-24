`include "MATRIX_defines.vh"
//=================================================================
// softmax_s0_fsm —— 给 Softmax 第 0 趟的按行累加器数拍子:行计数 w_cnt、通道组计数 ch_cnt,出三个循环标志。
//   本文件与 softmax_s1_fsm.v 除了模块名之外逐字相同(两趟各例化一份);改一个要同时改另一个。
//   这里没有状态机,名字是沿用的。谁例化它:softmax_s0_top(实例名 u_s0_fsm)。
//   输入:dat_in_vld(每拍一行的数据到达)、w(本段行数)、n_groups(通道组数)。
//   输出(组合,与 dat_in_vld 同拍):
//     row_loop_end          本拍是当前通道组的最后一行(已与 dat_in_vld 相与)
//     CH_acc_max_now           当前是最后一个通道组(电平,不看 dat_in_vld)
//     last_loop_end   最后一个通道组的最后一行(已与 dat_in_vld 相与)
//=================================================================

module softmax_s0_fsm
#(
    parameter TOUT              = 16,              // 一拍的通道数;例化方显式传(默认值不起作用,档位从顶层来)
    parameter LOG2_TOUT         = $clog2(TOUT),       // log2(TOUT),随 TOUT 算出
    parameter log2_Matrix_ch    = `log2_Matrix_ch,    // 通道数字段的位宽,宏 log2_Matrix_ch(16)
    parameter log2_Matrix_pixel = `log2_Matrix_pixel  // 行数 / 像素数字段的位宽,宏 log2_Matrix_pixel(16)
)
(
    input                                 clk,                    // 时钟
    input                                 rst_n,                  // 复位,低有效

    input  [log2_Matrix_pixel-1:0]        w,                      // 本段行数
    input  [log2_Matrix_ch-LOG2_TOUT:0]   n_groups,            // 通道组数

    input                                 dat_in_vld,             // 一拍一行的数据到达
    output                                row_loop_end,        // 本拍是当前通道组的最后一行(已与 dat_in_vld 相与)
    output                                CH_acc_max_now,         // 电平:当前是最后一个通道组
    output                                last_loop_end  // 最后一个通道组的最后一行(已与 dat_in_vld 相与)
);

reg  [log2_Matrix_pixel-1:0] w_cnt;
wire                         w_cnt_will_update_now = dat_in_vld;
wire                         w_cnt_is_max_now = (w_cnt == w - 1);
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        w_cnt <= 0;
    else
        if (w_cnt_will_update_now)
        begin
            if (w_cnt_is_max_now)
                w_cnt <= 0;
            else
                w_cnt <= w_cnt + 1;
        end

reg  [log2_Matrix_ch-LOG2_TOUT:0]   ch_cnt;
wire                                ch_cnt_will_update_now = w_cnt_will_update_now & w_cnt_is_max_now;
wire                                ch_cnt_is_max_now = (ch_cnt == n_groups - 1);
always @(posedge clk or negedge rst_n)
begin
    if (~rst_n)
    begin
        ch_cnt <= 0;
    end
    else
        if (ch_cnt_will_update_now)
        begin
            if (ch_cnt_is_max_now)
            begin
                ch_cnt <= 0;
            end
            else
            begin
                ch_cnt <= ch_cnt + 1;
            end
        end
end

assign row_loop_end = w_cnt_is_max_now & w_cnt_will_update_now;
assign CH_acc_max_now = ch_cnt_is_max_now;
assign last_loop_end = ch_cnt_is_max_now & ch_cnt_will_update_now;

endmodule
