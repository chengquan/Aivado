`include "MATRIX_defines.vh"

//=================================================================
// gemm_two_col_mac —— 两个输出通道的点积:同一行激活 dat 分别与 wt0、wt1 做 TOUT 路 FP16×FP16 乘加。
//   上级:gemm_group_col_mac。下级:common_fp_fp16fp16_mac_top u0 / u1。
//   主要参数:TOUT(点积长度)。
//   结构同 ops/conv/core/conv_core_col_pair.v,区别是乘加核用 common_fp_fp16fp16_mac_top(conv 那份的 FP 档用带 scale 输入的 common_fp_fpcint_mac_top)。
//   dat_o = {u1 的结果, u0 的结果},各 MAX_FP_DW 位。乘加核的 vld_i 接常数 1、vld_o 不接:对齐全靠上层的固定延迟。
//=================================================================
module gemm_two_col_mac
#(
    parameter TOUT        = 16,        // 一拍的通道数;例化方显式传(默认值不起作用,档位从顶层来)
    parameter S_TIN       = TOUT,         // 输入并行度,恒 = TOUT(matrix 没有独立的 Tin)
    parameter MAX_DAT_DW  = `MAX_DAT_DW,  // 一个数据元素的位宽(FP16 = 16)
    parameter MAX_FP_DW   = `MAX_FP_DW,   // 阵列点积与累加用的浮点位宽(FP20 = 20)
    parameter s_MAX_WT_DW = `s_MAX_WT_DW  // 一个权重元素的位宽(FP16 = 16)
)
(
    input                          clk,    // 时钟
    input                          rst_n,  // 复位,低有效
    input  [S_TIN*MAX_DAT_DW-1:0]  dat,    // TOUT 个 FP16 激活,两路点积共用
    input  [S_TIN*s_MAX_WT_DW-1:0] wt0,    // 第 0 路的 TOUT 个 FP16 权重
    input  [S_TIN*s_MAX_WT_DW-1:0] wt1,    // 第 1 路的 TOUT 个 FP16 权重
    output [MAX_FP_DW*2-1:0]       dat_o   // {第 1 路点积, 第 0 路点积},各 MAX_FP_DW 位 FP20,组合直通 u1 / u0 的输出
);



common_fp_fp16fp16_mac_top #(
    .TOUT (TOUT)
) u0
(
    .clk         (clk),
    .rst_n       (rst_n),

    .a_i         (dat),  // FP16
    .b_i         (wt0),  // FP16
    .vld_i       (1'b1),

    .vld_o       (),
    .overflow_o  (),
    .underflow_o (),
    .out_o       (dat_o[MAX_FP_DW*1-1:0])
);

common_fp_fp16fp16_mac_top #(
    .TOUT (TOUT)
) u1
(
    .clk         (clk),
    .rst_n       (rst_n),

    .a_i         (dat),  // FP16
    .b_i         (wt1),  // FP16
    .vld_i       (1'b1),

    .vld_o       (),
    .overflow_o  (),
    .underflow_o (),
    .out_o       (dat_o[MAX_FP_DW*2-1:MAX_FP_DW])
);

endmodule
