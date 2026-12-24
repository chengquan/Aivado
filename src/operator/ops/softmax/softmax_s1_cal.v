`include "MATRIX_defines.vh"
//=================================================================
// softmax_s1_cal —— 按行跨通道组累加 FP20(Σexp),最后一个通道组时给出每行的和。
//   与 LN/stage1/ln_mean_acc.v、ln_variance_acc.v、CH_Pool/chpool_mean_acc.v 是同一个累加骨架(这一份后面不乘 1/N);
//   softmax_s0_cal.v 是它的「取最大值」版。
//   谁例化它:softmax_s1_top(实例名 u_s1_cal,PARALLELISM = 1、DAT_WIDTH = 20)。它例化:common_fp_appx_fp20addfp20_out_fp20_comb。
//
//   输入:dat_vld_i / dat_i(每拍一行的部分和)+ 三个循环标志(见 softmax_s1_fsm.v)。
//   tp_memory[addr] 保存每行到目前为止的和;addr 每来一拍加 1,一个通道组扫完回 0。
//   load_new_data = 1 表示正在扫第一个通道组:用 0 起头,而不是读回上一次留下的旧值。
//   输出:dat_out_vld(上一拍是最后一个通道组的有效拍)+ dat_out,比输入晚 1 拍。
//=================================================================

module softmax_s1_cal #
(
    parameter DAT_WIDTH     = 16,  // 每路位宽,例化时 = 20;加法器是 FP20 的,只能取 20
    parameter PARALLELISM   = 32,  // 并行几路,例化时 = 1(见数组处的 ⚠)
    parameter Max_Pixel_Num = 8    // tp_memory 项数 = 一段最多几行,例化时 = 128
)
(
    input                                  clk,                       // 时钟
    input                                  rst_n,                     // 复位,低有效

    // 每拍一行的部分和(来自 softmax_s1_top 里的 common_fp_fp20_tout_acc)
    input                                  dat_vld_i,
    input                                  row_loop_end_i,         // 与 dat_vld_i 同拍:一个通道组扫完,addr 回 0
    input                                  CH_acc_max_now_i,          // 电平:当前是最后一个通道组,这些拍出结果
    input                                  last_loop_end_i,  // 与 dat_vld_i 同拍:整段最后一拍,下一拍从 0 起头
    input      [DAT_WIDTH*PARALLELISM-1:0] dat_i,                     // PARALLELISM 路 FP20:这一行在当前通道组上的 Σexp

    // dat out
    output reg                             dat_out_vld,               // 只在最后一个通道组的拍有效,比输入晚 1 拍
    output reg [DAT_WIDTH*PARALLELISM-1:0] dat_out                    // 这一行的 Σexp(FP20);每拍都更新,只在 vld 时有意义
);

reg [DAT_WIDTH*PARALLELISM-1:0] tp_memory[Max_Pixel_Num-1:0];
// ⚠ addr 声明成了 Max_Pixel_Num(例化时 = 128)位宽 —— 看起来是把 $clog2(深度) 写成了深度本身
//   (同骨架的 chpool_mean_acc.v / ln_mean_acc.v 写的是 $clog2(DEPTH))。它只数到 行数 - 1,功能不受影响,只是计数器过宽。未改。
reg [Max_Pixel_Num-1:0] addr;
reg                     load_new_data;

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

// ⚠ 下面三个数组的两个维度写反了:每项宽 DAT_WIDTH*PARALLELISM、共 Max_Pixel_Num 项,用的时候却按路号 j < PARALLELISM 索引、
//   每项当 DAT_WIDTH 宽。唯一的例化 PARALLELISM = 1,这时两种写法结果相同。另外加法器固定是 FP20 的,DAT_WIDTH 只能取 20。未改。
reg  [DAT_WIDTH*PARALLELISM-1:0] adder_in_0[Max_Pixel_Num-1:0];
reg  [DAT_WIDTH*PARALLELISM-1:0] adder_in_1[Max_Pixel_Num-1:0];
wire [DAT_WIDTH*PARALLELISM-1:0] adder_out[Max_Pixel_Num-1:0];

genvar j;
generate
    for (j = 0; j < PARALLELISM; j = j + 1)
    begin:in
        always @(*)
            adder_in_1[j] = dat_i[DAT_WIDTH*j+:DAT_WIDTH];

        always @(*)
            adder_in_0[j] = load_new_data ? 0 : tp_memory[addr][DAT_WIDTH*j+:DAT_WIDTH];

        common_fp_appx_fp20addfp20_out_fp20_comb u_add(.A(adder_in_0[j]), .B(adder_in_1[j]), .out(adder_out[j]));

        // (tp_memory 写口已合并为单一 always,见 generate 块之后的星号注释)

        always @(posedge clk)
            dat_out[DAT_WIDTH*j+:DAT_WIDTH] <= adder_out[j];

    end
endgenerate

// tp_memory 的写口是单一 always:在 generate 循环内"每 lane 一个
//   always 分片写同一内存"是 Verilog 灰区:verilator 把各片合并(仿真全对);Vivado 做 RAM
//   推断时只认单一写驱动,静默只保留一个 lane 的写口、丢弃其余 → 板上其它 lane 的累加
//   读回恒 0。所以全部 lane 的写放在同一个 always 里。
integer acc_wj;
always @(posedge clk)
    if (dat_vld_i)
        for (acc_wj = 0; acc_wj < PARALLELISM; acc_wj = acc_wj + 1)
            tp_memory[addr][DAT_WIDTH*acc_wj +: DAT_WIDTH] <= adder_out[acc_wj];


always @(posedge clk or negedge rst_n)
    if (~rst_n)
        dat_out_vld <= 0;
    else
        dat_out_vld <= dat_vld_i & CH_acc_max_now_i;

endmodule
