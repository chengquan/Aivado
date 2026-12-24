`include "MATRIX_defines.vh"
//=================================================================
// softmax_top —— Softmax 一段(≤ AXI_BURST_LEN_SOFTMAX 行)的三趟流程 + 输出 FIFO + 写回。
//
// 谁例化它:softmax_ctrl_top(实例名 u_top)。
// 它例化:common_dma_rd(u_rdma)、softmax_dat2buf(u_dat2buf)、softmax_s0_top(u_s0_top)、
//   softmax_get_exp(u_get_exp)、softmax_s1_top(u_s1_top)、softmax_s2_top(u_s2_top)、
//   common_misc_hs_fifo(u_hs_fifo_cacc_out)、common_dma_wr(u_wdma)。
//   testbench 按层次路径引用 u_dat2buf、u_get_exp、u_s2_top,这几个实例名不要改。
//
// 三趟首尾相接(上一趟的 done 就是下一趟的 start),每一趟都把这一段输入从内存重读一遍:
//   stage0   求每行的最大值 max[r](softmax_s0_top),顺带记 argmax。
//   stage1   求每行的 1/Σ exp(x - max[r])(softmax_get_exp → softmax_s1_top)。
//   stage2   exp(x - max[r]) × 1/Σ → FP16(softmax_get_exp → softmax_s2_top)→ FIFO → u_wdma 写回。
//   max[] 与 1/Σ[] 各是一组 AXI_BURST_LEN_SOFTMAX 项的寄存器,整组拉线传给后面的模块,由它们按行号选。
//   u_rdma 与 u_dat2buf 三趟共用:rdma_start = 三个 start 相或再打一拍。
//   u_dat2buf 的输出按 stage*_working 分给 S0(stage0)或 get_exp(stage1 / stage2);get_exp 的输出再分给 S1 或 S2。
//
// 接口:
//   start               一拍。本模块没有 working / done 输出:一段是否做完由 softmax_ctrl_top 看写完成脉冲。
//   mask_en … mask_offset   来自 softmax_ctrl_top 的配置。seg_m 是「本段」的行数(读、写回的拍数),n_groups 是通道组数;
//                       seg_idx = 段号(算全局行号用,掩码要用)。
//   (head 的偏移已经算进 softmax_ctrl_top 给的段基址,所以这里没有 head 跨度。)
//
// ⚠ 本模块里有一批线和端口连接没有读者,是有意留着的(删掉行为不变,但综合网表会变,拿不到「电路没变」的证明,
//   记录见 docs/rtl-cleanup/2026-11-18/E-03_Matrix.md 开头):
//     · 接到 u_get_exp 的 stage1/2_working、n,接到 u_s0_top / u_s1_top 的 n —— 这些子模块的输入口都没有被读
//     · s0_dat_in_addr / s1_dat_in_addr(接到 S0 的 original_dat_addr、S1 的 exp_dat_in_addr,那两个输入口没有被读);
//     · max_dat_vld(S0 → get_exp)、one_div_exp_sum_vld(S1 → S2):每行一位的「这一项已写好」标志,接收方不读。
//   按行号取 max / 1/Σ 的时候没有任何 valid 检查,正确性靠三趟的先后顺序保证。
//   softmax2mcif_rd_* / mcif2softmax_rd_* / softmax2mcif_rd_fifo_pop   数据读口。
//   softmax2mcif_wr_req_*   写口,直通 u_wdma。
//   argmax_pack         来自 softmax_s0_top。
//
// 反压:stage2 的运算流水没有反压,靠 credit 保证 FIFO 不溢出 —— FIFO 深度 = Softmax_delay;softmax_dat2buf 在 stage2 期间
//   每收一拍扣一个 credit,FIFO 每被取走一拍(credit_vld)还一个。common_misc_hs_fifo 的 data_in_rdy 因此悬空。
//
// 目录:
//   1. 三趟的 start / done / working
//   2. 读命令与读数据(三趟共用)
//   3. stage0:行最大值
//   4. exp(x - max)(stage1 / stage2 共用)
//   5. stage1:1/Σexp
//   6. stage2:归一化
//   7. 输出 FIFO 与写回
//=================================================================

module softmax_top
#(
    parameter TOUT                       = 16,                        // 一拍的通道数;例化方显式传(默认值不起作用,档位从顶层来)
    parameter LOG2_TOUT                  = $clog2(TOUT),                 // log2(TOUT),随 TOUT 算出
    parameter AXI_DW                     = `MAX_DAT_DW * TOUT * `Tb,     // 一拍 AXI 数据的位宽 = TOUT 个 FP16
    parameter AXI_BURST_LEN_SOFTMAX      = `AXI_BURST_LEN_SOFTMAX,       // Softmax 一段最多几行,也是按行寄存器组的项数(默认 128)
    parameter MAX_DAT_DW                 = `MAX_DAT_DW,                  // 一个数据元素的位宽(FP16 = 16)
    parameter Softmax_DW                 = `Softmax_DW,                  // exp 与 1/Σ 的位宽(FP20 = 20),宏 Softmax_DW
    parameter Softmax_delay              = `Softmax_delay,               // 输出 FIFO 深度 = credit 初值,宏 Softmax_delay(5)
    parameter log2_AXI_BURST_LEN         = `log2_AXI_BURST_LEN,          // 命令包里 len 字段的位宽 = log2(AXI_BURST_LEN)
    parameter log2_AXI_BURST_LEN_SOFTMAX = `log2_AXI_BURST_LEN_SOFTMAX,  // 段内行号的位宽 = log2(AXI_BURST_LEN_SOFTMAX)
    parameter log2_Matrix_ch             = `log2_Matrix_ch,              // 通道数字段的位宽,宏 log2_Matrix_ch(16)
    parameter log2_Matrix_pixel          = `log2_Matrix_pixel            // 行数 / 像素数字段的位宽,宏 log2_Matrix_pixel(16)
)
(
    input                                       clk,                       // 时钟
    input                                       rst_n,                     // 复位,低有效

    // from CSR
    input                                       start,                     // 一拍:本段开始,同时启动 stage0 和写回 u_wdma
    output [31:0]                               argmax_pack,               // S0 的行 argmax {maxFP16,idx16}(CSR 观察用)

    input                                       mask_en,                 // CSR mode.mask_en
    input  [31:0]                               in_base,      // CSR in_base
    input  [31:0]                               in_gstride,    // CSR in_gstride
    input  [31:0]                               out_base,     // CSR out_base
    input  [31:0]                               out_gstride,   // CSR out_gstride

    input  [log2_Matrix_ch-LOG2_TOUT:0]         n_groups,             // 通道组数 ⌈n/TOUT⌉(13 位;softmax_ctrl_top 算好)
    input  [log2_Matrix_pixel-1:0]              seg_m,                // 本段行数(读的拍数、写回的拍数都是它)
    input  [log2_Matrix_ch-1:0]                 n,                    // 一行的长度(key 数):不掩码时的有效通道数
    input  [log2_Matrix_pixel-1:0]              mask_offset,          // 掩码长度 = mask_offset + 全局行号 + 1


    // rd CMD to MCIF
    output                                      softmax2mcif_rd_req_vld,   // MCIF 读请求:有效
    input                                       softmax2mcif_rd_req_rdy,   // MCIF 读请求:就绪
    output [log2_AXI_BURST_LEN+32+32-1:0]       softmax2mcif_rd_req_pkt,   // {len = 拍数-1, 基址[31:0], 偏移[31:0]},MCIF 读 基址+偏移

    // rd response from MCIF
    input  [log2_Matrix_pixel-1:0]              seg_idx,               // 段号,算全局行号(掩码用)

    input                                       mcif2softmax_rd_resp_vld,  // MCIF 读响应(数据):有效
    output                                      mcif2softmax_rd_resp_rdy,  // stage2 期间受 credit 限制
    input  [AXI_DW-1:0]                         mcif2softmax_rd_resp_pkt,  // 一拍读数据:一行的 TOUT 个 FP16 通道
    output                                      softmax2mcif_rd_fifo_pop,  // 每收下一拍给一拍,归还 MCIF 的读 credit

    // write path to MCIF
    output                                      softmax2mcif_wr_req_vld,   // MCIF 写请求(命令 / 数据):有效
    input                                       softmax2mcif_wr_req_rdy,   // MCIF 写请求(命令 / 数据):就绪
    output [2+log2_AXI_BURST_LEN+32+AXI_DW-1:0] softmax2mcif_wr_req_pkt    // 最高位 1 = 命令 {1, 0…, 基址[31:0], nonposted, len, 偏移[31:0]};0 = 数据拍 {0…, 数据}
);

//=== 1. 三趟的 start / done / working ===============================
wire stage0_start = start;
wire stage0_done;
wire stage0_working;
wire stage1_start = stage0_done;
wire stage1_working;
wire stage1_done;
wire stage2_start = stage1_done;
wire stage2_working;

//=== 2. 读命令与读数据(三趟共用) ============================================
reg rdma_start;
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        rdma_start <= 1'b0;
    else
        rdma_start <= stage0_start | stage1_start | stage2_start;

// 读命令:公共读 DMA,两层(内 → 外)。三趟共用:每趟 start 一次,把同一段输入读一遍。
//   本段行数 seg_m ≤ AXI_BURST_LEN_SOFTMAX(softmax_ctrl_top 按它切段),所以普通模式下外层只有一个突发,拍数 = seg_m。
//   普通:通道组(偏移 += in_gstride,这里是「通道组之间」的跨度)→ w 方向的突发(每个最多 AXI_BURST_LEN_SOFTMAX 个位置);
//   KV cache 模式(seg_m == 1 且 in_gstride == 每拍字节数:只有一个位置、各通道组在内存里连续):
//     内层只走一次,外层改成沿通道组方向的突发 —— 次数 ⌈n_groups / AXI_BURST_LEN_SOFTMAX⌉,偏移每条加 AXI_BURST_LEN_SOFTMAX × 每拍字节数。
wire        rd_kv_mode = (seg_m == 1) & (in_gstride == (TOUT * MAX_DAT_DW / 8));
wire [15:0] rd_ch_n    = n_groups;  // 通道组数,补到 16 位
common_dma_rd #(
    .LEN_W     (log2_AXI_BURST_LEN),
    .BURST_LEN (AXI_BURST_LEN_SOFTMAX),
    .PIX_BYTES ((TOUT * MAX_DAT_DW / 8)),
    .NLVL      (2),
    .BLVL      (1),
    .CW        (16)
) u_rdma (
    .clk        (clk),
    .rst_n      (rst_n),
    .start      (rdma_start),
    .busy       (),
    .base       (in_base),
    .lvl_n      (rd_kv_mode ? {rd_ch_n, 16'd1} : {seg_m, rd_ch_n}),
    .lvl_stride ({32'd0, in_gstride}),
    .len_fix    ({log2_AXI_BURST_LEN{1'b0}}),
    .rd_req_vld (softmax2mcif_rd_req_vld),
    .rd_req_rdy (softmax2mcif_rd_req_rdy),
    .rd_req_pkt (softmax2mcif_rd_req_pkt),
    .done       ()
);


wire [MAX_DAT_DW*TOUT-1:0]            original_dat;
wire                                  original_dat_vld;
wire [log2_AXI_BURST_LEN_SOFTMAX-1:0] original_dat_addr;
wire [log2_Matrix_pixel-1:0]          row_now;
wire [log2_Matrix_ch-1:0]             ch_addr_now;
wire                                  credit_vld;
softmax_dat2buf #(
    .TOUT                       (TOUT),
    .AXI_BURST_LEN_SOFTMAX      (AXI_BURST_LEN_SOFTMAX),
    .MAX_DAT_DW                 (MAX_DAT_DW),
    .log2_AXI_BURST_LEN_SOFTMAX (log2_AXI_BURST_LEN_SOFTMAX),
    .log2_Matrix_ch             (log2_Matrix_ch),
    .log2_Matrix_pixel          (log2_Matrix_pixel),
    .Softmax_delay              (Softmax_delay)
) u_dat2buf
(
    .clk               (clk),
    .rst_n             (rst_n),

    .start             (rdma_start),
    .stage0_working    (stage0_working),
    .stage1_working    (stage1_working),
    .stage2_working    (stage2_working),

    .mask_en         (mask_en),
    .seg_m              (seg_m),
    .n_groups     (n_groups),
    .n             (n),
    .mask_offset        (mask_offset),

    .seg_idx       (seg_idx),
    .rd_resp_vld       (mcif2softmax_rd_resp_vld),
    .rd_resp_rdy       (mcif2softmax_rd_resp_rdy),
    .rd_resp_pkt       (mcif2softmax_rd_resp_pkt),
    .rd_fifo_pop       (softmax2mcif_rd_fifo_pop),

    .original_dat      (original_dat),
    .original_dat_vld  (original_dat_vld),
    .original_dat_addr (original_dat_addr),  // `AXI_BURST_LEN
    .row        (row_now),
    .ch_addr           (ch_addr_now),        // current group ch index

    .credit_vld        (credit_vld)
);

