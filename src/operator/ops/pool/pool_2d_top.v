`include "POOL_defines.vh"

//=================================================================
// pool_2d_top —— 高度方向的一维池化级(含 avg 缩放与输出截位)。除入口 FIFO 外都是连线。
//
//   谁例化它:pool_top(实例 u_2d_top)。
//   它例化谁:
//     u_hs_fifo_pool_1d_out : common_misc_hs_fifo  1D 结果的入口 FIFO(深 8)
//     pool_2d_dat2buf      1D 结果 → 2D ping-pong 缓冲的写侧(一个宽度 tile 的 height_in 行 × out_width 列写满一个缓冲)
//     u_2d_buf : common_buf_pingpong  两个 ping-pong 缓冲 + 读出二选一
//     pool_2d_fsm          读地址发生器:按列读(每个输出列把这个 tile 的各行读一遍)
//     pool_2d_calculation  窗口归约 + avg 乘 One_div_KxKy + 按 Tin_factor 截位
//
//   数据流:pool_1D_out_* → 入口 FIFO → convfp_dat2buf →(wr_*)→ buf ←(rd_addr / buf_rd_dat_vld*,来自 fsm)
//           buf →(buf_dat_out,读握手的下一拍)→ calculation → pool_2D_out_*
//   接口:pool_1D_out_vld / rdy / pd  每通道 12 位有符号;pool_1D_out_rdy = 入口 FIFO 不满。
//         pool_2D_out_vld / rdy / pd  一拍一个输出像素(TOUT 个 INT8),去 pool_wdma。
//         pool_2D_out_vld 是组合信号,并且依赖 pool_2D_out_rdy(见 pool_2d_calculation.v)。
//=================================================================
module pool_2d_top
#(
    parameter TOUT      = `POOL_Tout,     // 每拍并行通道数(= 一个像素的字节数),由 pool_top 逐级传下
    parameter LOG2_TOUT = `POOL_log2Tout  // log2(TOUT),定通道组计数的位宽
)
(
    input                                         clk,               // 时钟
    input                                         rst_n,             // 复位,低有效
    input                                         start,             // pool_start 脉冲(宽 1 拍),置起本级的 working
    input  [4:0]                                  Tin_factor,        // 输出截位:1=8bit, 2=4bit, 4=2bit, 其它值=1bit

    // from CSR
    input  [`POOL_log2_P-1:0]                       P_up,              // 上 padding 行数,CSR reg 27;这一级只看是否 >0
    input  [`POOL_log2_P-1:0]                       P_down,            // 下 padding 行数,CSR reg 30;这一级只看是否 >0
    input  [`POOL_log2_W-1:0]                       split_w_num,       // 宽度方向 tile 数,CSR reg 12
    input  [`POOL_log2_CH-LOG2_TOUT-1:0]            CH_in_div_Tout,    // ceil(ch_in/Tout)
    input  [1:0]                                  pooling_method,    // 0 min / 1 max / 其它 avg,CSR reg 2
    input  [`POOL_log2_W-1:0]                       first_width_out,   // 第一个宽度 tile 的输出列数,CSR reg 16
    input  [`POOL_log2_W-1:0]                       middle_width_out,  // 中间宽度 tile 的输出列数,CSR reg 17
    input  [`POOL_log2_W-1:0]                       last_width_out,    // 最后一个宽度 tile 的输出列数,CSR reg 18
    input  [`POOL_MAX_DAT_DW:0]                     One_div_KxKy,      // avg 的乘数 ≈ 256/(Kx·Ky),9 位,CSR reg 23
    input  [`POOL_log2_H-1:0]                       split_h_num,       // 高度方向 tile 数,CSR reg 31;须等于 h_out
    input  [`POOL_log2_H-1:0]                       first_height_in,   // 第一个高度 tile 的输入行数,CSR reg 32
    input  [`POOL_log2_H-1:0]                       middle_height_in,  // 中间高度 tile 的输入行数,CSR reg 33
    input  [`POOL_log2_H-1:0]                       last_height_in,    // 最后一个高度 tile 的输入行数,CSR reg 34

    // dat from core_1D
    input                                         pool_1D_out_vld,   // 1D 结果有效,进入口 FIFO
    output                                        pool_1D_out_rdy,   // = 入口 FIFO 不满
    input  [(`POOL_MAX_DAT_DW+`POOL_log2_K)*TOUT-1:0] pool_1D_out_pd,    // TOUT 个 12 位有符号 1D 结果,通道 i 在第 i 段

    // dat to wdma
    output                                        pool_2D_out_vld,   // 组合:输入 FIFO 有数 & pool_2D_out_rdy & 窗口最后一行
    input                                         pool_2D_out_rdy,   // = pool_wdma 的 dat_en & mcif 写口 rdy;为 1 才让输入 FIFO 出队
    output [`POOL_MAX_DAT_DW*TOUT-1:0]              pool_2D_out_pd     // 输出像素,TOUT 个 INT8,通道 i 在 [8i+7:8i];组合给出
);

