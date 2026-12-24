`include "TOP_defines.vh"
//=================================================================
// common_misc_center_buf —— 单时钟、一写一读的同步 RAM(行为模型,靠综合推断成存储)。
//   名字不说明用途,它就是一块通用 RAM。例化者:ops/conv/buf/conv_buf.v、
//   group/matrix 的 GEMM/BUF/gemm_buf.v、LN(ln_stage_0.v、ln_mean_var_sram.v)、
//   group/elem 的 filter_ctrl_top.v / filter_s0_top.v。
//
// 写:wr_en 那拍沿把 wr_dat 写进 mem[wr_addr]。
// 读:rd_en 那拍沿把 mem[rd_addr] 打进输出寄存器;rd_dat_vld = rd_en 打一拍 → 读延迟 1 拍。
//     rd_en=0 时 rd_dat 保持上一次读出的值。没有握手,不能反压。
//     同拍同地址读写:读到旧值(非阻塞赋值的仿真语义;综合出来的 RAM 是否一致取决于推断结果)。
// 参数:DEPTH 与 log2_DEPTH 是两个独立参数,要自己保证一致。
// clk;rst_n 低有效异步复位,只复位 rd_dat_vld(存储和 rd_dat 不复位)。
// 本文件不使用 TOP_defines.vh 里的任何宏。
//=================================================================

module common_misc_center_buf #
(
    parameter DATA_WIDTH = 256,  // 一个字的位宽(位)
    parameter DEPTH      = 32,   // 字数
    parameter log2_DEPTH = 5     // 地址位宽,须 = log2(DEPTH),不自动检查
)
(
    input                       clk,         // 时钟
    input                       rst_n,       // 复位,低有效

    // Wr Port
    input                       wr_en,       // 高一拍,那拍沿把 wr_dat 写进 mem[wr_addr]
    input      [log2_DEPTH-1:0] wr_addr,     // 写地址(行号)
    input      [DATA_WIDTH-1:0] wr_dat,      // 写数据,wr_en 那拍有效

    // Rd Port
    input                       rd_en,       // 高一拍,那拍沿读 mem[rd_addr],下一拍出结果
    input      [log2_DEPTH-1:0] rd_addr,     // 读地址(行号),rd_en 那拍有效
    output reg                  rd_dat_vld,  // = rd_en 打一拍
    output     [DATA_WIDTH-1:0] rd_dat       // 读出的字;rd_en=0 时保持上次值;同拍同址读写得旧值
);

reg [DATA_WIDTH-1:0] rd_dat_r;
reg [DATA_WIDTH-1:0] mem[DEPTH-1:0];

always @(posedge clk)
    if (rd_en)
        rd_dat_r <= mem[rd_addr];

always @(posedge clk or negedge rst_n)
    if (~rst_n)
        rd_dat_vld <= 1'b0;
    else
        rd_dat_vld <= rd_en;

always @(posedge clk)
    if (wr_en)
        mem[wr_addr] <= wr_dat;

assign rd_dat = rd_dat_r;

endmodule
