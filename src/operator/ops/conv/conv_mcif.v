`include "CONV_defines.vh"
//-----------------------------------------------------------------
// conv_mcif —— 卷积专用 MCIF(4 读 + 1 写),两档共用。纯连线,没有自己的逻辑。
//   读:u_mcif_rd : mcif_rd_4r(0=dat,1=wt,2=ResAdd,3=BN)→ AR/R
//   写:u_mcif_wr : mcif_wr_1w(0=写回)→ AW/W/B
//   被两个壳例化:conv_shell、convdw_shell(ops/convdw)。
//
//   每个读口:
//     rd_req_vld/rdy/pkt    一条读命令。各 DMA 拼的是 {len[log2_AXI_BURST_LEN], base[32], offset[32]},len = 拍数-1。
//     rd_resp_vld/rdy/pkt   读回的数据,一拍 M_AXI_DATA_WIDTH 位;R 通道按 RID 分到各口。
//     rd_fifo_pop           使用方每消费一拍给一个脉冲 —— mcif_rd_4r 靠它把该口的信用加回 1;
//                           一条命令只有在 len 小于该口剩余信用时才会发上 AR。
//   写口:
//     wr_req_vld/rdy/pkt    最高位 1 = 命令拍,0 = 数据拍(格式见 common/dma/common_dma_wr_frame.v)。
//     wr_rsp_complete0      标了 nonposted 的那个 burst 的最后一拍 W 握手时为 1(一拍)。
//
//   ⚠ 参数 log2_AXI_BURST_LEN 只定本模块的端口位宽,【没有】传给 mcif_rd_4r / mcif_wr_1w:
//     它们自己 include TOP_defines.vh,用那里的 `log2_AXI_BURST_LEN。两边的数值要靠宏保持相等
//     (见 CONV_defines.vh 文件头「AXI_BURST_LEN 放在 guard 之外」那一段)。
//-----------------------------------------------------------------
module conv_mcif #
(
    parameter M_AXI_ID_WIDTH     = 4,                   // AXI ID 位宽(4)
    parameter M_AXI_DATA_WIDTH   = 128,                 // AXI 数据宽 = 激活位宽 × TOUT;壳总是显式传
    parameter log2_AXI_BURST_LEN = `log2_AXI_BURST_LEN  // 命令包长度字段的位宽;没有传给 mcif_rd_4r / mcif_wr_1w
)
(
    input clk,    // 时钟
    input rst_n,  // 复位,低有效

    // 4 读口
    input rd_req_vld0, output rd_req_rdy0, input [log2_AXI_BURST_LEN+32+32-1:0]rd_req_pkt0,  // 读口 0 = 激活:读命令 {拍数-1, 基址[31:0], 偏移[31:0]}
    output rd_resp_vld0, input rd_resp_rdy0, output [M_AXI_DATA_WIDTH-1:0]rd_resp_pkt0, input rd_fifo_pop0,  // 读口 0 的读回数据;使用方每消费一拍给一次 rd_fifo_pop0
    input rd_req_vld1, output rd_req_rdy1, input [log2_AXI_BURST_LEN+32+32-1:0]rd_req_pkt1,  // 读口 1 = 权重:读命令,打包同读口 0
    output rd_resp_vld1, input rd_resp_rdy1, output [M_AXI_DATA_WIDTH-1:0]rd_resp_pkt1, input rd_fifo_pop1,  // 读口 1 的读回数据;使用方每消费一拍给一次 rd_fifo_pop1
    input rd_req_vld2, output rd_req_rdy2, input [log2_AXI_BURST_LEN+32+32-1:0]rd_req_pkt2,  // 读口 2 = 残差:读命令,打包同读口 0
    output rd_resp_vld2, input rd_resp_rdy2, output [M_AXI_DATA_WIDTH-1:0]rd_resp_pkt2, input rd_fifo_pop2,  // 读口 2 的读回数据;使用方每消费一拍给一次 rd_fifo_pop2
    input rd_req_vld3, output rd_req_rdy3, input [log2_AXI_BURST_LEN+32+32-1:0]rd_req_pkt3,  // 读口 3 = BN(pc 版借来读逐通道参数):读命令,打包同读口 0
    output rd_resp_vld3, input rd_resp_rdy3, output [M_AXI_DATA_WIDTH-1:0]rd_resp_pkt3, input rd_fifo_pop3,  // 读口 3 的读回数据;使用方每消费一拍给一次 rd_fifo_pop3

    // 1 写口
    input wr_req_vld0, output wr_req_rdy0,  // 写口 0 = 写回
    input [2+log2_AXI_BURST_LEN+32+M_AXI_DATA_WIDTH-1:0]wr_req_pkt0, output wr_rsp_complete0,  // 最高位 1 = 命令拍,0 = 数据拍;wr_rsp_complete0 = nonposted burst 最后一拍 W 握手,一拍

    // AW channel
    output [M_AXI_ID_WIDTH-1:0]     M_AXI_AWID,     // 写地址通道:事务 ID
    output [32-1:0]                 M_AXI_AWADDR,   // 写地址通道:首拍地址
    output [log2_AXI_BURST_LEN-1:0] M_AXI_AWLEN,    // 拍数-1,只有 log2_AXI_BURST_LEN 位(壳里补高位)
    output [2:0]                    M_AXI_AWSIZE,   // 写地址通道:每拍字节数(log2)
    output [1:0]                    M_AXI_AWBURST,  // 写地址通道:突发类型
    output                          M_AXI_AWLOCK,   // 写地址通道:锁定类型
    output [3:0]                    M_AXI_AWCACHE,  // 写地址通道:缓存属性
    output [2:0]                    M_AXI_AWPROT,   // 写地址通道:保护属性
    output [3:0]                    M_AXI_AWQOS,    // 写地址通道:QoS
    output                          M_AXI_AWVALID,  // 写地址通道:有效
    input                           M_AXI_AWREADY,  // 写地址通道:就绪
    // Wr channel
    output [M_AXI_DATA_WIDTH-1:0]   M_AXI_WDATA,    // 写数据通道:数据
    output [M_AXI_DATA_WIDTH/8-1:0] M_AXI_WSTRB,    // 写数据通道:字节选通
    output                          M_AXI_WLAST,    // 写数据通道:突发的最后一拍
    output                          M_AXI_WVALID,   // 写数据通道:有效
    input                           M_AXI_WREADY,   // 写数据通道:就绪
    input  [M_AXI_ID_WIDTH-1:0]     M_AXI_BID,      // 写响应通道:事务 ID
    input  [1:0]                    M_AXI_BRESP,    // 写响应通道:响应码
    input                           M_AXI_BVALID,   // 写响应通道:有效
    output                          M_AXI_BREADY,   // 写响应通道:就绪
    // AR channel
    output [M_AXI_ID_WIDTH-1:0]     M_AXI_ARID,     // 读地址通道:事务 ID
    output [32-1:0]                 M_AXI_ARADDR,   // 读地址通道:首拍地址
    output [log2_AXI_BURST_LEN-1:0] M_AXI_ARLEN,    // 拍数-1,只有 log2_AXI_BURST_LEN 位(壳里补高位)
    output [2:0]                    M_AXI_ARSIZE,   // 读地址通道:每拍字节数(log2)
    output [1:0]                    M_AXI_ARBURST,  // 读地址通道:突发类型
    output                          M_AXI_ARLOCK,   // 读地址通道:锁定类型
    output [3:0]                    M_AXI_ARCACHE,  // 读地址通道:缓存属性
    output [2:0]                    M_AXI_ARPROT,   // 读地址通道:保护属性
    output [3:0]                    M_AXI_ARQOS,    // 读地址通道:QoS
    output                          M_AXI_ARVALID,  // 读地址通道:有效
    input                           M_AXI_ARREADY,  // 读地址通道:就绪
    // Rd channel
    input  [M_AXI_ID_WIDTH-1:0]     M_AXI_RID,      // 读数据通道:事务 ID
    input  [M_AXI_DATA_WIDTH-1:0]   M_AXI_RDATA,    // 读数据通道:数据
    input  [1:0]                    M_AXI_RRESP,    // 读数据通道:响应码
    input                           M_AXI_RLAST,    // 读数据通道:突发的最后一拍
    input                           M_AXI_RVALID,   // 读数据通道:有效
    output                          M_AXI_RREADY    // 读数据通道:就绪
);

mcif_rd_4r #(.M_AXI_ID_WIDTH(M_AXI_ID_WIDTH), .M_AXI_DATA_WIDTH(M_AXI_DATA_WIDTH)) u_mcif_rd
(
    .clk           (clk),
    .rst_n         (rst_n),
    .rd_req_vld0   (rd_req_vld0),
    .rd_req_rdy0   (rd_req_rdy0),
    .rd_req_pkt0   (rd_req_pkt0),
    .rd_resp_vld0  (rd_resp_vld0),
    .rd_resp_rdy0  (rd_resp_rdy0),
    .rd_resp_pkt0  (rd_resp_pkt0),
    .rd_fifo_pop0  (rd_fifo_pop0),
    .rd_req_vld1   (rd_req_vld1),
    .rd_req_rdy1   (rd_req_rdy1),
    .rd_req_pkt1   (rd_req_pkt1),
    .rd_resp_vld1  (rd_resp_vld1),
    .rd_resp_rdy1  (rd_resp_rdy1),
    .rd_resp_pkt1  (rd_resp_pkt1),
    .rd_fifo_pop1  (rd_fifo_pop1),
    .rd_req_vld2   (rd_req_vld2),
    .rd_req_rdy2   (rd_req_rdy2),
    .rd_req_pkt2   (rd_req_pkt2),
    .rd_resp_vld2  (rd_resp_vld2),
    .rd_resp_rdy2  (rd_resp_rdy2),
    .rd_resp_pkt2  (rd_resp_pkt2),
    .rd_fifo_pop2  (rd_fifo_pop2),
    .rd_req_vld3   (rd_req_vld3),
    .rd_req_rdy3   (rd_req_rdy3),
    .rd_req_pkt3   (rd_req_pkt3),
    .rd_resp_vld3  (rd_resp_vld3),
    .rd_resp_rdy3  (rd_resp_rdy3),
    .rd_resp_pkt3  (rd_resp_pkt3),
    .rd_fifo_pop3  (rd_fifo_pop3),
    .M_AXI_ARID    (M_AXI_ARID),
    .M_AXI_ARADDR  (M_AXI_ARADDR),
    .M_AXI_ARLEN   (M_AXI_ARLEN),
    .M_AXI_ARSIZE  (M_AXI_ARSIZE),
    .M_AXI_ARBURST (M_AXI_ARBURST),
    .M_AXI_ARLOCK  (M_AXI_ARLOCK),
    .M_AXI_ARCACHE (M_AXI_ARCACHE),
    .M_AXI_ARPROT  (M_AXI_ARPROT),
    .M_AXI_ARQOS   (M_AXI_ARQOS),
    .M_AXI_ARVALID (M_AXI_ARVALID),
    .M_AXI_ARREADY (M_AXI_ARREADY),
    .M_AXI_RID     (M_AXI_RID),
    .M_AXI_RDATA   (M_AXI_RDATA),
    .M_AXI_RRESP   (M_AXI_RRESP),
    .M_AXI_RLAST   (M_AXI_RLAST),
    .M_AXI_RVALID  (M_AXI_RVALID),
    .M_AXI_RREADY  (M_AXI_RREADY)
);

mcif_wr_1w #(.M_AXI_ID_WIDTH(M_AXI_ID_WIDTH), .M_AXI_DATA_WIDTH(M_AXI_DATA_WIDTH)) u_mcif_wr
(
    .clk              (clk),
    .rst_n            (rst_n),
    .wr_req_vld0      (wr_req_vld0),
    .wr_req_rdy0      (wr_req_rdy0),
    .wr_req_pkt0      (wr_req_pkt0),
    .wr_rsp_complete0 (wr_rsp_complete0),
    .M_AXI_AWID       (M_AXI_AWID),
    .M_AXI_AWADDR     (M_AXI_AWADDR),
    .M_AXI_AWLEN      (M_AXI_AWLEN),
    .M_AXI_AWSIZE     (M_AXI_AWSIZE),
    .M_AXI_AWBURST    (M_AXI_AWBURST),
    .M_AXI_AWLOCK     (M_AXI_AWLOCK),
    .M_AXI_AWCACHE    (M_AXI_AWCACHE),
    .M_AXI_AWPROT     (M_AXI_AWPROT),
    .M_AXI_AWQOS      (M_AXI_AWQOS),
    .M_AXI_AWVALID    (M_AXI_AWVALID),
    .M_AXI_AWREADY    (M_AXI_AWREADY),
    .M_AXI_WDATA      (M_AXI_WDATA),
    .M_AXI_WSTRB      (M_AXI_WSTRB),
    .M_AXI_WLAST      (M_AXI_WLAST),
    .M_AXI_WVALID     (M_AXI_WVALID),
    .M_AXI_WREADY     (M_AXI_WREADY),
    .M_AXI_BID        (M_AXI_BID),
    .M_AXI_BRESP      (M_AXI_BRESP),
    .M_AXI_BVALID     (M_AXI_BVALID),
    .M_AXI_BREADY     (M_AXI_BREADY)
);

endmodule
