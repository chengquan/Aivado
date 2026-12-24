`include "MATRIX_defines.vh"
//=================================================================
// chpool_dat2buf —— 通道池化的读数据接收:每收一拍(一个 token 的 TOUT 个 FP16 通道)求和成一个 FP20。
//   名字里的 buf 是沿用下来的,这里没有缓存。
//   谁例化它:chpool_top(实例名 u_dat2buf)。它例化:common_fp_fp16_tout_acc(u_fp16_tout_acc)、common_misc_vld_shift(u_addr_shift)。
//
//   输入:rd_resp_*(来自 MCIF)。rd_resp_rdy = working(start 置位,收满 n_groups × seg_m 拍后清 0),从不反压;
//         rd_fifo_pop:每收下一拍给一拍,归还 MCIF 的读 credit。
//   输出:Tout_sum_vld / Tout_sum_dat(这一拍 TOUT 路之和,FP20)/ Tout_sum_addr(段内 token 号 0…seg_m-1),以及三个循环标志:
//         grp_loop_end          本拍是当前通道组的最后一个 token
//         last_grp_now           当前是最后一个通道组
//         last_loop_end   两者同时成立(整段的最后一拍)
//   延迟:输入拍 → 输出 LOG2_TOUT+1 拍(common_fp_fp16_tout_acc 的 TOTAL_DELAY); token 号与三个标志用同样深度的移位寄存器对齐。
//=================================================================

module chpool_dat2buf
#(
    parameter TOUT             = 16,                     // 一拍的通道数;例化方显式传(默认值不起作用,档位从顶层来)
    parameter LOG2_TOUT        = $clog2(TOUT),              // log2(TOUT),随 TOUT 算出
    parameter AXI_DW           = `MAX_DAT_DW * TOUT * `Tb,  // 一拍 AXI 数据的位宽 = TOUT 个 FP16
    parameter MAX_Matrix_FP_DW = `MAX_Matrix_FP_DW,         // 内部浮点 FP20 的位宽(20)
    parameter log2_CH          = `log2_CH,                  // 通道数字段的位宽,宏 log2_CH(16)
    parameter log2_W           = `log2_W                    // token 数 seg_m 字段的位宽,宏 log2_W(16)
)
(
    input                         clk,            // 时钟
    input                         rst_n,          // 复位,低有效
    input                         start,          // 一拍:本段开始收数

    // from CSR
    input  [log2_W-1:0]           seg_m,          // 本段 token 数,每个通道组 seg_m 拍
    input  [log2_CH-LOG2_TOUT:0]  n_groups,       // 通道组数 ⌈n/16⌉(13 位:n ≤ 65535 时最多 4096 组)

    // rd response from MCIF
    input                         rd_resp_vld,    // MCIF 读响应(数据):有效
    input  [AXI_DW-1:0]           rd_resp_pkt,    // 一拍读数据:一个 token 的 TOUT 个 FP16 通道
    output                        rd_resp_rdy,    // = working,收数期间恒 1,不反压
    output                        rd_fifo_pop,    // 每收下一拍给一拍,归还 MCIF 的读 credit

    // dat to cal
    output                        Tout_sum_vld,   // 比收数晚 LOG2_TOUT+1 拍
    output [LOG2_TOUT-1:0]        Tout_sum_addr,  // 段内 token 号 0…seg_m-1
    output [MAX_Matrix_FP_DW-1:0] Tout_sum_dat,   // 这一拍 TOUT 路之和(FP20)

    output                        grp_loop_end,   // 本拍是当前通道组的最后一个 token,与 Tout_sum_vld 同拍
    output                        last_grp_now,   // 电平:当前是最后一个通道组
    output                        last_loop_end   // 最后一个通道组的最后一个 token (没有与 vld 相与)
);

wire [log2_W-1:0]    seg_m_minus1 = seg_m - 1;
reg  [LOG2_TOUT-1:0] len_cnt;
wire                 len_cnt_will_update_now = rd_resp_vld & rd_resp_rdy;
wire                 len_cnt_is_max_now = (len_cnt == seg_m_minus1);
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        len_cnt <= 0;
    else
        if (len_cnt_will_update_now)
        begin
            if (len_cnt_is_max_now)
                len_cnt <= 0;
            else
                len_cnt <= len_cnt + 1;
        end


reg  [log2_CH-1:0] grp_cnt;
wire               grp_cnt_will_update_now;
wire               grp_cnt_is_max_now;
assign grp_cnt_will_update_now = len_cnt_will_update_now & len_cnt_is_max_now;
assign grp_cnt_is_max_now = (grp_cnt == n_groups - 1);
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        grp_cnt <= 0;
    else
        if (grp_cnt_will_update_now)
        begin
            if (grp_cnt_is_max_now)
                grp_cnt <= 0;
            else
                grp_cnt <= grp_cnt + 1;
        end

reg  working;
wire done = grp_cnt_will_update_now & grp_cnt_is_max_now;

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

////////////////////////////////////////////////////////////////
wire                        acc_dat_in_vld = rd_resp_vld & rd_resp_rdy;
wire [AXI_DW-1:0]           acc_dat_in = rd_resp_pkt;
wire [MAX_Matrix_FP_DW-1:0] acc_dat_out;
wire                        acc_dat_out_vld;

common_fp_fp16_tout_acc #(
    .TOUT (TOUT)
) u_fp16_tout_acc
(
    .clk    (clk),
    .rst_n  (rst_n),
    .vld_i  (acc_dat_in_vld),
    .fp16_i (acc_dat_in),
    .fp20_o (acc_dat_out),
    .vld_o  (acc_dat_out_vld)
);

wire [LOG2_TOUT-1:0] tp_addr = len_cnt;
wire                 tp_grp_loop_end = len_cnt_will_update_now & len_cnt_is_max_now;
wire                 tp_last_grp_now = grp_cnt_is_max_now;
wire                 tp_last_loop_end = grp_cnt_is_max_now & len_cnt_is_max_now;


common_misc_vld_shift #
(
   .DATA_WIDTH (LOG2_TOUT + 3),
   .DEPTH      (LOG2_TOUT + 1)
)u_addr_shift
(
   .clk      (clk),
   .rst_n    (rst_n),
   .data_in  ({tp_addr        , tp_grp_loop_end, tp_last_grp_now, tp_last_loop_end}),
   .data_out ({Tout_sum_addr,   grp_loop_end,   last_grp_now,   last_loop_end})
);

assign Tout_sum_dat = acc_dat_out;
assign Tout_sum_vld = acc_dat_out_vld;

endmodule
