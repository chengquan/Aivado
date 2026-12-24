`include "MATRIX_defines.vh"

//=================================================================
// gemm_systolic_top —— 矩阵乘的计算段:脉动阵列(gemm_systolic_control)+ 跨 k 组累加与缩放(gemm_mac_acc)。
//   上级:gemm_top(实例 u_systolic_top)。
//   下级:common_misc_vld_shift u_side_delay(控制旁带延 S_MAC_LATENCY 拍)、gemm_systolic_control u_systolic_control、
//         gemm_mac_acc u_mac_acc。
//   主要参数:TOUT(阵列边长)、S_TN(一组的输出列数)、S_MAC_LATENCY(阵列数据通路的固定延迟,由前几个参数推出)。
//
//   输入(来自 BUF / FSM,无反压):dat_vld + dat(A 的一行的一个 k 组)及同拍的旁带 k_last、pass_first / pass_last、tile_last;
//     wt_vld + wt(B 的一行)+ wt_row(块内行号)。
//   输出:mac_out_vld + mac_out(C 的一行的 TOUT 列,FP16),无反压。
//   延迟:dat_vld 及旁带先延 S_MAC_LATENCY = (S_LOG2_TIN+2) + s_DSP_Delay + TOUT/S_TN 拍进累加级,累加级再 3 拍出 vld。
//     阵列数据通路的寄存级数必须正好等于 S_MAC_LATENCY;cosim 监视器(lean_mvm_monitor A4 / B1)逐拍核对。
//   宏 MAC_UTIL_PROBE / MVM_PROBE:仿真用的统计与打印,不影响逻辑。
//=================================================================
module gemm_systolic_top
#(
    parameter TOUT             = 16,                                                 // 阵列边长;例化方显式传(默认值不起作用,档位从顶层来)
    parameter LOG2_TOUT        = $clog2(TOUT),                                          // log2(TOUT)
    parameter S_TIN            = TOUT,                                                  // 输入并行度,恒 = TOUT
    parameter S_LOG2_TIN       = $clog2(S_TIN),                                         // log2(S_TIN)
    parameter S_TN             = (TOUT / 2),                                            // 一个 gemm_group_col_mac 的输出列数 = TOUT/2,阵列恒 2 组
    parameter S_SYSTOLIC_DELAY = (TOUT / S_TN),                                         // 列组个数(恒 2),阵列输出对齐补的拍数
    parameter S_ADD_TREE_DELAY = (S_LOG2_TIN + 2),                                      // 乘加核 common_fp_fp16fp16_mac_top 的拍数 = log2(S_TIN)+2
    parameter S_MAC_LATENCY    = (S_ADD_TREE_DELAY + `s_DSP_Delay + S_SYSTOLIC_DELAY),  // 进阵列到点积出来的拍数(Tout16 = 9),旁带按它延迟
    parameter MAX_BN_DW        = `MAX_BN_DW,                                            // 输出每列的位宽(FP16 = 16)
    parameter MAX_DAT_DW       = `MAX_DAT_DW,                                           // 一个数据元素的位宽(FP16 = 16)
    parameter MAX_FP_DW        = `MAX_FP_DW,                                            // 阵列点积与累加用的浮点位宽(FP20 = 20)
    parameter s_MAX_WT_DW      = `s_MAX_WT_DW,                                          // 一个权重元素的位宽(FP16 = 16)
    parameter GEMM_WT_RD_DW    = 0                                                    // 两行(2 × Tout × 16 位):宽装载时一拍装两行权重(wt、wt2)
)
(
    input                          clk,          // 时钟
    input                          rst_n,        // 复位,低有效
    input  [MAX_FP_DW-1:0]         out_scale,   // 乘在每个输出上的 FP20 系数(gemm 的 SCALE 寄存器)
    input                          abt_mode,     // 1 = TRP 权重(BUF 一行 = B 的一列)
    input                          aw_mode,     // 1 = F2W 权重(BUF 一行 = B 的一行)

    // A 的一行(来自 BUF;旁带来自 gemm_fsm_dat,已与 dat 对齐)
    input                          dat_vld,      // dat 有效
    input  [S_TIN*MAX_DAT_DW-1:0]  dat,          // A 的一行的一个 k 组:TOUT 个 FP16
    input                          k_last,       // 这一行属于最后一个 k 组
    input                          pass_first,   // 一遍的第一行
    input                          pass_last,    // 一遍的最后一行
    input                          tile_last,    // m 块最后一遍的最后一行

    // B 的一行(来自 BUF;wt_row 来自 gemm_fsm_wt,已对齐)
    input                          wt_vld,       // wt 有效
    input  [S_TIN*s_MAX_WT_DW-1:0] wt,           // WT BUF 的一行:TOUT 个 FP16
    input  [LOG2_TOUT-1:0]         wt_row,       // 块内第几行
    input  [S_TIN*s_MAX_WT_DW-1:0] wt2,          // 宽装载时同拍的下一行(块内第 wt_row+1 行)
    input                          wt_wide,      // 1 = 宽装载:wt 是第 wt_row 行、wt2 是第 wt_row+1 行

    output                         mac_out_vld,  // 一拍结果有效:只在最后一个 k 组那一遍为 1
    output [MAX_BN_DW*TOUT-1:0]    mac_out       // C 的一行的 TOUT 列,FP16(和 × out_scale),第 0 列在低位
);