//=== 3. stage0:行最大值 ==============================================
wire [MAX_DAT_DW*TOUT-1:0]                  s0_dat_in = stage0_working ? original_dat     : 0;
wire                                        s0_dat_in_vld = stage0_working ? original_dat_vld : 0;
wire [log2_AXI_BURST_LEN_SOFTMAX-1:0]       s0_dat_in_addr = stage0_working ? original_dat_addr : 0;
wire [MAX_DAT_DW*AXI_BURST_LEN_SOFTMAX-1:0] max_dat;
wire [AXI_BURST_LEN_SOFTMAX-1:0]            max_dat_vld;
// get the max input
softmax_s0_top #(
    .TOUT                  (TOUT),
    .AXI_BURST_LEN_SOFTMAX (AXI_BURST_LEN_SOFTMAX),
    .MAX_DAT_DW            (MAX_DAT_DW),
    .log2_Matrix_ch        (log2_Matrix_ch),
    .log2_Matrix_pixel     (log2_Matrix_pixel)
) u_s0_top
(
    .clk               (clk),
    .rst_n             (rst_n),

    .stage0_start      (stage0_start),
    .stage0_working    (stage0_working),
    .stage0_done       (stage0_done),

    .seg_m              (seg_m),
    .n_groups    (n_groups),
    .n             (n),

    .original_dat      (s0_dat_in),
    .original_dat_vld  (s0_dat_in_vld),
    .original_dat_addr (s0_dat_in_addr),
    .max_dat           (max_dat),
    .max_dat_vld       (max_dat_vld),
    .argmax_pack       (argmax_pack)  // R1
);



