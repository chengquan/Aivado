`include "TOP_defines.vh"
//=================================================================
// common_misc_dat_shift —— 固定延迟线,【不带复位】(不是 generate 块,也不是生成器)。
//   DEPTH 级移位寄存器,每级 DATA_WIDTH 位,无使能 → data_out = DEPTH 拍之前的 data_in。
//   要求 DEPTH >= 1。上电后前 DEPTH 拍的输出是未初始化值。
//   端口 rst_n 存在但没有用。
//   带复位的同款是 common_misc_vld_shift;两者真正的区别是复位,不是名字里的 dat / vld。
// 例化者:ops/conv/core/conv_core_array.v,ops/gemm/core/gemm_systolic_control.v。
// 本文件不使用 TOP_defines.vh 里的任何宏。
//=================================================================

module common_misc_dat_shift #
(
    parameter DATA_WIDTH = 256,  // 每级位宽(位),延迟的是什么由例化处决定
    parameter DEPTH      = 16    // 延迟拍数,须 >= 1
)
(
    input                   clk,      // 时钟
    input                   rst_n,    // 没用:本模块不复位,上电后前 DEPTH 拍输出未初始化

    input  [DATA_WIDTH-1:0] data_in,  // 无使能,每拍都移
    output [DATA_WIDTH-1:0] data_out  // = DEPTH 拍之前的 data_in
);
reg [DATA_WIDTH-1:0] dat_reg[DEPTH-1:0];

always @(posedge clk)
    dat_reg[0] <= data_in;

genvar i;
generate
    for (i = 1; i < DEPTH; i = i + 1)
    begin:shift
        always @(posedge clk)
            dat_reg[i] <= dat_reg[i-1];
    end
endgenerate

assign data_out = dat_reg[DEPTH-1];

endmodule