`ifdef MAC_UTIL_PROBE
// 仿真用的阵列利用率统计(只在定义 MAC_UTIL_PROBE 时编进来):dat_vld 是喂进阵列的有效拍,
//   忙拍 / 总拍 = 阵列真正在算的比例。
integer mac_busy = 0, mac_total = 0;
reg probe_run = 0;
always @(posedge clk) begin
    if (dat_vld) probe_run <= 1'b1;
    if (probe_run) begin
        mac_total = mac_total + 1;
        if (dat_vld) mac_busy = mac_busy + 1;
    end
end
final $display("[MAC_UTIL] busy=%0d total=%0d  利用率=%0d%%",
               mac_busy, mac_total, (mac_total > 0) ? (mac_busy * 100 / mac_total) : 0);
`endif

// 旁带跟着数据过阵列:延 S_MAC_LATENCY 拍,与点积同拍进累加级
wire acc_dat_vld;
wire acc_k_last;
wire acc_pass_last;
wire acc_tile_last;
common_misc_vld_shift #
(
    .DATA_WIDTH (4),
    .DEPTH      (S_MAC_LATENCY)
) u_side_delay
(
    .clk      (clk),
    .rst_n    (rst_n),
    .data_in  ({dat_vld,     k_last,     pass_last,     tile_last}),
    .data_out ({acc_dat_vld, acc_k_last, acc_pass_last, acc_tile_last})
);

wire [TOUT*MAX_FP_DW-1:0] dot;  // TOUT 个 FP20 点积,没有 vld(由上面的延迟链给)

gemm_systolic_control #(
    .TOUT        (TOUT),
    .MAX_DAT_DW  (MAX_DAT_DW),
    .MAX_FP_DW   (MAX_FP_DW),
    .s_MAX_WT_DW (s_MAX_WT_DW),
    .GEMM_WT_RD_DW (GEMM_WT_RD_DW)
) u_systolic_control
(
    .clk        (clk),
    .rst_n      (rst_n),
    .abt_mode   (abt_mode),
    .aw_mode   (aw_mode),
    .dat_vld    (dat_vld),
    .dat        (dat),
    .pass_first (pass_first),
    .wt_vld     (wt_vld),
    .wt2        (wt2),
    .wt_wide    (wt_wide),
    .wt         (wt),
    .wt_row     (wt_row),
    .dat_o      (dot)
);

gemm_mac_acc #(
    .TOUT      (TOUT),
    .MAX_BN_DW (MAX_BN_DW),
    .MAX_FP_DW (MAX_FP_DW)
) u_mac_acc
(
    .clk         (clk),
    .rst_n       (rst_n),
    .out_scale  (out_scale),
    .dat_vld_i   (acc_dat_vld),
    .pass_last_i (acc_pass_last),
    .k_last_i    (acc_k_last),
    .tile_last_i (acc_tile_last),
    .dat_i       (dot),
    .acc_out_vld (mac_out_vld),
    .acc_out     (mac_out)
);

`ifdef MVM_PROBE
always @(posedge clk) begin
    if (dat_vld) $display("[mvm-dat] dat=%h", dat);
    if (wt_vld)  $display("[mvm-wt] wt_row=%0d wt=%h", wt_row, wt);
end
`endif

endmodule
