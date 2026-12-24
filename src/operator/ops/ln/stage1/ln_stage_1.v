`include "MATRIX_defines.vh"
//=================================================================
// ln_stage_1 —— LayerNorm 的第 1 级:把输入读一遍,算出每个像素的 mean 和 1/σ。本文件只有连线和一个 working 寄存器。
//
// 谁例化它:ln_top(u_stage_1)。
// 它例化:common_dma_rd u_rdma(发读命令)→ ln_dat_sum_and_square(每拍 Σx 与 Σx²)→ ln_mean_acc / ln_variance_acc
//   (按像素跨通道组累加,乘 1/CHin)→ ln_variance_calculation(u_var_calculation:方差、1/σ、对齐、写地址)。
//
// 接口:
//   start / stage1_working / stage1_done   一拍启动;done = 本段最后一个像素的结果给出的那一拍。
//   LN2mcif_rd_req_* / mcif2LN_rd_resp_* / ln_rd_fifo_pop   数据读口。
//   recip_deviation_vld + mean_delay / recip_deviation / wr_mean_addr   每个像素一拍,ln_top 直接把它当片上 SRAM 的写口:
//       mean_delay = 延迟到与 1/σ 对齐的 mean(rms = 1 时为 0);recip_deviation = 1/σ;wr_mean_addr = 段内像素号。
//   rms、inv_n(1/CHin 的 FP20 编码)只透传。
//
// ⚠ 只支持 h_in = 1:读命令 u_rdma 和 ln_dat_sum_and_square 里没有 h 方向的循环(一次 start 只读 seg_m 个像素),
//   而 ln_variance_calculation 要数满 h_in × seg_m 个像素才给 stage1_done。h_in > 1 时 stage1 不会结束。未验证(只读了代码)。
//=================================================================

module ln_stage_1
#(
    parameter TOUT               = 16,                     // 一拍的通道数;例化方显式传(默认值不起作用,档位从顶层来)
    parameter LOG2_TOUT          = $clog2(TOUT),              // log2(TOUT),随 TOUT 算出
    parameter AXI_DW             = `MAX_DAT_DW * TOUT * `Tb,  // 一拍 AXI 数据的位宽 = TOUT 个 FP16
    parameter AXI_BURST_LEN      = `AXI_BURST_LEN,            // 一条突发最多几拍,也是一段的最大长度(默认 128)
    parameter MAX_DAT_DW         = `MAX_DAT_DW,               // 一个数据元素的位宽(FP16 = 16)
    parameter MAX_Matrix_FP_DW   = `MAX_Matrix_FP_DW,         // 内部浮点 FP20 的位宽(20)
    parameter log2_AXI_BURST_LEN = `log2_AXI_BURST_LEN,       // 命令包里 len 字段的位宽 = log2(AXI_BURST_LEN)
    parameter log2_Matrix_ch     = `log2_Matrix_ch,           // 通道数字段的位宽,宏 log2_Matrix_ch(16)
    parameter log2_Matrix_pixel  = `log2_Matrix_pixel         // 行数 / 像素数字段的位宽,宏 log2_Matrix_pixel(16)
)
(
    input                                     clk,                        // 时钟
    input                                     rst_n,                      // 复位,低有效

    // from CSR
    input                                     start,                      // 一拍:= stage0_done
    input                                     rms,                   // RMSNorm 模式(透传到 ln_variance_calculation)
    input      [log2_Matrix_ch-LOG2_TOUT:0]   n_groups,              // 通道组数 ⌈n/16⌉
    input      [log2_Matrix_pixel-1:0]        h_in,                       // ln_top 里恒为 1(CSR v2 删了 h_in);只给 ln_variance_calculation 数像素(见文件头 ⚠)
    input      [log2_Matrix_pixel-1:0]        seg_m,                       // 本段像素数
    input      [31:0]                         inv_n,              // CSR inv_n:1/n 的 FP20 编码
    input      [31:0]                         in_base,       // 本段输入基址
    input      [31:0]                         in_gstride,  // 相邻通道组之间的字节跨度(CSR in_gstride)

    // rd CMD to MCIF
    output                                    ln2mcif_rd_req_vld,         // MCIF 读请求:有效
    input                                     ln2mcif_rd_req_rdy,         // MCIF 读请求:就绪
    output     [log2_AXI_BURST_LEN+32+32-1:0] ln2mcif_rd_req_pkt,         // {len = 拍数-1, 基址[31:0], 偏移[31:0]},MCIF 读 基址+偏移

    // rd response from MCIF
    input                                     mcif2ln_rd_resp_vld,        // MCIF 读响应(数据):有效
    output                                    mcif2ln_rd_resp_rdy,        // MCIF 读响应(数据):就绪
    input      [AXI_DW-1:0]                   mcif2ln_rd_resp_pkt,        // 一拍读数据:一个像素的 TOUT 个 FP16
    output                                    ln_rd_fifo_pop,             // 每收下一拍给一拍,归还 MCIF 的读 credit

    output     [MAX_Matrix_FP_DW-1:0]         mean_delay,                 // 与 1/σ 对齐的 mean(FP20);rms = 1 时为 0
    output     [MAX_Matrix_FP_DW-1:0]         recip_deviation,            // 1/σ(FP20)
    output                                    recip_deviation_vld,        // 每个像素一拍,三者同拍,作 SRAM 写使能

    output     [log2_Matrix_pixel-1:0]        wr_mean_addr,               // 段内像素号,作 SRAM 写地址
    output reg                                stage1_working,             // 电平:start 置 1,stage1_done 清 0
    output                                    stage1_done                 // 一拍:本段最后一个像素的结果给出

);

always @(posedge clk or negedge rst_n)
    if (~rst_n)
        stage1_working <= 1'b0;
    else
        if (start)
            stage1_working <= 1'b1;
        else
            if (stage1_done)
                stage1_working <= 1'b0;


wire                        row_loop_end;
wire                        CH_acc_max_now;
wire                        last_loop_end;
wire [MAX_Matrix_FP_DW-1:0] dat_sum;
wire                        dat_sum_vld;
wire [MAX_Matrix_FP_DW-1:0] dat_square_sum;
wire                        dat_square_sum_vld;

wire [MAX_Matrix_FP_DW-1:0] mean_square;
wire [MAX_Matrix_FP_DW-1:0] mean;
wire                        mean_vld;
wire [MAX_Matrix_FP_DW-1:0] dat_square_acc;
wire                        square_vld;


// 读命令:公共读 DMA,两层(内 → 外)。同一段输入 stage1 / stage2 各读一遍。
//   普通:通道组(偏移 += in_gstride)→ w 方向的突发(每个最多 (1 << log2_AXI_BURST_LEN) 个位置);
//   KV cache 模式(seg_m == 1 且组步长 in_gstride == 每拍字节数:只有一个位置、各通道组在内存里连续):
//     内层只走一次,外层改成沿通道组方向的突发 —— 次数 ⌈n_groups / (1 << log2_AXI_BURST_LEN)⌉,偏移每条加 (1 << log2_AXI_BURST_LEN) × 每拍字节数。
wire        rd_kv_mode = (seg_m == 1) & (in_gstride == (TOUT * MAX_DAT_DW / 8));
wire [15:0] rd_ch_n    = n_groups;  // 通道组数,补到 16 位
common_dma_rd #(
    .LEN_W     (log2_AXI_BURST_LEN),
    .BURST_LEN ((1 << log2_AXI_BURST_LEN)),
    .PIX_BYTES ((TOUT * MAX_DAT_DW / 8)),
    .NLVL      (2),
    .BLVL      (1),
    .CW        (16)
) u_rdma (
    .clk        (clk),
    .rst_n      (rst_n),
    .start      (start),
    .busy       (),
    .base       (in_base),
    .lvl_n      (rd_kv_mode ? {rd_ch_n, 16'd1} : {seg_m, rd_ch_n}),
    .lvl_stride ({32'd0, in_gstride}),
    .len_fix    ({log2_AXI_BURST_LEN{1'b0}}),
    .rd_req_vld (ln2mcif_rd_req_vld),
    .rd_req_rdy (ln2mcif_rd_req_rdy),
    .rd_req_pkt (ln2mcif_rd_req_pkt),
    .done       ()
);


ln_dat_sum_and_square #(
    .TOUT               (TOUT),
    .MAX_Matrix_FP_DW   (MAX_Matrix_FP_DW),
    .log2_Matrix_pixel  (log2_Matrix_pixel),
    .AXI_BURST_LEN      (AXI_BURST_LEN),
    .log2_AXI_BURST_LEN (log2_AXI_BURST_LEN),
    .log2_Matrix_ch     (log2_Matrix_ch)
) u_dat_sum_and_square
(
    .clk                    (clk),
    .rst_n                  (rst_n),

    .start                  (start),
    .n_groups          (n_groups),
    .seg_m                   (seg_m),

    .rd_resp_vld            (mcif2ln_rd_resp_vld),
    .rd_resp_rdy            (mcif2ln_rd_resp_rdy),
    .rd_resp_pkt            (mcif2ln_rd_resp_pkt),
    .rd_fifo_pop            (ln_rd_fifo_pop),

    .dat_sum                (dat_sum),
    .dat_sum_vld            (dat_sum_vld),
    .dat_square_sum         (dat_square_sum),
    .dat_square_sum_vld     (dat_square_sum_vld),
    .row_loop_end        (row_loop_end),
    .CH_acc_max_now         (CH_acc_max_now),
    .last_loop_end (last_loop_end)
);

ln_mean_acc #
(.TOUT(TOUT), .NUM(1), .IN_DW(MAX_Matrix_FP_DW), .DEPTH(AXI_BURST_LEN), .OUT_DW(MAX_Matrix_FP_DW))u_mean_acc
(
    .clk                    (clk),
    .rst_n                  (rst_n),
    .dat_i                  (dat_sum),
    .dat_vld_i              (dat_sum_vld),
    .inv_n          (inv_n),

    .row_loop_end        (row_loop_end),
    .CH_acc_max_now         (CH_acc_max_now),
    .last_loop_end (last_loop_end),

    .dat_out_vld            (mean_vld),
    .dat_out                (mean),
    .dat_out_square         (mean_square)
);

ln_variance_acc #
(.TOUT(TOUT), .NUM(1), .IN_DW(MAX_Matrix_FP_DW), .DEPTH(AXI_BURST_LEN))u_variance_acc
(
    .clk                    (clk),
    .rst_n                  (rst_n),
    .dat_i                  (dat_square_sum),
    .dat_vld_i              (dat_square_sum_vld),
    .inv_n          (inv_n),

    .row_loop_end        (row_loop_end),
    .CH_acc_max_now         (CH_acc_max_now),
    .last_loop_end (last_loop_end),

    .dat_out_vld            (square_vld),
    .dat_out                (dat_square_acc)
);

ln_variance_calculation #(
    .MAX_Matrix_FP_DW  (MAX_Matrix_FP_DW),
    .log2_Matrix_pixel (log2_Matrix_pixel)
) u_var_calculation
(
    .clk                 (clk),
    .rst_n               (rst_n),

    .rms            (rms),

    .h_in                (h_in),
    .seg_m                (seg_m),

    .mean_vld            (mean_vld),
    .mean                (mean),
    .mean_square         (mean_square),
    .dat_square_acc_vld  (square_vld),
    .dat_square_acc      (dat_square_acc),

    .recip_deviation     (recip_deviation),
    .mean_delay          (mean_delay),
    .recip_deviation_vld (recip_deviation_vld),

    .wr_mean_addr        (wr_mean_addr),
    .variance_done       (stage1_done)
);

endmodule
