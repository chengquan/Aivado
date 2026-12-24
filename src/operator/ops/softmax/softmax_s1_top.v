`include "MATRIX_defines.vh"
//=================================================================
// softmax_s1_top —— Softmax 的第 1 趟:求每一行的 1/Σexp,存成 one_div_exp_sum[r]。
//   谁例化它:softmax_top(u_s1_top)。
//   它例化:common_fp_fp20_tout_acc(一拍内 TOUT 路求和)、softmax_s1_fsm(循环标志)、softmax_s1_cal(按行跨通道组累加)、
//     common_fp_appx_fp20multfp20_out_fp20(u_mul)、ln_fp20_recip_sqrt(u_rsqrt;文件在 LN/stage1/ 下)、common_misc_vld_shift(u_start_shift)。
//
//   输入:exp_dat_in_vld / exp_dat_in(来自 softmax_get_exp,TOUT 个 FP20)。
//   流程:拍内求和(LOG2_TOUT 拍)→ 按行累加,最后一个通道组时给出行和 sum(1 拍)
//         → sum²(1 拍)→ 1/sqrt(sum²) = 1/sum(ln_fp20_recip_sqrt,5 拍)→ 写进 one_div_exp_sum 的第 out_cnt 项。
//         valid 用 6(= 1 + 5)拍的移位寄存器对齐;out_cnt 按到达顺序数行。最后一行写入的那一拍给 stage1_done。
//   输出:one_div_exp_sum —— AXI_BURST_LEN_SOFTMAX 项 × 20 位的寄存器组,整组输出,由 softmax_s2_top 按行号取。没有复位。
// ⚠ 输入口 n、exp_dat_in_addr 没有被读;输出 one_div_exp_sum_vld 的接收方 softmax_s2_top 不读它。
//   注意它的条件是 stage1_done && (out_cnt == i),不是「第 i 项写入」—— 只有最后一行那一位会被置 1,没有人依赖它。
//   都是有意留着:删掉行为不变,但综合网表会变,拿不到「电路没变」的证明,
//   见 docs/rtl-cleanup/2026-11-18/E-03_Matrix.md 开头。
//=================================================================

module softmax_s1_top
#(
    parameter TOUT                       = 16,                        // 一拍的通道数;例化方显式传(默认值不起作用,档位从顶层来)
    parameter LOG2_TOUT                  = $clog2(TOUT),                 // log2(TOUT),随 TOUT 算出
    parameter AXI_BURST_LEN_SOFTMAX      = `AXI_BURST_LEN_SOFTMAX,       // Softmax 一段最多几行,也是按行寄存器组的项数(默认 128)
    parameter Softmax_DW                 = `Softmax_DW,                  // exp 与 1/Σ 的位宽(FP20 = 20),宏 Softmax_DW
    parameter log2_AXI_BURST_LEN_SOFTMAX = `log2_AXI_BURST_LEN_SOFTMAX,  // 段内行号的位宽 = log2(AXI_BURST_LEN_SOFTMAX)
    parameter log2_Matrix_ch             = `log2_Matrix_ch,              // 通道数字段的位宽,宏 log2_Matrix_ch(16)
    parameter log2_Matrix_pixel          = `log2_Matrix_pixel            // 行数 / 像素数字段的位宽,宏 log2_Matrix_pixel(16)
)
(
    input                                             clk,                 // 时钟
    input                                             rst_n,               // 复位,低有效

    input                                             stage1_start,        // 一拍:= stage0_done
    output reg                                        stage1_working,      // 电平:start 置 1,stage1_done 清 0
    output                                            stage1_done,         // 一拍:最后一行的 1/Σ 写入

    input      [log2_Matrix_pixel-1:0]                seg_m,                // 本段行数
    input      [log2_Matrix_ch-1:0]                   n,               // 没有被读,有意留着,见文件头
    input      [log2_Matrix_ch-LOG2_TOUT:0]           n_groups,      // 通道组数

    input      [Softmax_DW*TOUT-1:0]                  exp_dat_in,          // TOUT 个 FP20 exp
    input                                             exp_dat_in_vld,      // 有效:exp_dat_in 这一拍是一组 e^x
    input      [log2_AXI_BURST_LEN_SOFTMAX-1:0]       exp_dat_in_addr,     // 没有被读,有意留着,见文件头

    output reg [Softmax_DW*AXI_BURST_LEN_SOFTMAX-1:0] one_div_exp_sum,     // 第 i 个 20 位 = 段内第 i 行的 1/Σexp(FP20),无复位
    output reg [AXI_BURST_LEN_SOFTMAX-1:0]            one_div_exp_sum_vld  // 只有最后一行那一位会置 1;没有读者,有意留着
);
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        stage1_working <= 1'b0;
    else
        if (stage1_start)
            stage1_working <= 1'b1;
        else
            if (stage1_done)
                stage1_working <= 1'b0;

