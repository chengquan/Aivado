`include "TOP_defines.vh"
//=================================================================
// common_misc_vld_shift —— 固定延迟线,【带异步复位】(不是 generate 块,也不是生成器)。
//   DEPTH 级移位寄存器,每级 DATA_WIDTH 位,无使能 → data_out = DEPTH 拍之前的 data_in。
//   要求 DEPTH >= 1。rst_n 低有效异步复位,所有级清 0。
//   被各算子大量例化。名字里有 vld,但 DATA_WIDTH 是参数,延迟的是什么由例化处决定。
//   不带复位的同款是 common_misc_dat_shift;两者真正的区别是复位,不是名字里的 dat / vld。
//   寄存器带 MAX_FANOUT=128 属性。
// 本文件不使用 TOP_defines.vh 里的任何宏。
//=================================================================

module common_misc_vld_shift #
(
    parameter DATA_WIDTH = 256,  // 每级位宽(位),延迟的是什么由例化处决定
    parameter DEPTH      = 16    // 延迟拍数,须 >= 1
)
(
    input                   clk,      // 时钟
    input                   rst_n,    // 复位,低有效

    input  [DATA_WIDTH-1:0] data_in,  // 无使能,每拍都移
    output [DATA_WIDTH-1:0] data_out  // = DEPTH 拍之前的 data_in
);
(* MAX_FANOUT = 128 *)reg [DATA_WIDTH-1:0]dat_reg[DEPTH-1:0];

always @(posedge clk or negedge rst_n)
    if (~rst_n)
        dat_reg[0] <= 0;
    else
        dat_reg[0] <= data_in;

genvar i;
generate
    for (i = 1; i < DEPTH; i = i + 1)
    begin:shift
        always @(posedge clk or negedge rst_n)
            if (~rst_n)
                dat_reg[i] <= 0;
            else
                dat_reg[i] <= dat_reg[i-1];
    end
endgenerate

assign data_out = dat_reg[DEPTH-1];

endmodule
