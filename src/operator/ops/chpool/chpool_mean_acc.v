`include "MATRIX_defines.vh"
//=================================================================
// chpool_mean_acc —— 按 token 跨通道组累加 FP20,最后一个通道组到来时乘 inv_n(= 1/n),转成 FP16 输出。
//   与 LN/stage1/ln_mean_acc.v、ln_variance_acc.v、Softmax/softmax_s1_cal.v 是同一个累加骨架的几份拷贝。
//   谁例化它:chpool_top(u_mean_acc,NUM = 1、DEPTH = AXI_BURST_LEN)。
//   它例化:common_fp_appx_fp20addfp20_out_fp20_comb(u_add)、common_fp_appx_fp20multfp20_out_fp20(u0_mul)、common_fp_fp20_to_fp16(u1_trans)、
//     common_misc_vld_shift(u_addr_shift)。
//
//   输入:dat_vld_i / dat_i(每拍一个 token 的部分和)/ dat_i_addr(token 号)+ 三个循环标志(含义见 chpool_dat2buf.v)。
//   累加:tp_memory[addr] 保存每个 token 到目前为止的和;addr 每来一拍加 1,一个通道组扫完(grp_loop_end)回 0。
//         load_new_data = 1 表示正在扫第一个通道组:用 0 起头,而不是读回上一次留下的旧值。
//   输出:dat_out_vld / dat_out(FP16)/ dat_out_addr —— 只在最后一个通道组(last_grp_now)的那些拍有效。
//   延迟:输入拍 → 输出 3 拍(加法结果寄存 1 + 乘法 1 + FP20→FP16 1);vld 与 token 号各打 3 拍对齐。
//=================================================================

module chpool_mean_acc#
(
    parameter TOUT       = 16,              // 一拍的通道数;例化方显式传(默认值不起作用,档位从顶层来)
    parameter LOG2_TOUT  = $clog2(TOUT),       // log2(TOUT),随 TOUT 算出
    parameter NUM        = TOUT,               // 每项并行几路,例化时 = 1
    parameter IN_DW      = `MAX_Matrix_FP_DW,  // 输入每路位宽(FP20 = 20)
    parameter DEPTH      = LOG2_TOUT,          // tp_memory 项数,例化时 = AXI_BURST_LEN(128)
    parameter MAX_DAT_DW = `MAX_DAT_DW         // 一个数据元素的位宽(FP16 = 16)
)
(
    input                           clk,            // 时钟
    input                           rst_n,          // 复位,低有效

    // 每拍一个 token 的部分和(来自 chpool_dat2buf)
    input                           dat_vld_i,
    input      [NUM*IN_DW-1:0]      dat_i,          // NUM 路 FP20:这个 token 在当前通道组上的和
    input      [LOG2_TOUT-1:0]      dat_i_addr,     // 段内 token 号,只延 3 拍随结果输出,不参与寻址
    input      [IN_DW-1:0]          inv_n,          // 1 / 通道数(FP20),运行期间保持不变
    input                           grp_loop_end,   // 与 dat_vld_i 同拍:一个通道组扫完,addr 回 0
    input                           last_grp_now,   // 电平:当前是最后一个通道组,这些拍出结果
    input                           last_loop_end,  // 与 dat_vld_i 同拍:整段最后一拍,下一拍从 0 起头

    // dat out
    output reg                      dat_out_vld,    // 只在最后一个通道组的拍有效,比输入晚 3 拍
    output     [LOG2_TOUT-1:0]      dat_out_addr,   // = dat_i_addr 延 3 拍
    output     [MAX_DAT_DW*NUM-1:0] dat_out         // NUM 路 FP16 均值 = 和 × inv_n
);
// 系数 inv_n = 1 / 通道数(FP20,寄存器 shape.inv_n,软件算;和 LayerNorm 的 inv_n 同一种做法)。
//   CSR v1 时这里写死 1/32(20'h34000),只有 32 个通道时才是均值(改进清单 §22 的 3e,改)。

reg [NUM*IN_DW-1:0]     tp_memory[DEPTH-1:0];
reg [$clog2(DEPTH)-1:0] addr;
reg                     load_new_data;

always @(posedge clk or negedge rst_n)
    if (~rst_n)
        load_new_data <= 1'b1;
    else
        if (last_loop_end & dat_vld_i)
            load_new_data <= 1'b1;
        else
            if (grp_loop_end & dat_vld_i)
                load_new_data <= 1'b0;

always @(posedge clk or negedge rst_n)
    if (~rst_n)
        addr <= 'd0;
    else
        if (grp_loop_end & dat_vld_i)
            addr <= 'd0;
        else
            if (dat_vld_i)
                addr <= addr + 'd1;

reg  [IN_DW-1:0] adder_in_0 [NUM-1:0];
reg  [IN_DW-1:0] adder_in_1 [NUM-1:0];
wire [IN_DW-1:0] adder_out  [NUM-1:0];
reg  [IN_DW-1:0] add_out_d1 [NUM-1:0];
wire [IN_DW-1:0] tp_mean_out[NUM-1:0];

genvar i;
generate
    for (i = 0; i < NUM; i = i + 1)
    begin:in
        always @(*)
            adder_in_1[i] = dat_i[IN_DW*i+:IN_DW];

        always @(*)
            adder_in_0[i] = load_new_data ? 0 : tp_memory[addr][IN_DW*i+:IN_DW];

        common_fp_appx_fp20addfp20_out_fp20_comb u_add(.A(adder_in_0[i]), .B(adder_in_1[i]), .out(adder_out[i]));
        always @(posedge clk) add_out_d1[i] <= adder_out[i];

        // (tp_memory 写口已合并为单一 always,见 generate 块之后的星号注释)

        common_fp_appx_fp20multfp20_out_fp20 u0_mul
        (
            .clk (clk),
            .A   (add_out_d1[i]),
            .B   (inv_n),
            .out (tp_mean_out[i])
        );

        common_fp_fp20_to_fp16 u1_trans
        (
            .clk    (clk),
            .rst_n  (rst_n),
            .FP20_i (tp_mean_out[i]),
            .FP16_o (dat_out[MAX_DAT_DW*i+:MAX_DAT_DW])
        );

    end
endgenerate

// tp_memory 只有一个写口 always,所有 lane 在同一个 for 里写:不要拆成 generate 循环内"每 lane 一个
//   always 分片写同一内存"—— 那是 Verilog 灰区:verilator 把各片合并(仿真全对);Vivado 做 RAM
//   推断时只认单一写驱动,静默只保留一个 lane 的写口、丢弃其余 → 上板后其它 lane 的累加读回恒 0
//   (只有 1 个通道有值,门级仿真才看得出)。
integer acc_wj;
always @(posedge clk)
    if (dat_vld_i)
        for (acc_wj = 0; acc_wj < NUM; acc_wj = acc_wj + 1)
            tp_memory[addr][IN_DW*acc_wj +: IN_DW] <= adder_out[acc_wj];


reg dat_out_vld_d1, dat_out_vld_d2;
always @(posedge clk or negedge rst_n)
    if (~rst_n) begin
        dat_out_vld    <= 0;
        dat_out_vld_d1 <= 0;
        dat_out_vld_d2 <= 0;
    end
    else begin
        dat_out_vld_d1 <= dat_vld_i & last_grp_now;
        dat_out_vld_d2 <= dat_out_vld_d1;
        dat_out_vld    <= dat_out_vld_d2;
    end


common_misc_vld_shift #
(
   .DATA_WIDTH (LOG2_TOUT),
   .DEPTH      (3)
)u_addr_shift
(
   .clk      (clk),
   .rst_n    (rst_n),
   .data_in  (dat_i_addr),
   .data_out (dat_out_addr)
);

endmodule