//=== 4. exp(x - max)(stage1 / stage2 共用) =========================
wire [MAX_DAT_DW*TOUT-1:0]            s12_dat_in = (stage1_working | stage2_working) ? original_dat     : 0;
wire                                  s12_dat_in_vld = (stage1_working | stage2_working) ? original_dat_vld : 0;
wire [log2_AXI_BURST_LEN_SOFTMAX-1:0] s12_dat_in_addr = (stage1_working | stage2_working) ? original_dat_addr : 0;
wire [Softmax_DW*TOUT-1:0]            exp_dat_out;
wire                                  exp_dat_out_vld;
wire [log2_AXI_BURST_LEN_SOFTMAX-1:0] exp_dat_out_addr;
// exp(x - max),stage1 / stage2 共用
softmax_get_exp #(
    .TOUT                       (TOUT),
    .AXI_BURST_LEN_SOFTMAX      (AXI_BURST_LEN_SOFTMAX),
    .MAX_DAT_DW                 (MAX_DAT_DW),
    .Softmax_DW                 (Softmax_DW),
    .log2_AXI_BURST_LEN_SOFTMAX (log2_AXI_BURST_LEN_SOFTMAX)
) u_get_exp
(
    .clk               (clk),
    .rst_n             (rst_n),
    .stage1_working    (stage1_working),
    .stage2_working    (stage2_working),
    .n             (n),

    .original_dat      (s12_dat_in),
    .original_dat_vld  (s12_dat_in_vld),
    .original_dat_addr (s12_dat_in_addr),
    .max_dat           (max_dat),
    .max_dat_vld       (max_dat_vld),

    .exp_dat_out       (exp_dat_out),
    .exp_dat_out_vld   (exp_dat_out_vld),
    .exp_dat_out_addr  (exp_dat_out_addr)
);


