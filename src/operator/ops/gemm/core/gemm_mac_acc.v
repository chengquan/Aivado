`include "MATRIX_defines.vh"

//=================================================================
// gemm_mac_acc —— 跨 k 组累加:把阵列逐遍送来的部分和加到 C 的这几行上,最后一遍加完 × out_scale、转 FP16 输出。
//   上级:gemm_systolic_top(实例 u_mac_acc)。
//   下级(每个 lane 一份):common_fp_appx_fp20addfp20_out_fp20_comb u_add、common_fp_appx_fp20multfp20_out_fp20 u_mul、
//         common_fp_fp20_to_fp16 u_fp20_to_fp16。
//   主要参数:TOUT(lane 数 = 一个 n 组的列数,也是累加存储的深度 = 一个 m 块的行数)、MAX_FP_DW(FP20 的位宽)。
//
//   输入 dat_i:阵列给的 TOUT 个 FP20 点积(A 的一行与 B 的一块 TOUT×TOUT 之积),dat_vld_i 及三根旁带同拍。
//   acc_mem[块内行号]:这一行 TOUT 列的累加中间值。addr 每来一拍 +1,pass_last_i 那拍之后回 0。
//     load_new = 1(一个 m 块的第一遍,即第一个 k 组)时不读旧值、从 0 加起;
//     第一遍结束(pass_last_i)清 0,一个 m 块最后一遍结束(tile_last_i)置回 1。
//   k_last_i = 1 的那一遍加完的和就是 C 的这一行:× out_scale → 转 FP16 → acc_out。
//   这一级的逐拍模型与「结果 = 按 k 组次序依次相加」的证明见 formal/AivadoFormal/Mvm.lean 的 acc_stripe。
//   延迟:acc_out_vld 比 dat_vld_i & k_last_i 晚 3 拍(加法后寄存 → 乘法 1 拍 → 转换 1 拍)。宏 `s_CACC_LATENCY(= 2)
//     比实际少 1;它只参与输出 FIFO 深度的计算,而 FIFO 的占用由 credit 限制(Credit.lean),所以没有功能后果。
//   没有反压。
//=================================================================
module gemm_mac_acc
#(
    parameter TOUT      = 16,         // lane 数 = 一个 n 组的列数;例化方显式传(默认值不起作用,档位从顶层来)
    parameter LOG2_TOUT = $clog2(TOUT),  // log2(TOUT),累加存储的地址位宽
    parameter MAX_BN_DW = `MAX_BN_DW,    // 输出每列的位宽(FP16 = 16)
    parameter MAX_FP_DW = `MAX_FP_DW     // 阵列点积与累加用的浮点位宽(FP20 = 20)
)
(
    input                           clk,          // 时钟
    input                           rst_n,        // 复位,低有效
    input      [MAX_FP_DW-1:0]      out_scale,   // 乘在每个输出上的 FP20 系数(gemm 的 SCALE 寄存器)

    input                           dat_vld_i,    // dat_i 有效;累加地址每拍加 1
    input                           pass_last_i,  // 一遍的最后一行:累加地址回 0
    input                           k_last_i,     // 最后一个 k 组那一遍:这一拍的和要输出
    input                           tile_last_i,  // m 块最后一遍的最后一行:之后从 0 重新累加
    input      [TOUT*MAX_FP_DW-1:0] dat_i,        // TOUT 个 FP20 点积,各 MAX_FP_DW 位,第 0 列在低位

    output reg                      acc_out_vld,  // 一拍结果有效:只在最后一遍为 1,比 dat_vld_i 晚 3 拍
    output     [MAX_BN_DW*TOUT-1:0] acc_out       // C 的一行的 TOUT 列,FP16(和 × out_scale),第 0 列在低位
);

//=== 1. 累加地址与「从 0 加起」标志 =========================================
reg [LOG2_TOUT-1:0] addr;
reg                 load_new;

always @(posedge clk or negedge rst_n)
    if (~rst_n)
        load_new <= 1'b1;
    else if (tile_last_i & dat_vld_i)
        load_new <= 1'b1;
    else if (pass_last_i & dat_vld_i)
        load_new <= 1'b0;

always @(posedge clk or negedge rst_n)
    if (~rst_n)
        addr <= 'd0;
    else if (pass_last_i & dat_vld_i)
        addr <= 'd0;
    else if (dat_vld_i)
        addr <= addr + 1'b1;

//=== 2. 每个 lane:加旧值 → 寄存 → × out_scale → 转 FP16 =================
reg  [TOUT*MAX_FP_DW-1:0] acc_mem [TOUT-1:0];
wire [MAX_FP_DW-1:0]      adder_out [TOUT-1:0];
reg  [MAX_FP_DW-1:0]      adder_out_d1 [TOUT-1:0];
wire [MAX_FP_DW-1:0]      scaled [TOUT-1:0];

genvar j;
generate
    for (j = 0; j < TOUT; j = j + 1)
    begin: lane
        wire [MAX_FP_DW-1:0] old_sum = load_new ? {MAX_FP_DW{1'b0}} : acc_mem[addr][MAX_FP_DW*j+:MAX_FP_DW];

        common_fp_appx_fp20addfp20_out_fp20_comb u_add
        (
            .A   (old_sum),
            .B   (dat_i[MAX_FP_DW*j+:MAX_FP_DW]),
            .out (adder_out[j])
        );
        always @(posedge clk)
            adder_out_d1[j] <= adder_out[j];

        common_fp_appx_fp20multfp20_out_fp20 u_mul
        (
            .clk (clk),
            .A   (adder_out_d1[j]),
            .B   (out_scale),
            .out (scaled[j])
        );

        common_fp_fp20_to_fp16 u_fp20_to_fp16
        (
            .clk    (clk),
            .rst_n  (rst_n),
            .FP20_i (scaled[j]),
            .FP16_o (acc_out[MAX_BN_DW*j+:MAX_BN_DW])
        );
    end
endgenerate

// acc_mem 的写口必须写在同一个 always 里:若在 generate 循环里每个 lane 一个 always 各写一片,
//   仿真(Verilator)是对的,但 Vivado 推断 RAM 时只保留其中一个写驱动,其余 lane 的累加读回恒为 0。
integer wj;
always @(posedge clk)
    if (dat_vld_i)
        for (wj = 0; wj < TOUT; wj = wj + 1)
            acc_mem[addr][MAX_FP_DW*wj +: MAX_FP_DW] <= adder_out[wj];

//=== 3. 输出 vld:三级寄存,与数据通路(加后寄存、乘、转换)对齐 ============
reg out_vld_d1, out_vld_d2;
always @(posedge clk or negedge rst_n)
    if (~rst_n)
    begin
        out_vld_d1  <= 1'b0;
        out_vld_d2  <= 1'b0;
        acc_out_vld <= 1'b0;
    end
    else
    begin
        out_vld_d1  <= dat_vld_i & k_last_i;
        out_vld_d2  <= out_vld_d1;
        acc_out_vld <= out_vld_d2;
    end

endmodule
