`include "ELEM_defines.vh"
//-----------------------------------------------------------------
// elem_mcif.v —— Elementwise 专用 MCIF(1 读 + 1 写),无复用、无 tie-0。纯连线,把两个 common 模块包成一个。
//   读:mcif_rd_1r(0=dat)→ AR/R    写:mcif_wr_1w(0=Elem 写回)→ AW/W/B
//   由 elem_group(elem_group.v)例化;包格式见 common/mcif/common_mcif_share.v 文件头。
//   参数 log2_AXI_BURST_LEN 只决定本模块的包宽和 AWLEN / ARLEN 端口宽;它没有传给 mcif_rd_1r / mcif_wr_1w,
//   那两个模块内部直接用宏 `log2_AXI_BURST_LEN,所以这个参数不能在例化处单独改成别的值。
//-----------------------------------------------------------------
module elem_mcif #
(
    parameter M_AXI_ID_WIDTH     = 4,                   // AXI ID 位宽;AWID / ARID 恒 0
    parameter M_AXI_DATA_WIDTH   = 256,      // AXI 数据宽 = 一拍数据宽(16 × TOUT)
    parameter log2_AXI_BURST_LEN = `log2_AXI_BURST_LEN  // 只决定包宽和 AWLEN / ARLEN 宽,不传给两个子模块
)
(
    input clk,    // 时钟
    input rst_n,  // 复位,低有效

    // 1 读口
    input rd_req_vld0, output rd_req_rdy0, input [log2_AXI_BURST_LEN+32+32-1:0]rd_req_pkt0,  // 读命令包 {拍数-1, 基址[31:0], 偏移[31:0]},ARADDR = 基址 + 偏移(字节);rdy = 命令 FIFO 未满
    output rd_resp_vld0, input rd_resp_rdy0, output [M_AXI_DATA_WIDTH-1:0]rd_resp_pkt0, input rd_fifo_pop0,  // 读响应组合直通 R 通道;rd_fifo_pop0 每拉高一拍归还 1 个读 credit

    // 1 写口
    input wr_req_vld0, output wr_req_rdy0,  // 写口;rdy 随包最高位看命令 FIFO 或数据 FIFO 是否未满
    input [2+log2_AXI_BURST_LEN+32+M_AXI_DATA_WIDTH-1:0]wr_req_pkt0, output wr_rsp_complete0,  // 写包:最高位 1 = 命令 {1, 0…, 基址, nonposted, 拍数-1, 偏移},0 = 数据 {0…, 一拍数据};wr_rsp_complete0 = nonposted 突发最后一拍 W 握手的单拍脉冲(不是 B 响应)

    // AW channel
    output [M_AXI_ID_WIDTH-1:0]     M_AXI_AWID,     // 恒 0
    output [32-1:0]                 M_AXI_AWADDR,   // = 写命令的基址 + 偏移(字节)
    output [log2_AXI_BURST_LEN-1:0] M_AXI_AWLEN,    // 拍数 - 1
    output [2:0]                    M_AXI_AWSIZE,   // 常数 $clog2(字节数-1)
    output [1:0]                    M_AXI_AWBURST,  // 恒 2'b01(INCR)
    output                          M_AXI_AWLOCK,   // 恒 0
    output [3:0]                    M_AXI_AWCACHE,  // 恒 4'b0010
    output [2:0]                    M_AXI_AWPROT,   // 恒 0
    output [3:0]                    M_AXI_AWQOS,    // 恒 0
    output                          M_AXI_AWVALID,  // 写地址通道:有效
    input                           M_AXI_AWREADY,  // 写地址通道:就绪
    // Wr channel
    output [M_AXI_DATA_WIDTH-1:0]   M_AXI_WDATA,    // 写数据通道:数据
    output [M_AXI_DATA_WIDTH/8-1:0] M_AXI_WSTRB,    // 全 1
    output                          M_AXI_WLAST,    // 按 AW 时记下的突发长度数拍给出
    output                          M_AXI_WVALID,   // 写数据通道:有效
    input                           M_AXI_WREADY,   // 写数据通道:就绪
    input  [M_AXI_ID_WIDTH-1:0]     M_AXI_BID,      // 不看
    input  [1:0]                    M_AXI_BRESP,    // 不看,写错误不上报
    input                           M_AXI_BVALID,   // 写响应通道:有效
    output                          M_AXI_BREADY,   // 看到 BVALID 的下一拍拉高一拍
    // AR channel
    output [M_AXI_ID_WIDTH-1:0]     M_AXI_ARID,     // 恒 0
    output [32-1:0]                 M_AXI_ARADDR,   // = 读命令的基址 + 偏移(字节)
    output [log2_AXI_BURST_LEN-1:0] M_AXI_ARLEN,    // 拍数 - 1
    output [2:0]                    M_AXI_ARSIZE,   // 常数 $clog2(字节数-1)
    output [1:0]                    M_AXI_ARBURST,  // 恒 2'b01(INCR)
    output                          M_AXI_ARLOCK,   // 恒 0
    output [3:0]                    M_AXI_ARCACHE,  // 恒 4'b0010
    output [2:0]                    M_AXI_ARPROT,   // 恒 0
    output [3:0]                    M_AXI_ARQOS,    // 恒 0
    output                          M_AXI_ARVALID,  // 读地址通道:有效
    input                           M_AXI_ARREADY,  // 读地址通道:就绪
    // Rd channel
    input  [M_AXI_ID_WIDTH-1:0]     M_AXI_RID,      // 不看
    input  [M_AXI_DATA_WIDTH-1:0]   M_AXI_RDATA,    // 读数据通道:数据
    input  [1:0]                    M_AXI_RRESP,    // 不看,读错误不上报
    input                           M_AXI_RLAST,    // 不看,使用方自己数拍
    input                           M_AXI_RVALID,   // 读数据通道:有效
    output                          M_AXI_RREADY    // 读数据通道:就绪
);

mcif_rd_1r #(.M_AXI_ID_WIDTH(M_AXI_ID_WIDTH), .M_AXI_DATA_WIDTH(M_AXI_DATA_WIDTH)) u_mcif_rd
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
