`include "MATRIX_defines.vh"
//=================================================================
// softmax_s0_top —— Softmax 的第 0 趟:求每一行在全部通道上的最大值 max[r],并记下最后完成的那一行的 argmax。
//   谁例化它:softmax_top(u_s0_top)。
//   它例化:common_fp_fp16_argmax_tree(一拍内 TOUT 路取最大)、common_misc_vld_shift(u_vld_shift)、
//     softmax_s0_fsm(行 / 通道组计数,出循环标志)、softmax_s0_cal(按行保存运行中的最大值)。
//
//   输入:original_dat_vld / original_dat(来自 softmax_dat2buf,已掩码;只在 stage0_working 时被采用)。
//   流程:比较树(LOG2_TOUT 拍)→ softmax_s0_cal:跨通道组保留每行的最大值,最后一个通道组时(再 1 拍)给出这一行的最终值
//         → 写进 max_dat 的第 w_cnt 项(w_cnt 按到达顺序数行)。最后一行写入的那一拍给 stage0_done。
//   输出:max_dat —— AXI_BURST_LEN_SOFTMAX 项 × 16 位的寄存器组,整组输出,由 softmax_get_exp 按行号取。没有复位。
//         argmax_pack = {行最大值 FP16, 通道号 16 位},每完成一行更新一次,留下的是最后一行的;经 softmax_csr 的状态寄存器 argmax 读出。
// ⚠ 输入口 n、original_dat_addr 没有被读;输出 max_dat_vld(第 i 行的最大值写进 max_dat 的同一个时钟沿,第 i 位置 1,保持一拍)的接收方
//   softmax_get_exp 不读它。参数 log2_AXI_BURST_LEN_SOFTMAX 只用来给 original_dat_addr 定宽。
//   都是有意留着:删掉行为不变,但综合网表会变,拿不到「电路没变」的证明,
//   见 docs/rtl-cleanup/2026-11-18/E-03_Matrix.md 开头。
//=================================================================

module softmax_s0_top
#(
    parameter TOUT                       = 16,                        // 一拍的通道数;例化方显式传(默认值不起作用,档位从顶层来)
    parameter LOG2_TOUT                  = $clog2(TOUT),                 // log2(TOUT),随 TOUT 算出
    parameter AXI_DW                     = `MAX_DAT_DW * TOUT * `Tb,     // 一拍 AXI 数据的位宽 = TOUT 个 FP16
    parameter AXI_BURST_LEN_SOFTMAX      = `AXI_BURST_LEN_SOFTMAX,       // Softmax 一段最多几行,也是按行寄存器组的项数(默认 128)
    parameter COMP_DELAY1                = `COMP_DELAY1,                 // 比较树每级是否打拍的字符串,宏默认每级都打
    parameter MAX_DAT_DW                 = `MAX_DAT_DW,                  // 一个数据元素的位宽(FP16 = 16)
    parameter log2_AXI_BURST_LEN_SOFTMAX = `log2_AXI_BURST_LEN_SOFTMAX,  // 只用来给 original_dat_addr 定宽
    parameter log2_Matrix_ch             = `log2_Matrix_ch,              // 通道数字段的位宽,宏 log2_Matrix_ch(16)
    parameter log2_Matrix_pixel          = `log2_Matrix_pixel            // 行数 / 像素数字段的位宽,宏 log2_Matrix_pixel(16)
)
(
    input                                             clk,                // 时钟
    input                                             rst_n,              // 复位,低有效
    input                                             stage0_start,       // 一拍:= 本段 start
    output reg                                        stage0_working,     // 电平:start 置 1,stage0_done 清 0
    output                                            stage0_done,        // 一拍:最后一行的最大值写入

    input      [log2_Matrix_ch-LOG2_TOUT:0]           n_groups,     // 通道组数
    input      [log2_Matrix_pixel-1:0]                seg_m,               // 本段行数
    input      [log2_Matrix_ch-1:0]                   n,              // 没有被读,有意留着,见文件头

    input      [AXI_DW-1:0]                           original_dat,       // 掩码后的 TOUT 个 FP16;stage0_working 时才采用
    input                                             original_dat_vld,   // 与 stage0_working 相与后使用
    input      [log2_AXI_BURST_LEN_SOFTMAX-1:0]       original_dat_addr,  // 没有被读,有意留着,见文件头

    output reg [MAX_DAT_DW*AXI_BURST_LEN_SOFTMAX-1:0] max_dat,            // 第 i 个 16 位 = 段内第 i 行的最大值(FP16),无复位
    output reg [AXI_BURST_LEN_SOFTMAX-1:0]            max_dat_vld,        // 第 i 位:第 i 行写入那拍为 1;没有读者,有意留着

    output reg [31:0]                                 argmax_pack         // 行 argmax:最后完成行的 {maxFP16,argmax16}(CSR 读)
);
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        stage0_working <= 1'b0;
    else
        if (stage0_start)
            stage0_working <= 1'b1;
        else
            if (stage0_done)
                stage0_working <= 1'b0;

/////////////////////////////////////
wire [MAX_DAT_DW*TOUT-1:0] dat_in_gated = stage0_working ? original_dat : 0;
wire [MAX_DAT_DW-1:0]      max_dat_now;
wire [LOG2_TOUT-1:0]       lane_arg_now;  // 拍内 argmax(比较树同级缓冲,与 o_dat 天然同拍)
common_fp_fp16_argmax_tree#
(.IN_DATA_WIDTH(MAX_DAT_DW), .OUT_DATA_WIDTH(MAX_DAT_DW), .NUM(TOUT), .log2_NUM(LOG2_TOUT), .DELAY(COMP_DELAY1))u_argmax
(
    .clk    (clk),
    .rst_n  (rst_n),
    .i_dat  (dat_in_gated),
    .o_dat  (max_dat_now),
    .argmax (lane_arg_now)
);

wire max_dat_now_vld;
common_misc_vld_shift #
(
   .DATA_WIDTH (1),
   .DEPTH      (LOG2_TOUT)
)u_vld_shift
(
   .clk      (clk),
   .rst_n    (rst_n),
   .data_in  (original_dat_vld & stage0_working),
   .data_out (max_dat_now_vld)
);

wire row_loop_end;
wire CH_acc_max_now;
wire last_loop_end;
softmax_s0_fsm #(.TOUT(TOUT), .log2_Matrix_ch(log2_Matrix_ch), .log2_Matrix_pixel(log2_Matrix_pixel)) u_s0_fsm
(
    .clk                    (clk),
    .rst_n                  (rst_n),

    .w                      (seg_m),
    .n_groups            (n_groups),

    .dat_in_vld             (max_dat_now_vld),
    .row_loop_end        (row_loop_end),
    .CH_acc_max_now         (CH_acc_max_now),
    .last_loop_end (last_loop_end)
);

//////////////////////////////////////////
wire                  pixel_max_dat_vld;
wire [MAX_DAT_DW-1:0] pixel_max_dat;
wire [15:0]           pixel_argmax;  // R1
softmax_s0_cal #(.TOUT(TOUT), .AXI_BURST_LEN_SOFTMAX(AXI_BURST_LEN_SOFTMAX), .MAX_DAT_DW(MAX_DAT_DW)) u_s0_cal
(
    .clk                      (clk),
    .rst_n                    (rst_n),
    .dat_vld_i                (max_dat_now_vld),
    .row_loop_end_i        (row_loop_end),
    .CH_acc_max_now_i         (CH_acc_max_now),
    .last_loop_end_i (last_loop_end),
    .dat_i                    (max_dat_now),
    .lane_arg_i               (lane_arg_now),

    .max_out_dat_vld          (pixel_max_dat_vld),
    .max_out_dat              (pixel_max_dat),
    .argmax_out               (pixel_argmax)
);
// 行 argmax:锁存"最后完成行"的 {max, argmax}。lm_head 用法 seg_m=1 → 就是该行结果;
//   attention(w>1)从不读此寄存器,值为最末行,无碍。op done 后静止 → CSR 跨域读安全。
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        argmax_pack <= 32'd0;
    else
        if (pixel_max_dat_vld)
            argmax_pack <= {pixel_max_dat, pixel_argmax};

reg  [log2_Matrix_pixel-1:0] w_cnt;
wire                         w_cnt_will_update_now = pixel_max_dat_vld;
wire                         w_cnt_is_max_now = (w_cnt == seg_m - 1);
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

assign stage0_done = w_cnt_will_update_now & w_cnt_is_max_now;


genvar i;
generate
    for (i = 0; i < AXI_BURST_LEN_SOFTMAX; i = i + 1) begin : w_index

        always @(posedge clk) begin
            if (pixel_max_dat_vld && (w_cnt == i))
                max_dat[MAX_DAT_DW*i +: MAX_DAT_DW] <= pixel_max_dat;
        end

        always @(posedge clk or negedge rst_n) begin
            if (~rst_n)
                max_dat_vld[i] <= 1'b0;
            else
                max_dat_vld[i] <= pixel_max_dat_vld && (w_cnt == i);
        end

    end
endgenerate

endmodule
