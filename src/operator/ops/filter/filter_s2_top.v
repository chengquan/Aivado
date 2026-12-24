`include "ELEM_defines.vh"
//-----------------------------------------------------------------
// filter_s2_top.v —— Filter 阶段 2:峰值检测。读平方累加缓冲 u_acc25_buf,找出超过门限的滑窗,把它们的索引写回 DDR。
//   本文件是连线 + u_acc25_buf 读口的二选一。由 filter_ctrl_top 例化(实例 u_s2_top)。
//
//   流程(实例名 = 模块名):
//     1) filter_s2_cal_a    start 启动。对每个 pattern(共 Filter_Pattern_Num 个)把它名下的全部组求和
//                           → A_out(每个 pattern 一个 FP20)。
//     2) cal_A 的 done 同时启动下面两个:
//        filter_s2_cal_b    再读一遍 u_acc25_buf,对每个 pattern 里的每个滑窗(相邻 Filter_Square_Acc_factor 组)求和,
//                           逐个送出滑窗和 B_out、它的索引 B_index、所属 pattern 号 B_pattern_idx。
//        filter_s2_compare  门限 = A_out[pattern] × FP20_factor;滑窗和大于门限就记下 B_index。每 TOUT 个索引
//                           (每个 16 位)拼成一拍;全部滑窗比完的那一拍(out_last)若还有尾巴再补一拍,并给出命中个数 hit_num。
//     3) common_misc_hs_fifo fifo       索引拍的缓冲,深 CONV1D_MAX_OUT_NUM / TOUT。data_in_rdy 没接:按宏的默认值,
//                           滑窗一共 10 × 39 = 390 个,全部命中也装得下。
//     4) u_s2_wdma(common_dma_wr)  out_last 且 hit_num ≠ 0 时启动,把 hit_num_div_Tout = ceil(hit_num / TOUT) 拍写到 out_base_addr。
//   done:hit_num_div_Tout ≠ 0 时取 wdma_done,= 0 时直接取 cmp_done。
//
//   u_acc25_buf 的读口:A_working 时归 cal_A,B_working 时归 cal_B;读回的数据和 vld 也按各自的 working 门控后
//   分给两边。
//
// 每次 S2 结束时索引 fifo 和 wdma 都必须是空的,否则残留会带进下一次 S2(模型见 formal/AivadoFormal/Filter.lean,说明见 formal/README.md):
//   ① 命中数为 0:done 取 cmp_done,本阶段的 working 随即清零;若写回仍被 out_last 启动,写命令发不出去,
//      wdma 的这个状态留到下一次 S2 —— 下一次一开始就发出一条 128 拍的写命令,只要有命中就等不到 done。
//      所以 wdma_start = out_last & (hit_num != 0):没有命中就不启动写回。
//   ② 命中数恰为 TOUT 的整数倍(含 0):fifo 没有清空口,compare 若在 out_last 那拍多补一拍,wdma 不取它,
//      它会排在下一次写回的最前面。所以 compare 只在有尾巴时才补(见 filter_s2_compare.v)。
//   对拍:run_filter.sh 的 1 / 2(命中数是 16 的整数倍)和 3 / 5(命中数为 0 之后再跑)。
//-----------------------------------------------------------------

module filter_s2_top
#(
    parameter TOUT                    = 16,                     // 每拍 AXI 数据里的 FP16 个数(2 的幂;transformer bit 为 16)
    parameter LOG2_TOUT               = $clog2(TOUT),              // log2(TOUT);除以 TOUT 都写成右移它
    parameter AXI_DW                  = `MAX_DAT_DW * TOUT * `Tb,  // 一拍 AXI 数据的位宽 = TOUT 个 FP16
    parameter CONV1D_MAX_OUT_NUM      = `CONV1D_MAX_OUT_NUM,       // u_acc25_buf 深度(512);索引 fifo 深度 = 它 / TOUT
    parameter Filter_Pattern_Num      = `Filter_Pattern_Num,       // pattern 个数(10)
    parameter MAX_DAT_DW              = `MAX_DAT_DW,               // 一个数据元素的位宽(FP16 = 16)
    parameter MAX_FP_DW               = `MAX_FP_DW,                // Filter 内部 FP20 的位宽(20)
    parameter Tb                      = `Tb,                       // 恒 1(宏 `Tb),只出现在位宽式子里
    parameter log2_AXI_BURST_LEN      = `log2_AXI_BURST_LEN,       // 突发长度的 log2,也是包里「拍数-1」字段的位宽
    parameter log2_CONV1D_MAX_OUT_NUM = `log2_CONV1D_MAX_OUT_NUM   // u_acc25_buf 地址位宽(9)
)
(
    input                                           clk,               // 时钟
    input                                           rst_n,             // 复位,低有效

    input                                           start,             // 1 拍脉冲(CTRL.subfunc = 2 起跑),启动 cal_A
    output reg                                      working,           // start 置 1、done 清 0;filter_ctrl_top 用它选通写口
    output                                          done,              // 命中数为 0 时 = cmp_done,否则 = wdma_done
    input      [32-1:0]                             out_base_addr,     // 索引写回的字节基址(CSR hits_base)
    input      [MAX_FP_DW-1:0]                      FP20_factor,       // 门限系数,FP20(CSR threshold)
    output reg                                      acc25_rd_en,       // 按 {A_working, B_working} 取 cal_A 或 cal_B 的读口
    output reg [log2_CONV1D_MAX_OUT_NUM-1:0]        acc25_rd_addr,     // u_acc25_buf 读地址(组号)
    input      [MAX_FP_DW-1:0]                      acc25_dat_in,      // 读出的一组平方和(FP20)
    input                                           acc25_dat_in_vld,  // = acc25_rd_en 打一拍

    output                                          wr_req_vld,        // = u_s2_wdma 的写口
    input                                           wr_req_rdy,        // MCIF 写请求(命令 / 数据):就绪
    output     [2+log2_AXI_BURST_LEN+32+AXI_DW-1:0] wr_req_pkt,        // 最高位 1 = 命令 {1, 0…, 基址, nonposted, 拍数-1, 偏移},0 = 数据 {0…, 一拍数据};数据拍 = TOUT 个 16 位索引
    input                                           wr_rsp_complete    // nonposted 突发最后一拍 W 握手的单拍脉冲(不是 B 响应)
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
//////////////////////////////////////////////////////////////////


wire                                    A_start = start;
wire                                    A_working;
wire                                    A_done;
wire                                    A_rd_en;
wire [log2_CONV1D_MAX_OUT_NUM-1:0]      A_rd_addr;
wire [MAX_FP_DW-1:0]                    A_dat_in;
wire                                    A_dat_in_vld;
wire [MAX_FP_DW*Filter_Pattern_Num-1:0] A_out;

assign A_dat_in = A_working ? acc25_dat_in    : 0;
assign A_dat_in_vld = A_working ? acc25_dat_in_vld : 0;
filter_s2_cal_a #(
    .Filter_Pattern_Num      (Filter_Pattern_Num),
    .MAX_FP_DW               (MAX_FP_DW),
    .log2_CONV1D_MAX_OUT_NUM (log2_CONV1D_MAX_OUT_NUM)
) u_s2_cal_a
(
    .clk        (clk),
    .rst_n      (rst_n),

    .start      (A_start),
    .working    (A_working),
    .done       (A_done),

    .rd_en      (A_rd_en),
    .rd_addr    (A_rd_addr),
    .dat_in     (A_dat_in),
    .dat_in_vld (A_dat_in_vld),

    .A_out      (A_out)
);
wire                               B_start = A_done;
wire                               B_working;
wire                               B_rd_en;
wire [log2_CONV1D_MAX_OUT_NUM-1:0] B_rd_addr;
wire [MAX_FP_DW-1:0]               B_dat_in;
wire                               B_dat_in_vld;
wire                               B_out_vld;
wire [MAX_FP_DW-1:0]               B_out;
wire [16-1:0]                      B_index;
wire [32-1:0]                      B_pattern_idx;
assign B_dat_in = B_working ? acc25_dat_in    : 0;
assign B_dat_in_vld = B_working ? acc25_dat_in_vld : 0;

