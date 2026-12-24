`include "ELEM_defines.vh"
//-----------------------------------------------------------------
// filter_s1_top.v —— Filter 阶段 1:对一片输入做 FP16 的 1D 卷积,结果写回 DDR,同时送出每个输出点的平方。
//   本文件只有连线和一个 working 标志。由 filter_ctrl_top 例化(实例 u_s1_top)。
//
//   一次 start 的流程(括号里是实例名 = 模块名):
//     1) u_s1_rdma(common_dma_rd)读 Dat_In_Num_div_Tout 拍输入。
//     2) filter_s1_buf     把这些拍装进行缓冲(每项一个 FP16 样本),按 slice_pos 做首 / 末片的边沿填充和对齐,
//                          完成后给 linebuf_load_done。
//     3) filter_s1_dat_fsm linebuf_load_done 同时启动这两个 fsm,两者逐拍同步:每拍读一个权重组 ——
//        filter_s1_wt_fsm  dat_fsm 从行缓冲读 21 个样本的窗口,wt_fsm 从 filter_s0_top 的 u_wt_buf 读 21 个权重。
//                          一个输出点的 wt_group_num 组读完,dat_fsm 让行缓冲左移 1 个样本(line_shift_en)。
//     4) filter_s1_cal     21 对 FP16 的点积(MAC)→ 把 wt_group_num 组累加成一个输出点 → 转 FP16,
//                          每 TOUT 个输出点拼成一拍;另外给出该点的 FP20 平方(square_dat_out / square_out_vld)。
//     5) common_misc_hs_fifo u_fifo_in   深 CONV1D_credit_cnt(2)→ u_s1_wdma(common_dma_wr)写 Dat_Out_Num_div_Tout 拍;
//                          最后一个突发写完后一拍给 done。
//
//   反压:cal 和 u_fifo_in 之间没有 rdy(u_fifo_in 的 data_in_rdy 没接)。靠两个 fsm 里的 credit:start 时装
//         CONV1D_credit_cnt × wt_group_num × TOUT(= 2 拍输出要读的组数),每读一组减 1,wdma 从 u_fifo_in 取走一拍
//         (credit_vld)加 wt_group_num × TOUT。所以在路上的输出最多 2 拍 = u_fifo_in 的深度。
//
// ⚠ 端口 wt_num(上层接 0)传给了两个 fsm,但它们都不读。
// ⚠ filter_s1_dat_fsm 与 filter_s1_wt_fsm 的 working / credit / 计数器必须逐行相同,否则数据和权重错位。
//-----------------------------------------------------------------

module filter_s1_top
#(
    parameter TOUT      = 16,                     // 每拍 AXI 数据里的 FP16 个数(2 的幂;transformer bit 为 16)
    parameter LOG2_TOUT = $clog2(TOUT),              // log2(TOUT);除以 TOUT 都写成右移它
    parameter AXI_DW    = `MAX_DAT_DW * TOUT * `Tb,  // 一拍 AXI 数据的位宽 = TOUT 个 FP16
    // Filter weight-BRAM address-width knob (threaded from elem_group / filter_shell).
    // S1 only indexes the WT BRAM, so only the LOG2DEPTH is needed here.
    // Default == global macro (zero regression).
    parameter ELEM_FILTER_WT_LOG2DEPTH = `log2_CONV1D_WT_DEPTH,      // u_wt_buf 地址位宽 = rd_wt_addr 的宽
    parameter CONV1D_BRAM_WT_WIDTH     = `CONV1D_BRAM_WT_WIDTH,      // 一组权重的位宽 = 21 个 FP16 = 336 位
    parameter CONV1D_Tin               = `CONV1D_Tin,                // 每个权重组的 tap 数(21)
    parameter CONV1D_credit_cnt        = `CONV1D_credit_cnt,         // u_fifo_in 深度 = 在路上的输出拍数上限(2)
    parameter MAX_DAT_DW               = `MAX_DAT_DW,                // 一个数据元素的位宽(FP16 = 16)
    parameter MAX_FP_DW                = `MAX_FP_DW,                 // Filter 内部 FP20 的位宽(20)
    parameter Tb                       = `Tb,                        // 恒 1(宏 `Tb),只出现在位宽式子里
    parameter log2_AXI_BURST_LEN       = `log2_AXI_BURST_LEN,        // 突发长度的 log2,也是包里「拍数-1」字段的位宽
    parameter log2_CONV1D_LINE_BUF_LEN = `log2_CONV1D_LINE_BUF_LEN,  // rd_dat_addr 的位宽
    parameter log2_CONV1D_MAX_WT_NUM   = `log2_CONV1D_MAX_WT_NUM,    // 8;wt_num / wt_group_num / Px 的位宽
    parameter log2_CONV1D_credit_cnt   = `log2_CONV1D_credit_cnt     // u_fifo_in 的地址位宽
)
(
    input                                           clk,                    // 时钟
    input                                           rst_n,                  // 复位,低有效

    input                                           start,                  // 1 拍脉冲(CTRL.subfunc = 1 起跑),同时启动 rdma / buf / wdma
    output reg                                      working,                // start 置 1、done 清 0;filter_ctrl_top 用它选通 MCIF
    output                                          done,                   // 最后一个突发的 wr_rsp_complete 打一拍

    input      [1:0]                                slice_pos,              // 片的位置:1 首片 / 2 末片 / 0、3 中间片
    input      [LOG2_TOUT-1:0]                      input_vld_start_index,  // CSR valid_start:装完后行缓冲再左移几个样本

    input      [32-1:0]                             dat_in_base_addr,       // 本片输入的字节基址(CSR in_base)
    input      [32-1:0]                             Dat_In_Num,             // 本片输入样本数(CSR in_len),末片右填充用
    input      [32-1:0]                             Dat_In_Num_div_Tout,    // 本片读几拍 = ceil(Dat_In_Num / TOUT)
    input      [32-1:0]                             dat_out_base_addr,      // 本片输出的字节基址(CSR out_base)
    input      [32-1:0]                             Dat_Out_Num,            // 本片输出点数(CSR out_len)
    input      [32-1:0]                             Dat_Out_Num_div_Tout,   // 本片写几拍 = ceil(Dat_Out_Num / TOUT)
    input      [log2_CONV1D_MAX_WT_NUM-1:0]         wt_num,                 // 上层接 0(CSR v2 删了 Kx);两个 fsm 都不读
    input      [log2_CONV1D_MAX_WT_NUM-1:0]         wt_group_num,           // 每个输出点的权重组数(CSR tap_groups),tap 数 = 21 × 它
    input      [log2_CONV1D_MAX_WT_NUM-1:0]         Px,                     // CSR pad_left:首片左边沿填充量(与 input_vld_start_index 相加)

    // rd CMD to MCIF
    output                                          rd_req_vld,             // = u_s1_rdma 的 busy
    input                                           rd_req_rdy,             // MCIF 读请求:就绪
    output     [log2_AXI_BURST_LEN+32+32-1:0]       rd_req_pkt,             // {拍数-1, dat_in_base_addr, 突发号 × 满突发字节数}

    // rd response from MCIF
    input                                           rd_resp_vld,            // MCIF 读响应(数据):有效
    output                                          rd_resp_rdy,            // = filter_s1_buf 的 linebuf_load_working,不反压
    input      [AXI_DW-1:0]                         rd_resp_pkt,            // 一拍 = TOUT 个 FP16 样本
    output                                          rd_fifo_pop,            // 读响应握手那拍为 1,MCIF 据此归还 1 个读 credit

    output                                          rd_wt_en,               // wt_fsm 读 u_wt_buf 的使能,每拍读一组
    output     [ELEM_FILTER_WT_LOG2DEPTH-1:0]       rd_wt_addr,             // 第几个权重组(Tin_cnt 截位)
    input      [CONV1D_BRAM_WT_WIDTH-1:0]           rd_wt_in,               // u_wt_buf 读出的一组 21 个 FP16 权重,rd_wt_en 后 1 拍
    input                                           wt_in_vld,              // = rd_wt_en 打一拍

    output     [MAX_FP_DW-1:0]                      square_dat_out,         // 每个输出点的 FP20 平方,送平方累加
    output                                          square_out_vld,         // 每个输出点一拍,比 filter_s1_cal 的 acc_out_vld 晚 1 拍

    output                                          wr_req_vld,             // = u_s1_wdma 的写口
    input                                           wr_req_rdy,             // MCIF 写请求(命令 / 数据):就绪
    output     [2+log2_AXI_BURST_LEN+32+AXI_DW-1:0] wr_req_pkt,             // 最高位 1 = 命令 {1, 0…, 基址, nonposted, 拍数-1, 偏移},0 = 数据 {0…, 一拍数据}
    input                                           wr_rsp_complete         // nonposted 突发最后一拍 W 握手的单拍脉冲(不是 B 响应)
);

