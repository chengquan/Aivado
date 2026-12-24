`include "MATRIX_defines.vh"

//=================================================================
// gemm_group_col_mac —— 阵列的一组:S_TN 个输出通道(S_TN/2 个 gemm_two_col_mac)共用同一行激活。
//   上级:gemm_systolic_control。下级:gemm_two_col_mac ×(S_TN/2)(generate 块 cacc)。
//   主要参数:TOUT(点积长度)、S_TN(本组的输出通道数,须为偶数)。
//   对应 conv 的 ops/conv/core/conv_core_col_group.v,逻辑相同(这里没有 scale 和 vld 输入)。
//   left_dat_in 寄存一拍后从 right_dat_out 传给右边下一组;down_dat_out = 本组 S_TN 个 FP20 点积。没有 vld、没有反压。
//=================================================================
module gemm_group_col_mac
#(
    parameter TOUT        = 16,        // 一拍的通道数;例化方显式传(默认值不起作用,档位从顶层来)
    parameter S_TIN       = TOUT,         // 输入并行度,恒 = TOUT(matrix 没有独立的 Tin)
    parameter S_TN        = (TOUT / 2),   // 一个 gemm_group_col_mac 的输出通道数 = TOUT/2,阵列恒 2 组
    parameter MAX_DAT_DW  = `MAX_DAT_DW,  // 一个数据元素的位宽(FP16 = 16)
    parameter MAX_FP_DW   = `MAX_FP_DW,   // 阵列点积与累加用的浮点位宽(FP20 = 20)
    parameter s_MAX_WT_DW = `s_MAX_WT_DW  // 一个权重元素的位宽(FP16 = 16)
)
(
    input                                     clk,            // 时钟
    input                                     rst_n,          // 复位,低有效

    input      [(S_TIN*s_MAX_WT_DW)*S_TN-1:0] wt,             // S_TN 路的权重,第 m 路(一个输出通道)的 TOUT 个 FP16 在第 m 段
    input      [S_TIN*MAX_DAT_DW-1:0]         left_dat_in,    // TOUT 个 FP16 激活,本组 S_TN 路共用
    output reg [S_TIN*MAX_DAT_DW-1:0]         right_dat_out,  // left_dat_in 寄存一拍,给下一组
    output     [MAX_FP_DW*S_TN-1:0]           down_dat_out    // S_TN 个 FP20 点积,第 m 路在第 m 段,各 MAX_FP_DW 位

);

genvar n;
generate
    for (n = 0; n < S_TN / 2; n = n + 1)
    begin:cacc
        gemm_two_col_mac #(
            .TOUT        (TOUT),
            .MAX_DAT_DW  (MAX_DAT_DW),
            .MAX_FP_DW   (MAX_FP_DW),
            .s_MAX_WT_DW (s_MAX_WT_DW)
        ) u_two_col_mac

        (
            .clk   (clk),
            .rst_n (rst_n),

            .dat   (left_dat_in),
            .wt0   (wt[(n*2+1)*(S_TIN*s_MAX_WT_DW)-1:((S_TIN*s_MAX_WT_DW)*(2*n))]),
            .wt1   (wt[(n*2+2)*(S_TIN*s_MAX_WT_DW)-1:((S_TIN*s_MAX_WT_DW)*(2*n+1))]),
            .dat_o (down_dat_out[n*MAX_FP_DW*2+:MAX_FP_DW*2])
        );
    end
endgenerate

always @(posedge clk or negedge rst_n)
    if (~rst_n)
        right_dat_out <= 0;
    else
        right_dat_out <= left_dat_in;

endmodule
