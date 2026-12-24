`include "MATRIX_defines.vh"
//=================================================================
// softmax_s0_cal —— 按行保存「到当前通道组为止的最大值」(FP16)及其通道号,最后一个通道组时给出每行的最终结果。
//   与 softmax_s1_cal.v 等累加器是同一个骨架,只是把加法换成了比较。
//   谁例化它:softmax_s0_top(实例名 u_s0_cal)。它例化:common_fp_fp16_argmax_comb(u_comp,只用它的数值输出)。
//
//   输入:dat_vld_i / dat_i(这一拍 TOUT 路里的最大值)/ lane_arg_i(它是拍内的第几路)+ 三个循环标志(见 softmax_s0_fsm.v)。
//   tp_memory[addr] 存每行运行中的最大值,tp_argidx[addr] 存它的全局通道号;addr 每来一拍加 1,一个通道组扫完回 0。
//   load_new_data = 1 表示正在扫第一个通道组:旧值用 16'hFBFF(FP16 最负的有限值)代替。
//   输出:max_out_dat_vld(上一拍是最后一个通道组的有效拍)+ max_out_dat / argmax_out,比输入晚 1 拍。
//   全局通道号 = {通道组号 ch_grp, lane_arg_i}(即 组号 × TOUT + 路号),16 位(ch_grp 是 16 − log2 TOUT 位)。
//=================================================================

module softmax_s0_cal
#(
    parameter TOUT                  = 16,                   // 一拍的通道数;例化方显式传(默认值不起作用,档位从顶层来)
    parameter LOG2_TOUT             = $clog2(TOUT),            // log2(TOUT),随 TOUT 算出
    parameter AXI_BURST_LEN_SOFTMAX = `AXI_BURST_LEN_SOFTMAX,  // Softmax 一段最多几行,也是按行寄存器组的项数(默认 128)
    parameter MAX_DAT_DW            = `MAX_DAT_DW              // 一个数据元素的位宽(FP16 = 16)
)
(
    input                       clk,                       // 时钟
    input                       rst_n,                     // 复位,低有效

    input                       dat_vld_i,                 // 有效:这一拍的输入数据参与求最大值
    input                       row_loop_end_i,         // 与 dat_vld_i 同拍:一个通道组扫完,addr 回 0
    input                       CH_acc_max_now_i,          // 电平:当前是最后一个通道组,这些拍出结果
    input                       last_loop_end_i,  // 与 dat_vld_i 同拍:整段最后一拍,下一拍从 0 起头
    input      [MAX_DAT_DW-1:0] dat_i,                     // 这一拍 TOUT 路里的最大值(FP16)
    input      [LOG2_TOUT-1:0]  lane_arg_i,                // 本拍 TOUT 路内的 argmax(与 dat_i 同拍对齐)

    output reg                  max_out_dat_vld,           // 只在最后一个通道组的拍有效,比输入晚 1 拍
    output reg [MAX_DAT_DW-1:0] max_out_dat,               // 这一行的最大值(FP16);每拍都更新,只在 vld 时有意义
    output reg [15:0]           argmax_out                 // 行 argmax:行最大值的全局通道号(与 max_out_dat 同拍)
);

reg [MAX_DAT_DW-1:0] tp_memory[AXI_BURST_LEN_SOFTMAX-1:0];
// ⚠ addr 声明成了 AXI_BURST_LEN_SOFTMAX(默认 128)位宽 —— 看起来是把 $clog2(深度) 写成了深度本身
//   (同骨架的 chpool_mean_acc.v / ln_mean_acc.v 写的是 $clog2(DEPTH))。它只数到 行数 - 1,功能不受影响,只是计数器过宽。未改。
reg [AXI_BURST_LEN_SOFTMAX-1:0] addr;
reg                             load_new_data;

always @(posedge clk or negedge rst_n)
    if (~rst_n)
        load_new_data <= 1'b1;
    else
        if (last_loop_end_i & dat_vld_i)
            load_new_data <= 1'b1;
        else
            if (row_loop_end_i & dat_vld_i)
                load_new_data <= 1'b0;

always @(posedge clk or negedge rst_n)
    if (~rst_n)
        addr <= 'd0;
    else
        if (row_loop_end_i & dat_vld_i)
            addr <= 'd0;
        else
            if (dat_vld_i)
                addr <= addr + 'd1;

wire [MAX_DAT_DW-1:0] dat_compare_in_0 = load_new_data ? 16'b1_11110_1111111111 : tp_memory[addr][MAX_DAT_DW*1-1:0];
wire [MAX_DAT_DW-1:0] dat_compare_in_1 = dat_i;
wire [MAX_DAT_DW-1:0] dat_compare_out;

common_fp_fp16_argmax_comb#(.NUM(1 << MAX_DAT_DW)) u_comp
(
    .A   (dat_compare_in_0),  // FP16
    .B   (dat_compare_in_1),  // FP16
    .out (dat_compare_out)    // FP16 larger one
);


always @(posedge clk)
    if (dat_vld_i) tp_memory[addr] <= dat_compare_out;


always @(posedge clk)
    max_out_dat <= dat_compare_out;

always @(posedge clk or negedge rst_n)
    if (~rst_n)
        max_out_dat_vld <= 0;
    else
        max_out_dat_vld <= dat_vld_i & CH_acc_max_now_i;

// ======= R1 argmax 观察链(纯旁路,不碰 softmax 数值路)=======
//   与 tp_memory(每行运行中最大值)平行:tp_argidx 存"该最大值的全局通道号"。
//   赢家判定用单调键(FP16→可比 u16,正数^0x8000/负数^0xFFFF,与固件 argmax_logits 同法,
//   严格 > = 平局保旧 = 与 CPU 扫描先到先得语义一致);load_new_data(行首个 ch 组)无条件收新。
//   模型和定理在 formal/AivadoFormal/SmArgmax.lean,读槽 22 的对拍在 formal/cosim/run_softmax.sh
//   (每次 op 结束后读一次,和模型逐位比;集合 4 是固件 hw_argmax_logits 的形状,集合 5 专门放并列的最大值):
//   · 通道组【之间】是「先到先得」:读出来的通道号落在最早取到最大键的那个通道组里(sm_arg_first_group)。
//   · 通道组【里面】:比较单元在两个输入逐位相同时选索引小的(Lean 台账第 21 处),并列的最大值给最小的那一路,
//     和 CPU 从头扫、严格大于才换的结果一样(arg_tie_examples;不这样选时胜者由比较树的接法定,和位置无关,见 arg_tie_examples_old)。
// 通道组号的位宽 = 16 − log2(TOUT),拼上拍内路号正好 16 位,通道号能到 65535。
//   位宽必须随 TOUT 变:固定 12 位时 Tout 8 只能数到 4096 组 = 32768 个通道,再往后通道号绕回
//   (Softmax 换档对拍的集合 4 在 Tout 8 上覆盖)。
localparam GRP_W = 16 - LOG2_TOUT;
reg [15:0]      tp_argidx[AXI_BURST_LEN_SOFTMAX-1:0];
reg [GRP_W-1:0] ch_grp;  // 当前 ch 组号
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        ch_grp <= 'd0;
    else
        if (dat_vld_i & last_loop_end_i)
            ch_grp <= 'd0;
        else
            if (dat_vld_i & row_loop_end_i)
                ch_grp <= ch_grp + 'd1;
wire [15:0] key_old = {dat_compare_in_0[15] ? ~dat_compare_in_0 : (dat_compare_in_0 ^ 16'h8000)};
wire [15:0] key_new = {dat_i[15] ? ~dat_i : (dat_i ^ 16'h8000)};
wire        new_wins = load_new_data | (key_new > key_old);
wire [15:0] cur_gidx = {ch_grp, lane_arg_i};  // 全局通道号 = ch组 × TOUT + 拍内路号(TOUT 是 2 的幂,位拼就是乘加),取 16 位
always @(posedge clk)
    if (dat_vld_i) tp_argidx[addr] <= new_wins ? cur_gidx : tp_argidx[addr];
always @(posedge clk)
    argmax_out <= new_wins ? cur_gidx : tp_argidx[addr]; // 与 max_out_dat 同拍(都吃本拍比较结果)

//////////////////////////////////////////

endmodule