always @(posedge clk or negedge rst_n)
    if (~rst_n)
        working <= 1'b0;
    else
        if (start)
            working <= 1'b1;
        else
            if (done)
                working <= 1'b0;

// 读命令:公共读 DMA,一层(突发层):Dat_In_Num_div_Tout 拍切成 AXI_BURST_LEN 拍的突发,连续读 dat_in_base_addr 起。
common_dma_rd #(
    .LEN_W     (log2_AXI_BURST_LEN),
    .PIX_BYTES (MAX_DAT_DW * TOUT * Tb / 8),
    .NLVL      (1),
    .BLVL      (0),
    .CW        (16)
) u_s1_rdma (
    .clk        (clk),
    .rst_n      (rst_n),
    .start      (start),
    .busy       (),
    .base       (dat_in_base_addr),
    .lvl_n      (Dat_In_Num_div_Tout[15:0]),
    .lvl_stride (32'd0),
    .len_fix    ({log2_AXI_BURST_LEN{1'b0}}),
    .rd_req_vld (rd_req_vld),
    .rd_req_rdy (rd_req_rdy),
    .rd_req_pkt (rd_req_pkt),
    .done       ()
);
wire linebuf_load_start = start;
// linebuf_load_working、output_index、dat_fsm_working、dat_fsm_done:下面四根线都没有读者(output_index 从 dat_fsm 接到
// buf 一个没人读的输入口)。留着是因为删掉会让综合映射结果变化(行为不变,但拿不到「网表相同」的证明),
// 原因写在 filter_s1_buf.v / filter_s1_dat_fsm.v 的文件头。
wire linebuf_load_working;
wire linebuf_load_done;

wire [32-1:0]                       output_index;
wire                                rd_dat_en;
wire [log2_CONV1D_LINE_BUF_LEN-1:0] rd_dat_addr;
wire                                line_shift_en;
wire                                rd_dat_out_vld;
wire [CONV1D_Tin*MAX_DAT_DW-1:0]    rd_dat_out;
filter_s1_buf #(
    .TOUT                     (TOUT),
    .CONV1D_Tin               (CONV1D_Tin),
    .MAX_DAT_DW               (MAX_DAT_DW),
    .log2_AXI_BURST_LEN       (log2_AXI_BURST_LEN),
    .log2_CONV1D_LINE_BUF_LEN (log2_CONV1D_LINE_BUF_LEN),
    .log2_CONV1D_MAX_WT_NUM   (log2_CONV1D_MAX_WT_NUM)
) u_s1_buf
(
    .clk                   (clk),
    .rst_n                 (rst_n),

    .start                 (linebuf_load_start),
    .linebuf_load_working  (linebuf_load_working),
    .linebuf_load_done     (linebuf_load_done),

    .slice_pos             (slice_pos),
    .Px                    (Px),
    .Dat_In_Num            (Dat_In_Num),
    .Dat_In_Num_div_Tout   (Dat_In_Num_div_Tout),
    .input_vld_start_index (input_vld_start_index),

    .rd_resp_vld           (rd_resp_vld),
    .rd_resp_rdy           (rd_resp_rdy),
    .rd_resp_pkt           (rd_resp_pkt),
    .rd_fifo_pop           (rd_fifo_pop),

    .output_index          (output_index),
    .rd_dat_en             (rd_dat_en),
    .rd_dat_addr           (rd_dat_addr),
    .fsm_shift_en          (line_shift_en),

    .dat_out_vld           (rd_dat_out_vld),
    .dat_out               (rd_dat_out)
);

wire credit_vld;
wire dat_fsm_start = linebuf_load_done;
wire dat_fsm_working;
wire dat_fsm_done;
filter_s1_dat_fsm #(
    .TOUT                     (TOUT),
    .CONV1D_credit_cnt        (CONV1D_credit_cnt),
    .log2_CONV1D_LINE_BUF_LEN (log2_CONV1D_LINE_BUF_LEN),
    .log2_CONV1D_MAX_WT_NUM   (log2_CONV1D_MAX_WT_NUM),
    .log2_CONV1D_credit_cnt   (log2_CONV1D_credit_cnt)
) u_s1_dat_fsm
(
    .clk           (clk),
    .rst_n         (rst_n),

    .start         (dat_fsm_start),
    .working       (dat_fsm_working),
    .done          (dat_fsm_done),

    .slice_pos     (slice_pos),
    .Px            (Px),
    .Dat_Out_Num   (Dat_Out_Num),
    .wt_num        (wt_num),
    .wt_group_num  (wt_group_num),

    .credit_vld    (credit_vld),
    .output_index  (output_index),
    .rd_dat_en     (rd_dat_en),
    .rd_dat_addr   (rd_dat_addr),
    .line_shift_en (line_shift_en)
);

wire wt_fsm_start = linebuf_load_done;
filter_s1_wt_fsm #(
    .TOUT (TOUT),
    .ELEM_FILTER_WT_LOG2DEPTH(ELEM_FILTER_WT_LOG2DEPTH), .CONV1D_credit_cnt(CONV1D_credit_cnt), .log2_CONV1D_MAX_WT_NUM(log2_CONV1D_MAX_WT_NUM), .log2_CONV1D_credit_cnt(log2_CONV1D_credit_cnt)) u_s1_wt_fsm
(
    .clk          (clk),
    .rst_n        (rst_n),

    .start        (wt_fsm_start),

    .Dat_Out_Num  (Dat_Out_Num),
    .wt_num       (wt_num),
    .wt_group_num (wt_group_num),

    .credit_vld   (credit_vld),
    .rd_wt_en     (rd_wt_en),
    .rd_wt_addr   (rd_wt_addr)
);

wire                       cal_dat_out_vld;
wire [MAX_DAT_DW*TOUT-1:0] cal_dat_out;
filter_s1_cal #(
    .TOUT                   (TOUT),
    .CONV1D_Tin             (CONV1D_Tin),
    .MAX_DAT_DW             (MAX_DAT_DW),
    .MAX_FP_DW              (MAX_FP_DW),
    .log2_CONV1D_MAX_WT_NUM (log2_CONV1D_MAX_WT_NUM)
) u_s1_cal
(
    .clk             (clk),
    .rst_n           (rst_n),
    .wt_group_num    (wt_group_num),
    .start           (start),
    .Dat_Out_Num     (Dat_Out_Num),

    .wt_in_vld       (wt_in_vld),
    .rd_wt_in        (rd_wt_in),
    .dat_in_vld      (rd_dat_out_vld),
    .rd_dat_in       (rd_dat_out),

    .square_dat_out  (square_dat_out),
    .square_out_vld  (square_out_vld),

    .cal_dat_out_vld (cal_dat_out_vld),
    .cal_dat_out     (cal_dat_out)
);