/////////////// stage1-3: Acc of exp, delay (1+log2_Tout) clk//////////////////////

wire [Softmax_DW-1:0] Tout_exp_sum;
wire                  Tout_exp_sum_vld;
common_fp_fp20_tout_acc#
(
    .EXP_DW (6),
    .MAN_DW (13),
    .TOUT   (TOUT)  // 混合档:matrix=16 时透传,避免按全局8 截一半 exp lane
)u_fp20_tout_acc
(
    .clk   (clk),
    .rst_n (rst_n),
    .vld_i (exp_dat_in_vld),
    .dat_i (exp_dat_in),
    .out   (Tout_exp_sum),
    .vld_o (Tout_exp_sum_vld)
);

wire row_loop_end;
wire CH_acc_max_now;
wire last_loop_end;
softmax_s1_fsm #(.TOUT(TOUT), .log2_Matrix_ch(log2_Matrix_ch), .log2_Matrix_pixel(log2_Matrix_pixel)) u_s1_fsm
(
    .clk                    (clk),
    .rst_n                  (rst_n),

    .w                      (seg_m),
    .n_groups            (n_groups),

    .dat_in_vld             (Tout_exp_sum_vld),
    .row_loop_end        (row_loop_end),
    .CH_acc_max_now         (CH_acc_max_now),
    .last_loop_end (last_loop_end)
);

wire                  pixel_exp_sum_vld;
wire [Softmax_DW-1:0] pixel_exp_sum;
softmax_s1_cal #
(.DAT_WIDTH(Softmax_DW), .PARALLELISM(1), .Max_Pixel_Num(AXI_BURST_LEN_SOFTMAX))u_s1_cal
(
    .clk                      (clk),
    .rst_n                    (rst_n),
    .dat_vld_i                (Tout_exp_sum_vld),
    .row_loop_end_i        (row_loop_end),
    .CH_acc_max_now_i         (CH_acc_max_now),
    .last_loop_end_i (last_loop_end),
    .dat_i                    (Tout_exp_sum),

    .dat_out_vld              (pixel_exp_sum_vld),
    .dat_out                  (pixel_exp_sum)
);

/////////////// stage1-4: sum² (1clk) + 1/sqrt(sum²) (5clk) = 1/sum //////////////////////

wire [Softmax_DW-1:0] pixel_exp_sum_square;
common_fp_appx_fp20multfp20_out_fp20 u_mul(clk, pixel_exp_sum, pixel_exp_sum, pixel_exp_sum_square); // 1clk
wire [Softmax_DW-1:0] pixel_one_div_exp_sum;
wire                  pixel_one_div_exp_sum_vld;
ln_fp20_recip_sqrt u_rsqrt // 5clk
(
    .clk   (clk),
    .rst_n (rst_n),
    .in    (pixel_exp_sum_square),
    .out   (pixel_one_div_exp_sum)
);

common_misc_vld_shift #
(
   .DATA_WIDTH (1),
   .DEPTH      (6)  // 1+5
)u_start_shift
(
   .clk      (clk),
   .rst_n    (rst_n),
   .data_in  (pixel_exp_sum_vld),
   .data_out (pixel_one_div_exp_sum_vld)
);


///////////////////////////////////////////////////////////////
reg  [log2_AXI_BURST_LEN_SOFTMAX-1:0] out_cnt;
wire                                  out_cnt_will_update_now = pixel_one_div_exp_sum_vld;
wire                                  out_cnt_is_max_now = (out_cnt == seg_m - 1);
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        out_cnt <= 0;
    else
        if (out_cnt_will_update_now)
        begin
            if (out_cnt_is_max_now)
                out_cnt <= 0;
            else
                out_cnt <= out_cnt + 1;
        end

assign stage1_done = out_cnt_will_update_now & out_cnt_is_max_now;



genvar i;
generate
    for (i = 0; i < AXI_BURST_LEN_SOFTMAX; i = i + 1) begin : out

        always @(posedge clk) begin
            if (pixel_one_div_exp_sum_vld && (out_cnt == i))
                one_div_exp_sum[Softmax_DW*i +: Softmax_DW] <= pixel_one_div_exp_sum;
        end

        always @(posedge clk or negedge rst_n) begin
            if (~rst_n)
                one_div_exp_sum_vld[i] <= 1'b0;
            else
                one_div_exp_sum_vld[i] <= stage1_done && (out_cnt == i);
        end

    end
endgenerate

endmodule