wire                                        pool_1D_out_vld_fifo;
wire                                        pool_1D_out_rdy_fifo;
wire [(`POOL_MAX_DAT_DW+`POOL_log2_K)*TOUT-1:0] pool_1D_out_fifo;

wire in_fifo_rdy;  // 下面这个 FIFO 自己的 rdy:只用来数握手;给上游的 rdy 由后面的占用计数留一个空位之后给出
common_misc_hs_fifo #
(
    // revised by chengquan
    .DATA_WIDTH      ((`POOL_MAX_DAT_DW + `POOL_log2_K) * TOUT),
    .FIFO_DEPTH      (8),
    .log2_FIFO_DEPTH (3)
)u_hs_fifo_pool_1d_out
(
    .clk          (clk),
    .rst_n        (rst_n),

    .data_in_vld  (pool_1D_out_vld),
    .data_in      (pool_1D_out_pd),
    .data_in_rdy  (in_fifo_rdy),

    .data_out_vld (pool_1D_out_vld_fifo),
    .data_out     (pool_1D_out_fifo),
    .data_out_rdy (pool_1D_out_rdy_fifo)
);


// 2D 入口 FIFO 的占用数;对 1D 计算级的 rdy 留一个空位给「晚一拍才给出」的那个结果
//   (pool_1D_out_vld 不看当拍的 rdy,见 pool_1d_calculation.v 第 5 段的说明)。
reg  [3:0] in_fifo_cnt;
wire       in_fifo_push = pool_1D_out_vld & in_fifo_rdy;
wire       in_fifo_pop = pool_1D_out_vld_fifo & pool_1D_out_rdy_fifo;
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        in_fifo_cnt <= 4'd0;
    else
        in_fifo_cnt <= in_fifo_cnt + {3'd0, in_fifo_push} - {3'd0, in_fifo_pop};