wire                          dat2wdma_vld;
wire [MAX_DAT_DW*TOUT*Tb-1:0] dat2wdma;
wire                          dat2wdma_rdy;
assign credit_vld = dat2wdma_vld & dat2wdma_rdy;

common_misc_hs_fifo #
(
    .DATA_WIDTH      (AXI_DW),
    .FIFO_DEPTH      (CONV1D_credit_cnt),
    .log2_FIFO_DEPTH (log2_CONV1D_credit_cnt)
)u_fifo_in
(
    .clk          (clk),
    .rst_n        (rst_n),

    .data_in_vld  (cal_dat_out_vld),
    .data_in      (cal_dat_out),
    .data_in_rdy  (),

    .data_out_vld (dat2wdma_vld),
    .data_out     (dat2wdma),
    .data_out_rdy (dat2wdma_rdy)
);


// 写回:公共写 DMA,一层(突发层):Dat_Out_Num_div_Tout 拍切成 AXI_BURST_LEN 拍的突发,连续写在 dat_out_base_addr 起。
//   done = 最后一条命令(带 nonposted)的写响应 wr_rsp_complete 再打一拍。
common_dma_wr #(
    .AXI_DW    (MAX_DAT_DW * TOUT * Tb),
    .LEN_W     (log2_AXI_BURST_LEN),
    .NLVL      (1),
    .BLVL      (0),
    .CW        (16)
) u_s1_wdma (
    .clk        (clk),
    .rst_n      (rst_n),
    .start      (start),
    .busy       (),
    .base       (dat_out_base_addr),
    .lvl_n      (Dat_Out_Num_div_Tout[15:0]),
    .lvl_stride (32'd0),
    .len_fix    ({log2_AXI_BURST_LEN{1'b0}}),
    .dat_in_vld (dat2wdma_vld),
    .dat_in_rdy (dat2wdma_rdy),
    .dat_in_dat (dat2wdma),
    .wr_req_vld (wr_req_vld),
    .wr_req_rdy (wr_req_rdy),
    .wr_req_pkt (wr_req_pkt),
    .done       ()
);

reg done_q;
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        done_q <= 1'b0;
    else
        done_q <= wr_rsp_complete;
assign done = done_q;

endmodule
