`include "POOL_defines.vh"

//=================================================================
// pool_1d_top —— 宽度方向的一维池化级,纯连线。
//
//   谁例化它:pool_top(实例 u_1d_top)。
//   它例化谁(实例名与模块名相同):
//     pool_1d_dat2buf      mcif 读数据 → 1D ping-pong 缓冲的写侧(一行输入写满一个缓冲)
//     u_1d_buf : common_buf_pingpong  两个 ping-pong 缓冲(各存一行输入)+ 读出二选一
//     pool_1d_fsm          读地址发生器:按「输出列 × 窗口内的列」把缓冲里的一行读出来
//     pool_1d_calculation  窗口归约(min / max / 求和),每个输出列出一拍
//
//   数据流:mcif2pool_rd_resp_* → convfp_dat2buf →(wr_*)→ buf ←(rd_addr / buf_rd_dat_vld*,来自 fsm)
//           buf →(buf_dat_out,读握手的下一拍)→ calculation → pool_1D_out_*
//   反压:缓冲处于写模式时 convfp_dat2buf 才收 mcif 的读数据;calculation 的输入 FIFO 不满(pool_1D_cal_dat_in_rdy)
//         且缓冲处于读模式时 fsm 才发读。
//
//   接口:mcif2pool_rd_resp_vld / rdy / pd  一拍 = 一个像素 = TOUT 个 INT8;pool_rd_fifo_pop = 收下一拍的脉冲。
//         pool_1D_out_vld / rdy / pd        每通道 `POOL_MAX_DAT_DW+`POOL_log2_K = 12 位有符号:min / max 的结果,或窗口内的和。
//=================================================================
module pool_1d_top
#(
    parameter TOUT      = `POOL_Tout,     // 每拍并行通道数(= 一个像素的字节数),由 pool_top 逐级传下
    parameter LOG2_TOUT = `POOL_log2Tout  // log2(TOUT),定通道组计数的位宽
)
(
    input                                         clk,                    // 时钟
    input                                         rst_n,                  // 复位,低有效
    input                                         start,                  // pool_start 脉冲(宽 1 拍),置起本级的 working
    // from CSR
    input  [1:0]                                  pooling_method,         // 0 min / 1 max / 其它 avg,CSR reg 2
    input  [`POOL_log2_K-1:0]                       Kx,                     // 宽度方向窗口长度(列),CSR reg 19
    input  [`POOL_log2_S-1:0]                       Sx,                     // 宽度方向步长(列),CSR reg 21
    input  [`POOL_log2_P-1:0]                       P_left,                 // 左 padding 列数,CSR reg 26
    input  [`POOL_log2_P-1:0]                       P_right,                // 右 padding 列数,CSR reg 24
    input  [`POOL_log2_W-1:0]                       split_w_num,            // 宽度方向 tile 数,CSR reg 12
    input  [`POOL_log2_W-1:0]                       first_width_in,         // 第一个宽度 tile 的输入列数,CSR reg 13
    input  [`POOL_log2_W-1:0]                       middle_width_in,        // 中间宽度 tile 的输入列数,CSR reg 14
    input  [`POOL_log2_W-1:0]                       last_width_in,          // 最后一个宽度 tile 的输入列数,CSR reg 15
    input  [`POOL_log2_CH-LOG2_TOUT-1:0]            CH_in_div_Tout,         // ceil(ch_in/Tout)

    input  [`POOL_log2_W-1:0]                       first_width_out,        // 第一个宽度 tile 的输出列数,CSR reg 16
    input  [`POOL_log2_W-1:0]                       middle_width_out,       // 中间宽度 tile 的输出列数,CSR reg 17
    input  [`POOL_log2_W-1:0]                       last_width_out,         // 最后一个宽度 tile 的输出列数,CSR reg 18
    // ⚠ 下面 4 个高度量的位宽写的是 `POOL_log2_W(别处是 `POOL_log2_H);两个宏现在取值相同。
    input  [`POOL_log2_W-1:0]                       split_h_num,            // 高度方向 tile 数,CSR reg 31;须等于 h_out
    input  [`POOL_log2_W-1:0]                       first_height_in,        // 第一个高度 tile 的输入行数,CSR reg 32
    input  [`POOL_log2_W-1:0]                       middle_height_in,       // 中间高度 tile 的输入行数,CSR reg 33
    input  [`POOL_log2_W-1:0]                       last_height_in,         // 最后一个高度 tile 的输入行数,CSR reg 34
    input  [`POOL_log2_1D_DAT_IN_DEP:0]        first_1D_rd_addr_max,   // 第一个宽度 tile 每行从 1D 缓冲读几次(次数),CSR reg 37
    input  [`POOL_log2_1D_DAT_IN_DEP:0]        middle_1D_rd_addr_max,  // 中间宽度 tile 每行从 1D 缓冲读几次(次数),CSR reg 38
    input  [`POOL_log2_1D_DAT_IN_DEP:0]        last_1D_rd_addr_max,    // 最后一个宽度 tile 每行从 1D 缓冲读几次(次数),CSR reg 39

    // 读数据(来自 mcif 读口)
    input                                         mcif2pool_rd_resp_vld,  // 读数据有效(mcif 读口 1,RID==1)
    input  [TOUT*`POOL_MAX_DAT_DW-1:0]              mcif2pool_rd_resp_pd,   // 读数据,一拍一个像素(TOUT 个 INT8)
    output                                        mcif2pool_rd_resp_rdy,  // = 两个 1D 缓冲 wr_rdy 的「或」
    output                                        pool_rd_fifo_pop,       // 收下一拍读数据的脉冲(vld & rdy),还 mcif 一个 credit

    // dat to core_2D
    output                                        pool_1D_out_vld,        // 单拍:窗口最后一个像素被消费的下一拍为 1
    input                                         pool_1D_out_rdy,        // 2D 入口 FIFO 不满;只用来放行本级输入 FIFO 出队
    output [TOUT*(`POOL_MAX_DAT_DW+`POOL_log2_K)-1:0] pool_1D_out_pd          // TOUT 个 12 位有符号(min / max 或窗口和),通道 i 在第 i 段;不出结果时为 0
);


// Wr Port
wire                                   wr_dat_vld0;
wire [`POOL_log2_1D_DAT_IN_DEP:0]   wr_addr_max0;
wire                                   wr_dat_vld1;
wire [`POOL_log2_1D_DAT_IN_DEP:0]   wr_addr_max1;
wire [`POOL_log2_1D_DAT_IN_DEP-1:0] wr_addr;
wire [TOUT*`POOL_MAX_DAT_DW-1:0]         wr_dat;
wire                                   wr_dat_rdy0;
wire                                   wr_dat_rdy1;

// Rd Port
wire                                     buf_rd_dat_vld0;
wire                                     buf_rd_dat_vld1;
wire [`POOL_log2_1D_DAT_IN_DEP-1:0]   rd_addr;
wire [(`POOL_log2_1D_DAT_IN_DEP+2):0] rd_addr_max;

wire buf_rd_dat_rdy0;
wire buf_rd_dat_rdy1;
wire pool_1D_cal_dat_in_rdy;

wire                           buf_dat_out_vld;
wire [TOUT*`POOL_MAX_DAT_DW-1:0] buf_dat_out;

pool_1d_dat2buf #(.TOUT(TOUT)) u_1d_dat2buf
(
    .clk                   (clk),
    .rst_n                 (rst_n),

    // from CSR
    .split_w_num           (split_w_num),
    .first_width_in        (first_width_in),
    .middle_width_in       (middle_width_in),
    .last_width_in         (last_width_in),

    .split_h_num           (split_h_num),
    .first_height_in       (first_height_in),
    .middle_height_in      (middle_height_in),
    .last_height_in        (last_height_in),

    // 读数据(来自 mcif 读口)
    .mcif2pool_rd_resp_vld (mcif2pool_rd_resp_vld),
    .mcif2pool_rd_resp_pd  (mcif2pool_rd_resp_pd),
    .mcif2pool_rd_resp_rdy (mcif2pool_rd_resp_rdy),
    .pool_rd_fifo_pop      (pool_rd_fifo_pop),

    // dat to buf
    .wr_dat_rdy0           (wr_dat_rdy0),
    .wr_dat_rdy1           (wr_dat_rdy1),
    .wr_dat_vld0           (wr_dat_vld0),
    .wr_addr_max0          (wr_addr_max0),
    .wr_dat_vld1           (wr_dat_vld1),
    .wr_addr_max1          (wr_addr_max1),
    .wr_addr               (wr_addr),
    .wr_dat                (wr_dat)

);



common_buf_pingpong #
(
    .DAT_WIDTH      (TOUT * `POOL_MAX_DAT_DW),
    .MEM_DEPTH      (`POOL_1D_DAT_IN_DEP),
    .log2_MEM_DEPTH (`POOL_log2_1D_DAT_IN_DEP),
    .RCNT_W         (`POOL_log2_1D_DAT_IN_DEP + 3)
) u_1d_buf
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

pool_1d_fsm #(.LOG2_TOUT(LOG2_TOUT)) u_1d_fsm
(
    .clk                   (clk),
    .rst_n                 (rst_n),
    .start                 (start),

    // from CSR
    .Kx                    (Kx),
    .Sx                    (Sx),
    .P_left                (P_left),
    .P_right               (P_right),
    .split_w_num           (split_w_num),
    .CH_in_div_Tout        (CH_in_div_Tout),  // ceil(ch_in/Tout)

    .first_width_out       (first_width_out),
    .middle_width_out      (middle_width_out),
    .last_width_out        (last_width_out),
    .first_1D_rd_addr_max  (first_1D_rd_addr_max),
    .middle_1D_rd_addr_max (middle_1D_rd_addr_max),
    .last_1D_rd_addr_max   (last_1D_rd_addr_max),

    .split_h_num           (split_h_num),
    .first_height_in       (first_height_in),
    .middle_height_in      (middle_height_in),
    .last_height_in        (last_height_in),

    // dat_addr to buf
    .buf_rd_dat_rdy0       (buf_rd_dat_rdy0),
    .buf_rd_dat_rdy1       (buf_rd_dat_rdy1),
    .buf_rd_dat_vld0       (buf_rd_dat_vld0),
    .buf_rd_dat_vld1       (buf_rd_dat_vld1),
    .rd_addr               (rd_addr),
    .rd_addr_max           (rd_addr_max),
    .pool_1D_dat_in_rdy    (pool_1D_cal_dat_in_rdy)

);

pool_1d_calculation #(.TOUT(TOUT), .LOG2_TOUT(LOG2_TOUT)) u_1d_calculation
(
    .clk                (clk),
    .rst_n              (rst_n),
    .start              (start),

    // from CSR
    .pooling_method     (pooling_method),
    .Kx                 (Kx),
    .P_left             (P_left),
    .P_right            (P_right),
    .split_w_num        (split_w_num),
    .CH_in_div_Tout     (CH_in_div_Tout),  // ceil(ch_in/Tout)

    .first_width_out    (first_width_out),
    .middle_width_out   (middle_width_out),
    .last_width_out     (last_width_out),

    .split_h_num        (split_h_num),
    .first_height_in    (first_height_in),
    .middle_height_in   (middle_height_in),
    .last_height_in     (last_height_in),

    .pool_1D_dat_in_vld (buf_dat_out_vld),
    .pool_1D_dat_in     (buf_dat_out),
    .pool_1D_dat_in_rdy (pool_1D_cal_dat_in_rdy),

    .pool_1D_out_pd     (pool_1D_out_pd),
    .pool_1D_out_vld    (pool_1D_out_vld),
    .pool_1D_out_rdy    (pool_1D_out_rdy)

);



endmodule
