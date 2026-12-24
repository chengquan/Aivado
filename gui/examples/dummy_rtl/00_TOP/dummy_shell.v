//-----------------------------------------------------------------
// dummy_shell.v(dummy_shell)—— 自定义算子【教学样例壳】。
//   配 gui/examples/dummy_op.json:演示"怎么把已写好的算子登记进 GUI"。
//   本壳保留与内置算子【完全一致的 AXI 契约】(S_AXI 控制从口 + M_AXI DMA 主口 +
//   clk/rst/model_sw/done_o),所以能被双 crossbar 平铺顶层正常接入、能编译。
//   核逻辑是安全 tie-off(不做真运算):M_AXI 主口空闲、S_AXI always-ready 应答、
//     done 立即拉高。真算子把这里换成 dummy_core 的实际数据通路即可。
//   端口契约照内置单窗口算子壳 conv_shell(端口名/时序一致是接入 SoC 的前提)。
//-----------------------------------------------------------------

module dummy_shell #
(
    parameter M_AXI_ID_WIDTH = 4,    // 4, Datawith= Feature; for Input image or bias or resadder
    parameter M_AXI_DATA_WIDTH = 128
)
(
    input clk,
    input rst_n,
    
    //revised by chengquan
    input csb_clk,

    //Native AXI4-Lite control slave (replaces the former CSB csr_* port set)
    input  wire        S_AXI_AWVALID,
    output wire        S_AXI_AWREADY,
    input  wire [31:0] S_AXI_AWADDR,
    input  wire [31:0] S_AXI_WDATA,
    input  wire        S_AXI_WVALID,
    output wire        S_AXI_WREADY,
    input  wire [ 3:0] S_AXI_WSTRB,
    output wire [ 1:0] S_AXI_BRESP,
    output wire        S_AXI_BVALID,
    input  wire        S_AXI_BREADY,
    input  wire        S_AXI_ARVALID,
    output wire        S_AXI_ARREADY,
    input  wire [31:0] S_AXI_ARADDR,
    output wire [31:0] S_AXI_RDATA,
    output wire [ 1:0] S_AXI_RRESP,
    output wire        S_AXI_RVALID,
    input  wire        S_AXI_RREADY,

    //revised by chengquan
    input           model_sw,
    // (Elementwise 不带片上 SRAM,纯走 DRAM → mem0~5 端口已从本单算子顶层删除)


    //AXI to Mem for Input image or bias or resadder
    output [M_AXI_ID_WIDTH-1 : 0]M_AXI_AWID,
    output [32-1 : 0]M_AXI_AWADDR,
    output [7 : 0]M_AXI_AWLEN,
    output [2 : 0]M_AXI_AWSIZE,//=clogb2((M_AXI_DATA_WIDTH/8)-1);
    output [1 : 0]M_AXI_AWBURST,//=2'b01;
    output  M_AXI_AWLOCK,//1'b0;
    output [3 : 0]M_AXI_AWCACHE,//=4'b10
    output [2 : 0]M_AXI_AWPROT,//=3'h0;
    output [3 : 0]M_AXI_AWQOS,//=4'h0;
    output M_AXI_AWVALID,
    input M_AXI_AWREADY,
    output [M_AXI_DATA_WIDTH-1 : 0]M_AXI_WDATA,
    output [M_AXI_DATA_WIDTH/8-1 : 0]M_AXI_WSTRB,
    output M_AXI_WLAST,
    output M_AXI_WVALID,
    input M_AXI_WREADY,
    input [M_AXI_ID_WIDTH-1 : 0]M_AXI_BID,//ignore
    input [1 : 0] M_AXI_BRESP,//ignore
    input M_AXI_BVALID,//Bvalid and Bread means a a write response.
    output M_AXI_BREADY,//Bvalid and Bread means a a write response.
    output [M_AXI_ID_WIDTH-1 : 0]M_AXI_ARID,
    output [32-1 : 0]M_AXI_ARADDR,
    output [7 : 0]M_AXI_ARLEN,
    output [2 : 0]M_AXI_ARSIZE,//=clogb2((M_AXI_DATA_WIDTH/8)-1);
    output [1 : 0]M_AXI_ARBURST,//=2'b01;
    output M_AXI_ARLOCK,//=1'b0;
    output [3 : 0]M_AXI_ARCACHE,//=4'b10;
    output [2 : 0]M_AXI_ARPROT,//=3'h0;
    output [3 : 0]M_AXI_ARQOS,//=4'h0;
    output M_AXI_ARVALID,
    input M_AXI_ARREADY,
    input [M_AXI_ID_WIDTH-1 : 0]M_AXI_RID,
    input [M_AXI_DATA_WIDTH-1 : 0]M_AXI_RDATA,
    input [1 : 0]M_AXI_RRESP,//ignore
    input M_AXI_RLAST,
    input M_AXI_RVALID,
    output M_AXI_RREADY,

    // 2026-07 算子 done 中断:CSR reg[1] done(syn_wdma_done_r,与 C 轮询同源)
    output done_o
);

    // ================= 核逻辑:安全 tie-off(教学骨架,不做真运算)=================
    // 真算子在此例化 dummy_core 并接 M_AXI 读/写通道 + CSR。这里只保证"接进去不挂"。

    // ---- S_AXI 控制从口:always-ready 应答(写吞掉、读回 0),让 CPU 配置不卡 ----
    assign S_AXI_AWREADY = 1'b1;
    assign S_AXI_WREADY  = 1'b1;
    assign S_AXI_BRESP   = 2'b00;
    assign S_AXI_BVALID   = S_AXI_WVALID;      // 简化:写数据来即回 B
    assign S_AXI_ARREADY = 1'b1;
    assign S_AXI_RDATA   = 32'h0;
    assign S_AXI_RRESP   = 2'b00;
    assign S_AXI_RVALID  = S_AXI_ARVALID;      // 简化:读地址来即回 R

    // ---- M_AXI DMA 主口:全部空闲(不发起任何读写)----
    assign M_AXI_AWID    = {M_AXI_ID_WIDTH{1'b0}};
    assign M_AXI_AWADDR  = 32'h0;
    assign M_AXI_AWLEN   = 8'h0;
    assign M_AXI_AWSIZE  = 3'h0;
    assign M_AXI_AWBURST = 2'b01;
    assign M_AXI_AWLOCK  = 1'b0;
    assign M_AXI_AWCACHE = 4'h2;
    assign M_AXI_AWPROT  = 3'h0;
    assign M_AXI_AWQOS   = 4'h0;
    assign M_AXI_AWVALID = 1'b0;
    assign M_AXI_WDATA   = {M_AXI_DATA_WIDTH{1'b0}};
    assign M_AXI_WSTRB   = {(M_AXI_DATA_WIDTH/8){1'b0}};
    assign M_AXI_WLAST   = 1'b0;
    assign M_AXI_WVALID  = 1'b0;
    assign M_AXI_BREADY  = 1'b1;
    assign M_AXI_ARID    = {M_AXI_ID_WIDTH{1'b0}};
    assign M_AXI_ARADDR  = 32'h0;
    assign M_AXI_ARLEN   = 8'h0;
    assign M_AXI_ARSIZE  = 3'h0;
    assign M_AXI_ARBURST = 2'b01;
    assign M_AXI_ARLOCK  = 1'b0;
    assign M_AXI_ARCACHE = 4'h2;
    assign M_AXI_ARPROT  = 3'h0;
    assign M_AXI_ARQOS   = 4'h0;
    assign M_AXI_ARVALID = 1'b0;
    assign M_AXI_RREADY  = 1'b1;

    // ---- done:被 start 触发后一拍拉高(教学:CSR reg0 bit0=start 之类)----
    //   这里最简:model_sw 为 1(算子被选中)时 done 常拉高,示意"已完成"。
    assign done_o = model_sw;

endmodule