//=== 5. stage1:1/Σexp ============================================
wire [Softmax_DW*TOUT-1:0]                  s1_dat_in = stage1_working ? exp_dat_out     : 0;
wire                                        s1_dat_in_vld = stage1_working ? exp_dat_out_vld : 0;
wire [log2_AXI_BURST_LEN_SOFTMAX-1:0]       s1_dat_in_addr = stage1_working ? exp_dat_out_addr : 0;
wire [Softmax_DW*AXI_BURST_LEN_SOFTMAX-1:0] one_div_exp_sum;
wire [AXI_BURST_LEN_SOFTMAX-1:0]            one_div_exp_sum_vld;
// calculate the sum of exp
softmax_s1_top #(
    .TOUT                       (TOUT),
    .log2_Matrix_ch             (log2_Matrix_ch),
    .log2_Matrix_pixel          (log2_Matrix_pixel),
    .AXI_BURST_LEN_SOFTMAX      (AXI_BURST_LEN_SOFTMAX),
    .Softmax_DW                 (Softmax_DW),
    .log2_AXI_BURST_LEN_SOFTMAX (log2_AXI_BURST_LEN_SOFTMAX)
) u_s1_top
(
    .clk                 (clk),
    .rst_n               (rst_n),

    .stage1_start        (stage1_start),
    .stage1_working      (stage1_working),
    .stage1_done         (stage1_done),

    .seg_m                (seg_m),
    .n_groups      (n_groups),
    .n               (n),

    .exp_dat_in          (s1_dat_in),
    .exp_dat_in_vld      (s1_dat_in_vld),
    .exp_dat_in_addr     (s1_dat_in_addr),

    .one_div_exp_sum     (one_div_exp_sum),
    .one_div_exp_sum_vld (one_div_exp_sum_vld)
);

