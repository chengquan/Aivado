`include "CONV_defines.vh"
//=================================================================
// conv_core_col_group —— 一个列组:TN/2 个 conv_core_col_pair(共 TN 路点积),共用同一个激活向量。
//   被 conv_core_array 例化。left_dat_in 寄存一拍后从 right_dat_out 传给下一个列组。
//   down_dat_out:TN 个点积(INT8 档整数部分和,FP 档 FP20),延迟 = MAC 核延迟。没有 vld,没有反压。
//   (generate 标签叫 cacc,里面是乘法阵列,不是累加器。)
//=================================================================
module conv_core_col_group #
(
    parameter PREC    = "INT8",           // 档,传给 conv_core_col_pair
    parameter TN      = (8 / 2),          // 一个列组的路数 = TOUT/2(须是偶数,两路一个 conv_core_col_pair)
    parameter TIN     = 16,               // 输入通道并行度(conv_top 传)
    parameter WT_DW   = 8,                // 权重位宽:INT8 档 8,FP 档 4
    parameter DAT_DW  = 8,                // 激活位宽:INT8 档 8,FP 档 16
    parameter PSUM_DW = 16 + $clog2(TIN)  // 一个点积的位宽:INT8 档 16 + log2(TIN),FP 档 20
)
(
    input                           clk,            // 时钟
    input                           rst_n,          // 复位,低有效

    input      [(TIN*WT_DW)*TN-1:0] wt,             // TN 路的权重,第 m 路的 TIN 个 INT8 在第 m 段
    input      [TIN*DAT_DW-1:0]     left_dat_in,    // TIN 个激活,本列组 TN 路共用
    output reg [TIN*DAT_DW-1:0]     right_dat_out,  // left_dat_in 寄存一拍,给下一个列组
    output     [PSUM_DW*TN-1:0]     down_dat_out    // TN 个有符号部分和,第 m 路在第 m 段,各 PSUM_DW 位

);

genvar n;
generate
    for (n = 0; n < TN / 2; n = n + 1)
    begin:cacc
        conv_core_col_pair #(.PREC(PREC), .TIN(TIN), .DAT_DW(DAT_DW), .WT_DW(WT_DW), .PSUM_DW(PSUM_DW)) u_two_col_mac
        (
            .clk   (clk),
            .rst_n (rst_n),

            .dat   (left_dat_in),
            .wt0   (wt[(n*2+1)*(TIN*WT_DW)-1:((TIN*WT_DW)*(2*n))]),
            .wt1   (wt[(n*2+2)*(TIN*WT_DW)-1:((TIN*WT_DW)*(2*n+1))]),
            .dat_o (down_dat_out[n*PSUM_DW*2+:PSUM_DW*2])
        );
    end
endgenerate

always @(posedge clk or negedge rst_n)
    if (~rst_n)
        right_dat_out <= 0;
    else
        right_dat_out <= left_dat_in;

endmodule