filter_s2_cal_b #(
    .Filter_Pattern_Num      (Filter_Pattern_Num),
    .MAX_FP_DW               (MAX_FP_DW),
    .log2_CONV1D_MAX_OUT_NUM (log2_CONV1D_MAX_OUT_NUM)
) u_s2_cal_b
(
    .clk           (clk),
    .rst_n         (rst_n),

    .start         (B_start),
    .working       (B_working),

    .rd_en         (B_rd_en),
    .rd_addr       (B_rd_addr),
    .dat_in        (B_dat_in),
    .dat_in_vld    (B_dat_in_vld),

    .B_out_vld     (B_out_vld),
    .B_out         (B_out),
    .B_index       (B_index),
    .B_pattern_idx (B_pattern_idx)
);

always @(*)
    case ({A_working, B_working})
        2'b01:   begin acc25_rd_en = B_rd_en; acc25_rd_addr = B_rd_addr; end
        2'b10:   begin acc25_rd_en = A_rd_en; acc25_rd_addr = A_rd_addr; end
        default: begin acc25_rd_en = 0;     acc25_rd_addr = 0; end
    endcase

wire               cmp_start = A_done;
wire               cmp_done;
wire               out_index_vld;
wire [16*TOUT-1:0] out_index;
wire               out_last;
wire [32-1:0]      hit_num;
wire [32-1:0]      hit_num_div_Tout = (hit_num + TOUT - 1) >> LOG2_TOUT;
filter_s2_compare #(
    .TOUT               (TOUT),
    .Filter_Pattern_Num (Filter_Pattern_Num),
    .MAX_DAT_DW         (MAX_DAT_DW),
    .MAX_FP_DW          (MAX_FP_DW)
) u_s2_compare
(
    .clk           (clk),
    .rst_n         (rst_n),

    .start         (cmp_start),
    .done          (cmp_done),

    .FP20_factor   (FP20_factor),
    .A_in          (A_out),
    .B_in_vld      (B_out_vld),
    .B_in          (B_out),
    .B_index       (B_index),
    .B_pattern_idx (B_pattern_idx),

    .out_index_vld (out_index_vld),
    .out_index     (out_index),
    .out_last      (out_last),
    .hit_num       (hit_num)
);

