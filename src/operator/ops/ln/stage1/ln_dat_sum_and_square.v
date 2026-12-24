`include "MATRIX_defines.vh"
//=================================================================
// ln_dat_sum_and_square —— stage1 的读数据接收:每收一拍(一个像素的 TOUT 个 FP16 通道)算出 Σx 和 Σx²(都是 FP20)。
//   谁例化它:ln_stage_1(u_dat_sum_and_square)。
//   它例化:common_fp_fp16_tout_acc(u_for_mean)、common_fp_fp16_square_tout_acc(u_for_variance)、common_misc_vld_shift(u_shift_reg)。
//
//   输入:rd_resp_*。rd_resp_rdy = working(start 置位,收完清 0),不反压;rd_fifo_pop 每收一拍给一拍。
//   输出:dat_sum_vld + dat_sum(Σx)、dat_square_sum_vld + dat_square_sum(Σx²),以及三个循环标志:
//         row_loop_end = 本拍是当前通道组的最后一个像素;CH_acc_max_now = 当前是最后一个通道组;
//         last_loop_end = 两者同时成立。
//   延迟:输入拍 → 输出 LOG2_TOUT+2 拍。Σx 是 common_fp_fp16_tout_acc(LOG2_TOUT+1 拍)再寄存 1 拍;
//         Σx² 是 common_fp_fp16_square_tout_acc(它的 TOTAL_DELAY = LOG2_TOUT+2);valid 与标志用 LOG2_TOUT+2 深的移位寄存器。
//   计数:w_cnt(突发内像素)→ ch_cnt(通道组)→ w_burst_cnt(w 方向突发);没有 h 方向。
//   `ifdef LN_PROBE:仿真打印(tb/tb_soc_layernorm/build.sh 可以打开)。
//=================================================================

