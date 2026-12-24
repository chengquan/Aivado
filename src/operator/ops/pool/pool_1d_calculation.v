`include "POOL_defines.vh"

//=================================================================
// pool_1d_calculation —— 1D 窗口归约:把 pool_1d_fsm 从缓冲里读出来的像素,按窗口归约成每个输出列一拍。
//
//   谁例化它:pool_1d_top(实例 u_1d_calculation)。
//   它例化谁:common_misc_hs_fifo ×1(实例名 u_hs_fifo_pool_1d_out,深 8)。
//             ⚠ 这个实例名有误导:它是本模块的【输入】FIFO(接 u_1d_buf(common_buf_pingpong)的读出);
//               真正的「1D 输出 FIFO」是 pool_2d_top 里的同名实例。
//
//   接口:
//     pool_1D_dat_in / _vld / _rdy  来自 u_1d_buf,一拍一个像素(TOUT 个 INT8)。rdy = 输入 FIFO 不满。
//     pool_1D_out_pd / _vld / _rdy  每个输出列一拍,每通道 `POOL_MAX_DAT_DW+`POOL_log2_K = 12 位有符号。
//       pool_1D_out_rdy 只用来放行输入 FIFO 的出队(FIFO 有数且 rdy=1 时消费一个像素);
//       pool_1D_out_vld 是寄存器打出来的单拍脉冲:窗口最后一个像素被消费的下一拍为 1,同拍 pool_1D_out_pd 有效;
//       其余时间 pool_1D_out_pd 为 0。
//
//   归约(每通道一个累计寄存器 win_acc;win_acc_nxt 是它的组合下一值):
//     窗口第一个像素直接装入;之后 min / max 取较小 / 较大,avg 累加(这里只求和,除法在 pool_2d_calculation)。
//     zero padding:窗口第一个像素、且当前输出列是整幅图最左(P_left>0)或最右(P_right>0)的那一列时,
//       min 取 min(x,0)、max 取 max(x,0),avg 不变 —— 相当于窗口里多了一个值为 0 的 padding 像素。
//   本模块看不到读地址:它把 pool_1d_fsm 的位置计数器原样再数一遍(第 2 节),
//     用来判断当前像素是窗口的第几个、是不是带 padding 的列。两边的计数必须保持一致。
//
//   目录:1. 输入 FIFO  2. 位置计数器(与 pool_1d_fsm 相同的一套)  3. 窗口 / padding 判定  4. 归约  5. 输出寄存器
//=================================================================
module pool_1d_calculation
#(
    parameter TOUT      = `POOL_Tout,     // 每拍并行通道数(= 一个像素的字节数),由 pool_top 逐级传下
    parameter LOG2_TOUT = `POOL_log2Tout  // log2(TOUT),定通道组计数的位宽
)
(
    input                                             clk,                 // 时钟
    input                                             rst_n,               // 复位,低有效
    input                                             start,               // pool_start 脉冲(宽 1 拍),置起本级的 working

    // from CSR
    input      [1:0]                                  pooling_method,      // 0 min / 1 max / 其它 avg,CSR reg 2
    input      [`POOL_log2_K-1:0]                       Kx,                  // 宽度方向窗口长度(列),CSR reg 19
    input      [`POOL_log2_P-1:0]                       P_left,              // 左 padding 列数,CSR reg 26
    input      [`POOL_log2_P-1:0]                       P_right,             // 右 padding 列数,CSR reg 24
    input      [`POOL_log2_W-1:0]                       split_w_num,         // 宽度方向 tile 数,CSR reg 12
    input      [`POOL_log2_CH-LOG2_TOUT-1:0]            CH_in_div_Tout,      // ceil(ch_in/Tout)

    input      [`POOL_log2_W-1:0]                       first_width_out,     // 第一个宽度 tile 的输出列数,CSR reg 16
    input      [`POOL_log2_W-1:0]                       middle_width_out,    // 中间宽度 tile 的输出列数,CSR reg 17
    input      [`POOL_log2_W-1:0]                       last_width_out,      // 最后一个宽度 tile 的输出列数,CSR reg 18

    input      [`POOL_log2_H-1:0]                       split_h_num,         // 高度方向 tile 数,CSR reg 31;须等于 h_out
    input      [`POOL_log2_H-1:0]                       first_height_in,     // 第一个高度 tile 的输入行数,CSR reg 32
    input      [`POOL_log2_H-1:0]                       middle_height_in,    // 中间高度 tile 的输入行数,CSR reg 33
    input      [`POOL_log2_H-1:0]                       last_height_in,      // 最后一个高度 tile 的输入行数,CSR reg 34

    // from u_1d_buf
    input      [TOUT*`POOL_MAX_DAT_DW-1:0]              pool_1D_dat_in,      // 缓冲读出的像素,TOUT 个 INT8,通道 i 在 [8i+7:8i]
    input                                             pool_1D_dat_in_vld,  // = u_1d_buf 的 dat_out_vld,进输入 FIFO
    output                                            pool_1D_dat_in_rdy,  // = 输入 FIFO 不满

    // pool_1D_out
    output reg [TOUT*(`POOL_MAX_DAT_DW+`POOL_log2_K)-1:0] pool_1D_out_pd,      // TOUT 个 12 位有符号(min / max 或窗口和),通道 i 在第 i 段;不出结果时为 0
    output reg                                        pool_1D_out_vld,     // 单拍:窗口最后一个像素被消费的下一拍为 1
    input                                             pool_1D_out_rdy      // 2D 入口 FIFO 不满;只用来放行本级输入 FIFO 出队
);
//=== 1. 输入 FIFO =============================================
wire                           pool_1D_dat_in_vld_fifo;
wire                           pool_1D_dat_in_rdy_fifo = pool_1D_out_rdy;
wire [`POOL_MAX_DAT_DW*TOUT-1:0] pool_1D_dat_in_fifo;

// revised by chengquan
wire in_fifo_rdy;  // 下面这个 FIFO 自己的 rdy:只用来数握手;给上游的 rdy 由后面的占用计数留一个空位之后给出
common_misc_hs_fifo #
(
    .DATA_WIDTH      (`POOL_MAX_DAT_DW * TOUT),
    .FIFO_DEPTH      (8),
    .log2_FIFO_DEPTH (3)
)u_hs_fifo_pool_1d_out
(
    .clk          (clk),
    .rst_n        (rst_n),

    .data_in_vld  (pool_1D_dat_in_vld),
    .data_in      (pool_1D_dat_in),
    .data_in_rdy  (in_fifo_rdy),

    .data_out_vld (pool_1D_dat_in_vld_fifo),
    .data_out     (pool_1D_dat_in_fifo),
    .data_out_rdy (pool_1D_dat_in_rdy_fifo)
);



