`include "CONV_defines.vh"
//=================================================================
// conv_core_col_pair —— 两路点积:同一个激活向量 dat(TIN 个)分别乘 wt0、wt1,各出一个 PSUM_DW 位的结果。
//   被 conv_core_col_group 例化;按 PREC 例化两个点积单元(实例 u0、u1):
//     INT8 档      common_core_mac_int8(common/core/):INT8 × INT8 整数点积,结果是 16 + log2(TIN) 位有符号部分和;
//     FP16_INT4 档 common_fp_fpcint_mac_top(common/fp/FPCINT_mac):FP16 × INT4 点积,结果是 FP20。
//                  它的 wt_scale_i 写死成 16'h3c00(FP16 的 1.0)—— 本算子不做权重缩放,溢出标志不接。
//   两种核的总延迟相同:INT8 核的 TARGET_DELAY 就是按 FP 核的流水级数(1 + 2 + log2(TIN) + 1 + 2)配的,
//   所以 conv_core_top 的 MAC_LATENCY 对两档是同一个式子。核的 vld_i 接常数 1、vld_o 不接:上层用延迟线对齐控制位。
//   ⚠ FP 核的流水级数由 common/TOP_defines.vh 的 Mode_*_delay* 决定(核自己 include 那个头),不在本文件。
//=================================================================
module conv_core_col_pair
#(
    parameter PREC    = "INT8",            // 档:"INT8" 或 "FP16_INT4"
    parameter TIN     = 16,               // 输入通道并行度(一路点积的长度)
    parameter DAT_DW  = 8,                // 激活位宽:INT8 档 8,FP 档 16
    parameter WT_DW   = 8,                // 权重位宽:INT8 档 8,FP 档 4
    parameter PSUM_DW = 16 + $clog2(TIN)  // 一路结果的位宽:INT8 档 16 + log2(TIN),FP 档 20
)
(
    input                   clk,    // 时钟
    input                   rst_n,  // 复位,低有效
    input  [TIN*DAT_DW-1:0] dat,    // TIN 个激活,两路点积共用
    input  [TIN*WT_DW-1:0]  wt0,    // 第 0 路的 TIN 个权重
    input  [TIN*WT_DW-1:0]  wt1,    // 第 1 路的 TIN 个权重
    output [PSUM_DW*2-1:0]  dat_o   // {第 1 路结果, 第 0 路结果},各 PSUM_DW 位,组合直通 u1 / u0 的输出
);

generate
if (PREC == "INT8") begin : g_i8
    common_core_mac_int8 #
    (
        .A_SLOT       (DAT_DW),
        .B_SLOT       (WT_DW),
        .B_DW         (WT_DW),     // INT4 权重档:4 位,乘法前符号扩展
        .MAC_DW       (`I8_MAC_DW),
        .TIN          (TIN),
        .TARGET_DELAY (1 + 2 + $clog2(TIN) + 1 + 2)  // 与 FP 核的总延迟对齐(见文件头)
    ) u0
    (
        .clk   (clk),
        .rst_n (rst_n),
        .a_i   (dat),
        .b_i   (wt0),
        .vld_i (1'b1),
        .out_o (dat_o[PSUM_DW*1-1:0])
    );

    common_core_mac_int8 #
    (
        .A_SLOT       (DAT_DW),
        .B_SLOT       (WT_DW),
        .B_DW         (WT_DW),
        .MAC_DW       (`I8_MAC_DW),
        .TIN          (TIN),
        .TARGET_DELAY (1 + 2 + $clog2(TIN) + 1 + 2)
    ) u1
    (
        .clk   (clk),
        .rst_n (rst_n),
        .a_i   (dat),
        .b_i   (wt1),
        .vld_i (1'b1),
        .out_o (dat_o[PSUM_DW*2-1:PSUM_DW])
    );
end else begin : g_fp
    common_fp_fpcint_mac_top #(.TIN(TIN)) u0
    (
        .clk        (clk),
        .rst_n      (rst_n),
        .a_i        (dat),       // FP16
        .b_i        (wt0),       // INT4
        .wt_scale_i (16'h3c00),  // FP16 的 1.0
        .vld_i      (1'b1),
        .out_o      (dat_o[PSUM_DW*1-1:0])
    );

    common_fp_fpcint_mac_top #(.TIN(TIN)) u1
    (
        .clk        (clk),
        .rst_n      (rst_n),
        .a_i        (dat),
        .b_i        (wt1),
        .wt_scale_i (16'h3c00),
        .vld_i      (1'b1),
        .out_o      (dat_o[PSUM_DW*2-1:PSUM_DW])
    );
end
endgenerate

endmodule