module ln_dat_sum_and_square
#(
    parameter TOUT               = 16,                     // 一拍的通道数;例化方显式传(默认值不起作用,档位从顶层来)
    parameter LOG2_TOUT          = $clog2(TOUT),              // log2(TOUT),随 TOUT 算出
    parameter AXI_DW             = `MAX_DAT_DW * TOUT * `Tb,  // 一拍 AXI 数据的位宽 = TOUT 个 FP16
    parameter AXI_BURST_LEN      = `AXI_BURST_LEN,            // 一条突发最多几拍,也是一段的最大长度(默认 128)
    parameter MAX_Matrix_FP_DW   = `MAX_Matrix_FP_DW,         // 内部浮点 FP20 的位宽(20)
    parameter log2_AXI_BURST_LEN = `log2_AXI_BURST_LEN,       // 命令包里 len 字段的位宽 = log2(AXI_BURST_LEN)
    parameter log2_Matrix_ch     = `log2_Matrix_ch,           // 通道数字段的位宽,宏 log2_Matrix_ch(16)
    parameter log2_Matrix_pixel  = `log2_Matrix_pixel         // 行数 / 像素数字段的位宽,宏 log2_Matrix_pixel(16)
)
(
    input                                     clk,                    // 时钟
    input                                     rst_n,                  // 复位,低有效

    // from CSR
    input                                     start,                  // 一拍:stage1 开始收数
    input      [log2_Matrix_ch-LOG2_TOUT:0]   n_groups,          // ceil(ch_in/Tout)
    input      [log2_Matrix_pixel-1:0]        seg_m,                   // 本段像素数(≤ AXI_BURST_LEN)

    // rd response from MCIF
    input                                     rd_resp_vld,            // MCIF 读响应(数据):有效
    output                                    rd_resp_rdy,            // = working,收数期间恒 1,不反压
    input      [AXI_DW-1:0]                   rd_resp_pkt,            // 一拍读数据:一个像素的 TOUT 个 FP16
    output                                    rd_fifo_pop,            // 每收下一拍给一拍,归还 MCIF 的读 credit

    // dat2mean
    output reg [MAX_Matrix_FP_DW-1:0]         dat_sum,                // Σx(FP20):这一拍 TOUT 个通道之和
    output                                    dat_sum_vld,            // 比收数晚 LOG2_TOUT+2 拍

    output     [MAX_Matrix_FP_DW-1:0]         dat_square_sum,         // Σx²(FP20),与 dat_sum 同拍
    output                                    dat_square_sum_vld,     // = dat_sum_vld

    output                                    row_loop_end,        // 本拍是当前通道组(本突发内)的最后一个像素,与 dat_sum_vld 同拍
    output                                    CH_acc_max_now,         // 电平:当前是最后一个通道组
    output                                    last_loop_end  // 最后一个通道组的最后一个像素(没有与 vld 相与)

);
wire [log2_AXI_BURST_LEN-1:0] current_burst_len;

reg  [log2_Matrix_pixel-1:0] w_cnt;
wire                         w_cnt_will_update_now = rd_resp_vld & rd_resp_rdy;
wire                         w_cnt_is_max_now = (w_cnt == current_burst_len);
always @(posedge clk or negedge rst_n)
begin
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
end

reg  [log2_Matrix_pixel-1:0] ch_cnt;
wire                         ch_cnt_will_update_now = w_cnt_will_update_now & w_cnt_is_max_now;
wire                         ch_cnt_is_max_now = (ch_cnt == n_groups - 1);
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

reg  [log2_Matrix_pixel-1:0] w_burst_cnt;
wire                         w_burst_cnt_will_update_now = ch_cnt_will_update_now & ch_cnt_is_max_now;
wire                         w_burst_cnt_is_max_now = (w_burst_cnt == ((seg_m - 1) >> log2_AXI_BURST_LEN));
always @(posedge clk or negedge rst_n)
begin
    if (~rst_n)
        w_burst_cnt <= 0;
    else
        if (w_burst_cnt_will_update_now)
        begin
            if (w_burst_cnt_is_max_now)
                w_burst_cnt <= 0;
            else
                w_burst_cnt <= w_burst_cnt + 1;
        end
end

assign current_burst_len = w_burst_cnt_is_max_now ? (seg_m[log2_AXI_BURST_LEN-1:0] - 1) : (AXI_BURST_LEN - 1);


reg  working;
wire done = w_burst_cnt_will_update_now & w_burst_cnt_is_max_now;
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        working <= 1'b0;
    else
        if (start)
            working <= 1'b1;
        else
            if (done)
                working <= 1'b0;
assign rd_resp_rdy = working;
assign rd_fifo_pop = rd_resp_vld & rd_resp_rdy;

//////////////////  dat_sum: common_fp_fp16_tout_acc (LOG2_TOUT+1) clk + 1 clk 寄存  ///////////////////////
common_misc_vld_shift #
(
    .DATA_WIDTH (4),
    .DEPTH      (LOG2_TOUT + 2)
)u_shift_reg
(
    .clk      (clk),
    .rst_n    (rst_n),
    .data_in  ({rd_resp_vld & rd_resp_rdy, w_cnt_will_update_now & w_cnt_is_max_now, ch_cnt_is_max_now, ch_cnt_is_max_now & w_cnt_is_max_now}),
    .data_out ({dat_sum_vld, row_loop_end, CH_acc_max_now, last_loop_end})
);


wire [MAX_Matrix_FP_DW-1:0] tp_dat_sum;
common_fp_fp16_tout_acc #(
    .TOUT (TOUT)
) u_for_mean
(
    .clk    (clk),
    .rst_n  (rst_n),
    .vld_i  (rd_resp_vld & rd_resp_rdy),
    .fp16_i (rd_resp_pkt),
    .fp20_o (tp_dat_sum)
);
always @(posedge clk)
    dat_sum <= tp_dat_sum;

//////////////////  dat_square: common_fp_fp16_square_tout_acc (LOG2_TOUT+2) clk  ///////////////////////

common_fp_fp16_square_tout_acc #(
    .TOUT (TOUT)
) u_for_variance
(
    .clk    (clk),
    .rst_n  (rst_n),
    .vld_i  (rd_resp_vld & rd_resp_rdy),
    .FP16_i (rd_resp_pkt),
    .FP20_o (dat_square_sum)
);

assign dat_square_sum_vld = dat_sum_vld;

`ifdef LN_PROBE
always @(posedge clk) begin
    if (rd_resp_vld & rd_resp_rdy)
        $display("[ln-rd] data=%h", rd_resp_pkt);
    if (dat_sum_vld)
        $display("[ln-sum] dat_sum=%h dat_square_sum=%h", dat_sum, dat_square_sum);
end
`endif

endmodule
