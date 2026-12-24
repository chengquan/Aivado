`include "MATRIX_defines.vh"
//=================================================================
// ln_variance_acc —— 按像素跨通道组累加 Σx²(FP20),最后一个通道组到来时乘 1/CHin 得 E[x²]。
//   名字叫 variance,输出的是 E[x²](还没有减 mean²;减法在 ln_variance_calculation.v 里)。
//   骨架与 ln_mean_acc.v 相同(累加、load_new_data 的含义见那个文件的头注)。
//   谁例化它:ln_stage_1(u_variance_acc)。它例化:common_fp_appx_fp20addfp20_out_fp20_comb、common_fp_appx_fp20multfp20_out_fp20。
//   输出:dat_out_vld + dat_out,比输入晚 3 拍,与 ln_mean_acc 的 mean 同拍。
//=================================================================

module ln_variance_acc#
(
    parameter TOUT  = 16,              // 一拍的通道数;例化方显式传(默认值不起作用,档位从顶层来)
    parameter NUM   = TOUT,               // 每项并行几路,例化时 = 1
    parameter IN_DW = `MAX_Matrix_FP_DW,  // 输入每路位宽(FP20 = 20)
    parameter DEPTH = TOUT                // tp_memory 项数,例化时 = AXI_BURST_LEN(128)
)
(
    input                      clk,                     // 时钟
    input                      rst_n,                   // 复位,低有效
    input      [32-1:0]        inv_n,           // CSR inv_n:1/n 的 FP20 编码

    // 每拍一个像素的部分平方和(来自 ln_dat_sum_and_square)
    input                      dat_vld_i,
    input      [NUM*IN_DW-1:0] dat_i,                   // NUM 路 FP20:这个像素在当前通道组上的 Σx²
    input                      row_loop_end,         // 与 dat_vld_i 同拍:一个通道组扫完,addr 回 0
    input                      CH_acc_max_now,          // 电平:当前是最后一个通道组,这些拍出结果
    input                      last_loop_end,  // 与 dat_vld_i 同拍:整段最后一拍,下一拍从 0 起头

    // dat out
    output reg                 dat_out_vld,             // 只在最后一个通道组的拍有效,比输入晚 3 拍
    output reg [IN_DW*NUM-1:0] dat_out                  // NUM 路 FP20 E[x²] = Σx² × 1/CHin
);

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
            if (row_loop_end & dat_vld_i)
                load_new_data <= 1'b0;

always @(posedge clk or negedge rst_n)
    if (~rst_n)
        addr <= 'd0;
    else
        if (row_loop_end & dat_vld_i)
            addr <= 'd0;
        else
            if (dat_vld_i)
                addr <= addr + 'd1;

reg  [IN_DW-1:0] adder_in_0 [NUM-1:0];
reg  [IN_DW-1:0] adder_in_1 [NUM-1:0];
wire [IN_DW-1:0] adder_out  [NUM-1:0];
reg  [IN_DW-1:0] add_out_d1 [NUM-1:0];
wire [IN_DW-1:0] acc_div_CH[NUM-1:0];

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
            .B   (inv_n[19:0]),
            .out (acc_div_CH[i])
        );

        always @(posedge clk)
            dat_out[IN_DW*i+:IN_DW] <= acc_div_CH[i];
    end
endgenerate

// tp_memory 的写口是单一 always:在 generate 循环内"每 lane 一个
//   always 分片写同一内存"是 Verilog 灰区:verilator 把各片合并(仿真全对);Vivado 做 RAM
//   推断时只认单一写驱动,静默只保留一个 lane 的写口、丢弃其余 → 板上其它 lane 的累加
//   读回恒 0。所以全部 lane 的写放在同一个 always 里。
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
        dat_out_vld_d1 <= dat_vld_i & CH_acc_max_now;
        dat_out_vld_d2 <= dat_out_vld_d1;
        dat_out_vld    <= dat_out_vld_d2;
    end

endmodule