wire                          dat2wdma_vld;
wire [MAX_DAT_DW*TOUT*Tb-1:0] dat2wdma;
wire                          dat2wdma_rdy;

common_misc_hs_fifo #
(
    .DATA_WIDTH      (AXI_DW),
    .FIFO_DEPTH      (CONV1D_MAX_OUT_NUM / TOUT),
    .log2_FIFO_DEPTH ($clog2(CONV1D_MAX_OUT_NUM / TOUT))
)u_hs_fifo
(
    .clk          (clk),
    .rst_n        (rst_n),

    .data_in_vld  (out_index_vld),
    .data_in      (out_index),
    .data_in_rdy  (),

    .data_out_vld (dat2wdma_vld),
    .data_out     (dat2wdma),
    .data_out_rdy (dat2wdma_rdy)
);

wire wdma_start = out_last & (hit_num != 0);
reg  wdma_done;  // 最后一条命令的写响应再打一拍
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        wdma_done <= 1'b0;
    else
        wdma_done <= wr_rsp_complete;
// 写回:公共写 DMA,一层(突发层):hit_num_div_Tout 拍切成 AXI_BURST_LEN 拍的突发,连续写在 out_base_addr 起。
//   wdma_done = 最后一条命令(带 nonposted)的写响应 wr_rsp_complete 再打一拍。
common_dma_wr #(
    .AXI_DW    (MAX_DAT_DW * TOUT * Tb),
    .LEN_W     (log2_AXI_BURST_LEN),
    .NLVL      (1),
    .BLVL      (0),
    .CW        (16)
) u_s2_wdma (
    .clk        (clk),
    .rst_n      (rst_n),
    .start      (wdma_start),
    .busy       (),
    .base       (out_base_addr),
    .lvl_n      (hit_num_div_Tout[15:0]),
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

assign done = (hit_num_div_Tout == 0) ? cmp_done : wdma_done;

endmodule