//=== 6. stage2:归一化 ===============================================
wire [Softmax_DW*TOUT-1:0]            s2_dat_in = stage2_working ? exp_dat_out     : 0;
wire                                  s2_dat_in_vld = stage2_working ? exp_dat_out_vld : 0;
wire [log2_AXI_BURST_LEN_SOFTMAX-1:0] s2_dat_in_addr = stage2_working ? exp_dat_out_addr : 0;
wire [AXI_DW-1:0]                     softmax_dat_out;
wire                                  softmax_dat_out_vld;
// calculate the softmax result
softmax_s2_top #(
    .TOUT                       (TOUT),
    .AXI_BURST_LEN_SOFTMAX      (AXI_BURST_LEN_SOFTMAX),
    .MAX_DAT_DW                 (MAX_DAT_DW),
    .Softmax_DW                 (Softmax_DW),
    .log2_AXI_BURST_LEN_SOFTMAX (log2_AXI_BURST_LEN_SOFTMAX),
    .log2_Matrix_ch             (log2_Matrix_ch),
    .log2_Matrix_pixel          (log2_Matrix_pixel)
) u_s2_top
(
    .clk                 (clk),
    .rst_n               (rst_n),

    .stage2_start        (stage2_start),
    .stage2_working      (stage2_working),

    .seg_m                (seg_m),
    .n_groups      (n_groups),

    .exp_dat_in          (s2_dat_in),
    .exp_dat_in_vld      (s2_dat_in_vld),
    .exp_dat_in_addr     (s2_dat_in_addr),
    .one_div_exp_sum     (one_div_exp_sum),
    .one_div_exp_sum_vld (one_div_exp_sum_vld),

    .dat_out_vld         (softmax_dat_out_vld),
    .dat_out             (softmax_dat_out)
);

//=== 7. 输出 FIFO 与写回 ==============================================
wire [AXI_DW-1:0] dat2wdma_out;
wire              dat2wdma_vld;
wire              dat2wdma_rdy;
assign credit_vld = dat2wdma_vld & dat2wdma_rdy;
common_misc_hs_fifo #
(
    .DATA_WIDTH      (AXI_DW),
    .FIFO_DEPTH      (Softmax_delay),
    .log2_FIFO_DEPTH ($clog2(Softmax_delay))
)u_hs_fifo_cacc_out
(
    .clk          (clk),
    .rst_n        (rst_n),

    .data_in_vld  (softmax_dat_out_vld),
    .data_in      (softmax_dat_out),
    .data_in_rdy  (),

    .data_out_vld (dat2wdma_vld),
    .data_out     (dat2wdma_out),
    .data_out_rdy (dat2wdma_rdy)
);


// 写回:公共写 DMA,一层:每个通道组一条命令(偏移 += out_gstride),拍数 = 本段行数 seg_m(≤ AXI_BURST_LEN_SOFTMAX)。
//   只有最后一条命令带 nonposted,MCIF 只在整段写完时给一次 wr_rsp_complete(softmax_ctrl_top 用它推进)。
wire [15:0] wr_ch_n = n_groups;  // 通道组数,补到 16 位
common_dma_wr #(
    .AXI_DW    (TOUT * MAX_DAT_DW),
    .LEN_W     (log2_AXI_BURST_LEN),
    .NLVL      (1),
    .BLVL      (-1),
    .CW        (16)
) u_wdma (
    .clk        (clk),
    .rst_n      (rst_n),
    .start      (start),
    .busy       (),
    .base       (out_base),
    .lvl_n      (wr_ch_n),
    .lvl_stride (out_gstride),
    .len_fix    (seg_m[log2_AXI_BURST_LEN-1:0] - 1'b1),
    .dat_in_vld (dat2wdma_vld),
    .dat_in_rdy (dat2wdma_rdy),
    .dat_in_dat (dat2wdma_out),
    .wr_req_vld (softmax2mcif_wr_req_vld),
    .wr_req_rdy (softmax2mcif_wr_req_rdy),
    .wr_req_pkt (softmax2mcif_wr_req_pkt),
    .done       ()
);

endmodule