assign pool_1D_out_rdy = (in_fifo_cnt < 4'd7);

// Wr Port
wire                                        wr_dat_vld0;
wire [`POOL_log2_2D_DAT_IN_DEP:0]        wr_addr_max0;
wire                                        wr_dat_vld1;
wire [`POOL_log2_2D_DAT_IN_DEP:0]        wr_addr_max1;
wire [`POOL_log2_2D_DAT_IN_DEP-1:0]      wr_addr;
wire [TOUT*(`POOL_MAX_DAT_DW+`POOL_log2_K)-1:0] wr_dat;
wire                                        wr_dat_rdy0;
wire                                        wr_dat_rdy1;

// Rd Port
wire                                   buf_rd_dat_vld0;
wire                                   buf_rd_dat_vld1;
wire [`POOL_log2_2D_DAT_IN_DEP-1:0] rd_addr;
wire [(`POOL_log2_2D_DAT_IN_DEP+`POOL_log2_K):0] rd_addr_max;
wire                                   buf_rd_dat_rdy0;
wire                                   buf_rd_dat_rdy1;
wire                                   pool_2D_dat_in_rdy;

wire                                        buf_dat_out_vld;
wire [TOUT*(`POOL_MAX_DAT_DW+`POOL_log2_K)-1:0] buf_dat_out;

pool_2d_dat2buf #(.TOUT(TOUT)) u_2d_dat2buf
(
    .clk              (clk),
    .rst_n            (rst_n),

    // from CSR
    .split_w_num      (split_w_num),
    .first_width_out  (first_width_out),
    .middle_width_out (middle_width_out),
    .last_width_out   (last_width_out),

    .split_h_num      (split_h_num),
    .first_height_in  (first_height_in),
    .middle_height_in (middle_height_in),
    .last_height_in   (last_height_in),

    // 1D 结果(来自上面的入口 FIFO)
    .pool_2D_in_vld   (pool_1D_out_vld_fifo),
    .pool_2D_in_rdy   (pool_1D_out_rdy_fifo),
    .pool_2D_in_pd    (pool_1D_out_fifo),

    // dat to buf
    .wr_dat_rdy0      (wr_dat_rdy0),
    .wr_dat_rdy1      (wr_dat_rdy1),
    .wr_dat_vld0      (wr_dat_vld0),
    .wr_addr_max0     (wr_addr_max0),
    .wr_dat_vld1      (wr_dat_vld1),
    .wr_addr_max1     (wr_addr_max1),
    .wr_addr          (wr_addr),
    .wr_dat           (wr_dat)

);


pool_2d_fsm #(.LOG2_TOUT(LOG2_TOUT)) u_2d_fsm
(
    .clk                (clk),
    .rst_n              (rst_n),
    .start              (start),

    // from CSR
    .split_w_num        (split_w_num),
    .CH_in_div_Tout     (CH_in_div_Tout),  // ceil(ch_in/Tout)

    .first_width_out    (first_width_out),
    .middle_width_out   (middle_width_out),
    .last_width_out     (last_width_out),

    .split_h_num        (split_h_num),
    .first_height_in    (first_height_in),
    .middle_height_in   (middle_height_in),
    .last_height_in     (last_height_in),

    // dat_addr to buf
    .buf_rd_dat_rdy0    (buf_rd_dat_rdy0),
    .buf_rd_dat_rdy1    (buf_rd_dat_rdy1),
    .buf_rd_dat_vld0    (buf_rd_dat_vld0),
    .buf_rd_dat_vld1    (buf_rd_dat_vld1),
    .rd_addr            (rd_addr),
    .rd_addr_max        (rd_addr_max),
    .pool_2D_dat_in_rdy (pool_2D_dat_in_rdy)

);

common_buf_pingpong #
(
    .DAT_WIDTH      (TOUT * (`POOL_MAX_DAT_DW + `POOL_log2_K)),
    .MEM_DEPTH      (`POOL_2D_DAT_IN_DEP),
    .log2_MEM_DEPTH (`POOL_log2_2D_DAT_IN_DEP),
    .RCNT_W         (`POOL_log2_2D_DAT_IN_DEP + `POOL_log2_K + 1)
) u_2d_buf
(
    .clk          (clk),
    .rst_n        (rst_n),

    .wr_dat_vld0  (wr_dat_vld0),
    .wr_addr_max0 (wr_addr_max0),
    .wr_dat_vld1  (wr_dat_vld1),
    .wr_addr_max1 (wr_addr_max1),
    .wr_addr      (wr_addr),
    .wr_dat       (wr_dat),
    .wr_dat_rdy0  (wr_dat_rdy0),
    .wr_dat_rdy1  (wr_dat_rdy1),

    .rd_dat_vld0  (buf_rd_dat_vld0),
    .rd_dat_vld1  (buf_rd_dat_vld1),
    .rd_addr      (rd_addr),
    .rd_addr_max  (rd_addr_max),
    .rd_dat_rdy0  (buf_rd_dat_rdy0),
    .rd_dat_rdy1  (buf_rd_dat_rdy1),

    .dat_out_vld  (buf_dat_out_vld),
    .dat_out      (buf_dat_out)

);


pool_2d_calculation #(.TOUT(TOUT)) u_2d_calculation
(
    .clk                (clk),
    .rst_n              (rst_n),
    .Tin_factor         (Tin_factor),

    .pool_2D_dat_in_vld (buf_dat_out_vld),
    .pool_2D_dat_in     (buf_dat_out),
    .pool_2D_dat_in_rdy (pool_2D_dat_in_rdy),

    .pooling_method     (pooling_method),
    .One_div_KxKy       (One_div_KxKy),
    .P_up               (P_up),
    .P_down             (P_down),
    .split_w_num        (split_w_num),

    .first_width_out    (first_width_out),
    .middle_width_out   (middle_width_out),
    .last_width_out     (last_width_out),

    .split_h_num        (split_h_num),
    .first_height_in    (first_height_in),
    .middle_height_in   (middle_height_in),
    .last_height_in     (last_height_in),

    .pool_2D_out_pd     (pool_2D_out_pd),
    .pool_2D_out_vld    (pool_2D_out_vld),
    .pool_2D_out_rdy    (pool_2D_out_rdy)
);


endmodule