// 输入 FIFO 的占用数;对读地址发生器的 rdy 留一个空位给「已经发出、下一拍才到」的那一拍
//   (pool_1d_fsm 发读只看这个 rdy;若直接用 FIFO 的「不满」,满之前的最后一个空位会被两拍读抢。Pool.lean 的 rf_fix_safe。)
reg  [3:0] in_fifo_cnt;
wire       in_fifo_push = pool_1D_dat_in_vld & in_fifo_rdy;
wire       in_fifo_pop = pool_1D_dat_in_vld_fifo & pool_1D_dat_in_rdy_fifo;
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        in_fifo_cnt <= 4'd0;
    else
        in_fifo_cnt <= in_fifo_cnt + {3'd0, in_fifo_push} - {3'd0, in_fifo_pop};
assign pool_1D_dat_in_rdy = (in_fifo_cnt < 4'd7);

//=== 2. 位置计数器(与 pool_1d_fsm 相同的一套)================
reg  [`POOL_log2_K-1:0] kx_cnt;
wire [`POOL_log2_K-1:0] Kx_now;
wire                  kx_cnt_will_update_now = pool_1D_dat_in_vld_fifo & pool_1D_dat_in_rdy_fifo;
wire                  kx_cnt_is_max_now = (kx_cnt == Kx_now - 1);
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        kx_cnt <= 'd0;
    else
        if (kx_cnt_will_update_now)
        begin
            if (kx_cnt_is_max_now)
                kx_cnt <= 'd0;
            else
                kx_cnt <= kx_cnt + 'd1;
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


wire out_w_per_split_cnt_will_update_now = kx_cnt_will_update_now & kx_cnt_is_max_now;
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

reg  pool_1D_cal_working;
wire done = ch_cnt_will_update_now & ch_cnt_is_max_now;
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        pool_1D_cal_working <= 1'b0;
    else
        if (start)
            pool_1D_cal_working <= 1'b1;
        else
            if (done)
                pool_1D_cal_working <= 1'b0;

//=== 3. 窗口 / padding 判定 ==================================
// first_split_wout_region / last_split_wout_region = 正处在第一个 / 最后一个宽度 tile;
// first_wout_region / last_wout_region = 当前输出列是整幅图最左 / 最右的那一列。
wire first_split_wout_region;
assign first_split_wout_region = (split_w_cnt == 0) & pool_1D_cal_working;
wire last_split_wout_region;
assign last_split_wout_region = (split_w_cnt == split_w_num - 1) & pool_1D_cal_working;

wire first_wout_region;
assign first_wout_region = (out_w_per_split_cnt == 0) & first_split_wout_region;
wire last_wout_region;
assign last_wout_region = (out_w_per_split_cnt == out_width_now - 1) & last_split_wout_region;

assign Kx_now = first_wout_region ? (Kx - P_left) : ( last_wout_region ? (Kx - P_right) : Kx );

wire left_padding_region = first_wout_region & (P_left > 0);
wire right_padding_region = last_wout_region & (P_right > 0);

//=== 4. 归约 =================================================
// cnt_1D_will_update_now = 窗口最后一个像素被消费(与 out_w_per_split_cnt_will_update_now 是同一个表达式)。
wire cnt_1D_will_update_now = kx_cnt_will_update_now & kx_cnt_is_max_now;

reg signed [(`POOL_MAX_DAT_DW+`POOL_log2_K)-1:0] win_acc [TOUT-1:0];
reg signed [(`POOL_MAX_DAT_DW+`POOL_log2_K)-1:0] win_acc_nxt [TOUT-1:0];

genvar i;
generate
for (i = 0; i < TOUT; i = i + 1)
begin:op_out_block
    always @(*)
    begin
        if (kx_cnt == 0)
            begin
                if (left_padding_region | right_padding_region)
                    case (pooling_method)
                    2'd0: // min
                        win_acc_nxt[i] = $signed(pool_1D_dat_in_fifo[`POOL_MAX_DAT_DW*i+:`POOL_MAX_DAT_DW]) > 0 ? 0 : $signed(pool_1D_dat_in_fifo[`POOL_MAX_DAT_DW*i+:`POOL_MAX_DAT_DW]);
                    2'd1: // max
                        win_acc_nxt[i] = $signed(pool_1D_dat_in_fifo[`POOL_MAX_DAT_DW*i+:`POOL_MAX_DAT_DW]) > 0 ? $signed(pool_1D_dat_in_fifo[`POOL_MAX_DAT_DW*i+:`POOL_MAX_DAT_DW]) : 0;
                    default: // mean
                        win_acc_nxt[i] = $signed(pool_1D_dat_in_fifo[`POOL_MAX_DAT_DW*i+:`POOL_MAX_DAT_DW]);
                    endcase
                else
                    win_acc_nxt[i] = $signed(pool_1D_dat_in_fifo[`POOL_MAX_DAT_DW*i+:`POOL_MAX_DAT_DW]);
            end
        else
        begin
            case (pooling_method)
            2'd0: // min
                win_acc_nxt[i] = ($signed(pool_1D_dat_in_fifo[`POOL_MAX_DAT_DW*i+:`POOL_MAX_DAT_DW]) > $signed(win_acc[i])) ?
                                  $signed(win_acc[i]) : $signed(pool_1D_dat_in_fifo[`POOL_MAX_DAT_DW*i+:`POOL_MAX_DAT_DW]);
            2'd1: // max
                win_acc_nxt[i] = ($signed(pool_1D_dat_in_fifo[`POOL_MAX_DAT_DW*i+:`POOL_MAX_DAT_DW]) > $signed(win_acc[i])) ?
                                  $signed(pool_1D_dat_in_fifo[`POOL_MAX_DAT_DW*i+:`POOL_MAX_DAT_DW]) : $signed(win_acc[i]);
            default: // mean
                win_acc_nxt[i] = $signed(pool_1D_dat_in_fifo[`POOL_MAX_DAT_DW*i+:`POOL_MAX_DAT_DW]) + $signed(win_acc[i]);
            endcase
        end
    end
end
endgenerate

generate
for (i = 0; i < TOUT; i = i + 1)
begin:op_tp_block
    always @(posedge clk or negedge rst_n)
    begin
        if (~rst_n)
        begin
            win_acc[i] <= {(`POOL_MAX_DAT_DW+`POOL_log2_K){1'b0}};
        end
        else
            if (kx_cnt_will_update_now)
            begin
                win_acc[i] <= win_acc_nxt[i];
            end
    end
end
endgenerate

//=== 5. 输出寄存器 ===========================================
// ⚠ pool_1D_out_vld 不看这一拍的 pool_1D_out_rdy:rdy 是上一拍消费窗口最后一个像素时看的。
//   连续两拍都出结果(窗口长度为 1)、而下游 FIFO 只剩 1 个空位时,第二拍会在 FIFO 已满时给出,结果被丢掉
//   (formal/cosim/run_pool.sh 7:窗口宽 1,配写数据通道停顿;模型同 formal/AivadoFormal/Pool.lean 第 5 节)。
//   所以下游 pool_2d_top 的入口 FIFO 对这边的 rdy 留一个空位,FIFO 满的那一拍不会出现;这里本身不看当拍 rdy。
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        pool_1D_out_vld <= 0;
    else
        if (cnt_1D_will_update_now)
            pool_1D_out_vld <= 1;
        else
            pool_1D_out_vld <= 0;

generate
for (i = 0; i < TOUT; i = i + 1)
begin:pool_1D_dat_out_block
    always @(posedge clk or negedge rst_n)
    begin
        if (~rst_n)
            pool_1D_out_pd[(`POOL_MAX_DAT_DW+`POOL_log2_K)*i +: (`POOL_MAX_DAT_DW+`POOL_log2_K)] <= 0;
        else
            if (cnt_1D_will_update_now)
                pool_1D_out_pd[(`POOL_MAX_DAT_DW+(`POOL_log2_K))*i+:(`POOL_MAX_DAT_DW+(`POOL_log2_K))] <= $signed(win_acc_nxt[i]);
            else
                pool_1D_out_pd[(`POOL_MAX_DAT_DW+`POOL_log2_K)*i +: (`POOL_MAX_DAT_DW+`POOL_log2_K)] <= 0;
    end
end
endgenerate

endmodule
