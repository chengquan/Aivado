`include "ELEM_defines.vh"
//=================================================================
// elem_group —— 逐元素组:elem / filter 两个独立算子共用一个 MCIF(1 读 1 写)。
//
// 两个各是独立算子:自己的控制窗口、start、done。
//
// 组里有什么:
//   elem_shell / filter_shell  各自的 <op>_csr + <op>_ctrl_top;DISABLE_FILTER 裁掉的换成 common_axi_lite_stub。
//   common_mcif_share          放行与总线归属;客户号 0 elem > 1 filter。
//                              两个同时 working 时 MCIF 输出全 0、两边都挂,所以要互锁:
//                              filter 的 start 等 elem 做完再放行(反之亦然)。
//   elem_mcif                  1 读 1 写。
//
// EL_TOUT_T* 仍是组的宏(两个算子共用一个 MCIF,数据宽必须一样)。
//=================================================================
module elem_group #(
    parameter M_AXI_ID_WIDTH         = 4,                   // DMA 主口的 ID 宽
    parameter M_AXI_DATA_WIDTH       = 256,      // DMA 数据宽,必须等于 16 × ELEM_TOUT(平铺顶层用 EL_AXI_DAT_WIDTH 覆盖)
    parameter ELEM_TOUT              = `Tout,               // 两个算子共用的每拍通道数(共用一个 MCIF,所以必须相同)
    parameter ELEM_FILTER_WT_MAX_NUM = `CONV1D_MAX_WT_NUM,  // filter 片上 1D 卷积权重最多几个
    parameter log2_AXI_BURST_LEN     = `log2_AXI_BURST_LEN  // 命令包里 len 字段的位宽
) (
    input                           clk,                   // 时钟
    input                           rst_n,                 // 复位,低有效(组内同步释放)
    // ---- elem 的控制窗口(AXI-Lite 从口;布局见 docs/csr/elem_csr.md) ----
    input                           elem_S_AXI_AWVALID,
    output                          elem_S_AXI_AWREADY,
    input  [31:0]                   elem_S_AXI_AWADDR,
    input  [31:0]                   elem_S_AXI_WDATA,
    input                           elem_S_AXI_WVALID,
    output                          elem_S_AXI_WREADY,
    input  [3:0]                    elem_S_AXI_WSTRB,
    output [1:0]                    elem_S_AXI_BRESP,
    output                          elem_S_AXI_BVALID,
    input                           elem_S_AXI_BREADY,
    input                           elem_S_AXI_ARVALID,
    output                          elem_S_AXI_ARREADY,
    input  [31:0]                   elem_S_AXI_ARADDR,
    output [31:0]                   elem_S_AXI_RDATA,
    output [1:0]                    elem_S_AXI_RRESP,
    output                          elem_S_AXI_RVALID,
    input                           elem_S_AXI_RREADY,
    // ---- filter 的控制窗口(AXI-Lite 从口;布局见 docs/csr/filter_csr.md) ----
    input                           filter_S_AXI_AWVALID,
    output                          filter_S_AXI_AWREADY,
    input  [31:0]                   filter_S_AXI_AWADDR,
    input  [31:0]                   filter_S_AXI_WDATA,
    input                           filter_S_AXI_WVALID,
    output                          filter_S_AXI_WREADY,
    input  [3:0]                    filter_S_AXI_WSTRB,
    output [1:0]                    filter_S_AXI_BRESP,
    output                          filter_S_AXI_BVALID,
    input                           filter_S_AXI_BREADY,
    input                           filter_S_AXI_ARVALID,
    output                          filter_S_AXI_ARREADY,
    input  [31:0]                   filter_S_AXI_ARADDR,
    output [31:0]                   filter_S_AXI_RDATA,
    output [1:0]                    filter_S_AXI_RRESP,
    output                          filter_S_AXI_RVALID,
    input                           filter_S_AXI_RREADY,
    // ---- 各算子 STATUS.done 的电平(给顶层的中断边沿检测) ----
    output                          elem_done_o,
    output                          filter_done_o,
    // ---- AXI4 主口(DMA),经 elem_mcif ----
    output [M_AXI_ID_WIDTH-1:0]     M_AXI_AWID,            // 恒 0
    output [31:0]                   M_AXI_AWADDR,
    output [7:0]                    M_AXI_AWLEN,           // 只驱动低 log2_AXI_BURST_LEN 位,高位补 0
    output [2:0]                    M_AXI_AWSIZE,
    output [1:0]                    M_AXI_AWBURST,
    output                          M_AXI_AWLOCK,
    output [3:0]                    M_AXI_AWCACHE,
    output [2:0]                    M_AXI_AWPROT,
    output [3:0]                    M_AXI_AWQOS,
    output                          M_AXI_AWVALID,
    input                           M_AXI_AWREADY,
    output [M_AXI_DATA_WIDTH-1:0]   M_AXI_WDATA,
    output [M_AXI_DATA_WIDTH/8-1:0] M_AXI_WSTRB,           // 恒全 1
    output                          M_AXI_WLAST,
    output                          M_AXI_WVALID,
    input                           M_AXI_WREADY,
    input  [M_AXI_ID_WIDTH-1:0]     M_AXI_BID,             // 不看
    input  [1:0]                    M_AXI_BRESP,           // [1] 为 1 进 grp_bus_err
    input                           M_AXI_BVALID,
    output                          M_AXI_BREADY,
    output [M_AXI_ID_WIDTH-1:0]     M_AXI_ARID,
    output [31:0]                   M_AXI_ARADDR,
    output [7:0]                    M_AXI_ARLEN,           // 只驱动低 log2_AXI_BURST_LEN 位,高位补 0
    output [2:0]                    M_AXI_ARSIZE,
    output [1:0]                    M_AXI_ARBURST,
    output                          M_AXI_ARLOCK,
    output [3:0]                    M_AXI_ARCACHE,
    output [2:0]                    M_AXI_ARPROT,
    output [3:0]                    M_AXI_ARQOS,
    output                          M_AXI_ARVALID,
    input                           M_AXI_ARREADY,
    input  [M_AXI_ID_WIDTH-1:0]     M_AXI_RID,
    input  [M_AXI_DATA_WIDTH-1:0]   M_AXI_RDATA,
    input  [1:0]                    M_AXI_RRESP,           // [1] 为 1 进 grp_bus_err
    input                           M_AXI_RLAST,
    input                           M_AXI_RVALID,
    output                          M_AXI_RREADY
);

// 访存口的读 / 写响应出错:R 或 B 握手那一拍 RESP[1] = 1(SLVERR / DECERR)。组里的算子共用这个口,一次只跑一个,
//   所以出错算到「最近一次起跑的那个」头上(berr_owner,独热;写响应可能在 done 之后几拍才回来,那时它已不 busy,
//   但还没有别的算子起跑,照样归它)。
wire grp_bus_err = (M_AXI_RVALID & M_AXI_RREADY & M_AXI_RRESP[1]) | (M_AXI_BVALID & M_AXI_BREADY & M_AXI_BRESP[1]);
//=== 1. 复位同步 ======================================================
wire sync_rst_n;
common_misc_sync_async_reset u_sync_async_reset (
    .clk              (clk),
    .rst_n            (rst_n),
    .sync_async_rst_n (sync_rst_n)
);

//=== 2. 客户线(客户号 = 优先级,0 最高:0 elem, 1 filter) ======
localparam N = 2;
localparam RQ_W = log2_AXI_BURST_LEN+64;            // 读请求包位宽
localparam WR_W = 2+log2_AXI_BURST_LEN+32+M_AXI_DATA_WIDTH;  // 写请求包位宽
wire [N-1:0]                c_start, c_launch, c_working;
reg  [1:0] berr_owner;
always @(posedge clk or negedge sync_rst_n)
    if (~sync_rst_n)  berr_owner <= 2'd0;
    else if (|c_start) berr_owner <= c_start;   // 一拍只会有一个起跑
wire [N-1:0]                c_rd_req_vld, c_rd_req_rdy, c_rd_resp_vld, c_rd_resp_rdy, c_rd_fifo_pop;
wire [N*RQ_W-1:0]           c_rd_req_pkt;
wire [M_AXI_DATA_WIDTH-1:0] c_rd_resp_pkt;
wire [N-1:0]                c_wt_req_vld, c_wt_req_rdy, c_wt_resp_vld, c_wt_resp_rdy, c_wt_fifo_pop;
wire [N*RQ_W-1:0]           c_wt_req_pkt;
wire [M_AXI_DATA_WIDTH-1:0] c_wt_resp_pkt;
wire [N-1:0]                c_wr_req_vld, c_wr_req_rdy, c_wr_rsp_complete;
wire [N*WR_W-1:0]           c_wr_req_pkt;

// 不用权重读通道的客户:请求恒 0(common_mcif_share 按 HAS_WT 也不看它们)
assign c_wt_req_vld[0] = 1'b0; assign c_wt_req_pkt[0*RQ_W +: RQ_W] = {RQ_W{1'b0}};
assign c_wt_resp_rdy[0] = 1'b0; assign c_wt_fifo_pop[0] = 1'b0;
assign c_wt_req_vld[1] = 1'b0; assign c_wt_req_pkt[1*RQ_W +: RQ_W] = {RQ_W{1'b0}};
assign c_wt_resp_rdy[1] = 1'b0; assign c_wt_fifo_pop[1] = 1'b0;

//=== 3. 各算子(DISABLE_* 裁掉的换成 common_axi_lite_stub,客户线接 0) ==========
// ---- 客户 0:elem ----
elem_shell #(.TOUT(ELEM_TOUT), .log2_AXI_BURST_LEN(log2_AXI_BURST_LEN)) u_elem (
    .clk             (clk),
    .rst_n           (sync_rst_n),
    .S_AXI_AWVALID   (elem_S_AXI_AWVALID),
    .S_AXI_AWREADY   (elem_S_AXI_AWREADY),
    .S_AXI_AWADDR    (elem_S_AXI_AWADDR),
    .S_AXI_WDATA     (elem_S_AXI_WDATA),
    .S_AXI_WVALID    (elem_S_AXI_WVALID),
    .S_AXI_WREADY    (elem_S_AXI_WREADY),
    .S_AXI_WSTRB     (elem_S_AXI_WSTRB),
    .S_AXI_BRESP     (elem_S_AXI_BRESP),
    .S_AXI_BVALID    (elem_S_AXI_BVALID),
    .S_AXI_BREADY    (elem_S_AXI_BREADY),
    .S_AXI_ARVALID   (elem_S_AXI_ARVALID),
    .S_AXI_ARREADY   (elem_S_AXI_ARREADY),
    .S_AXI_ARADDR    (elem_S_AXI_ARADDR),
    .S_AXI_RDATA     (elem_S_AXI_RDATA),
    .S_AXI_RRESP     (elem_S_AXI_RRESP),
    .S_AXI_RVALID    (elem_S_AXI_RVALID),
    .S_AXI_RREADY    (elem_S_AXI_RREADY),
    .start_o         (c_start[0]),
    .launch_i        (c_launch[0]),
    .working_o       (c_working[0]),
    .done_o          (elem_done_o),
    .bus_err_i       (grp_bus_err & berr_owner[0]),
    .rd_req_vld      (c_rd_req_vld[0]),
    .rd_req_rdy      (c_rd_req_rdy[0]),
    .rd_req_pkt      (c_rd_req_pkt[0*RQ_W +: RQ_W]),
    .rd_resp_vld     (c_rd_resp_vld[0]),
    .rd_resp_rdy     (c_rd_resp_rdy[0]),
    .rd_resp_pkt     (c_rd_resp_pkt),
    .rd_fifo_pop     (c_rd_fifo_pop[0]),
    .wr_req_vld      (c_wr_req_vld[0]),
    .wr_req_rdy      (c_wr_req_rdy[0]),
    .wr_req_pkt      (c_wr_req_pkt[0*WR_W +: WR_W]),
    .wr_rsp_complete (c_wr_rsp_complete[0])
);

// ---- 客户 1:filter ----
`ifndef DISABLE_FILTER
filter_shell #(.TOUT(ELEM_TOUT), .ELEM_FILTER_WT_MAX_NUM(ELEM_FILTER_WT_MAX_NUM), .log2_AXI_BURST_LEN(log2_AXI_BURST_LEN)) u_filter (
    .clk             (clk),
    .rst_n           (sync_rst_n),
    .S_AXI_AWVALID   (filter_S_AXI_AWVALID),
    .S_AXI_AWREADY   (filter_S_AXI_AWREADY),
    .S_AXI_AWADDR    (filter_S_AXI_AWADDR),
    .S_AXI_WDATA     (filter_S_AXI_WDATA),
    .S_AXI_WVALID    (filter_S_AXI_WVALID),
    .S_AXI_WREADY    (filter_S_AXI_WREADY),
    .S_AXI_WSTRB     (filter_S_AXI_WSTRB),
    .S_AXI_BRESP     (filter_S_AXI_BRESP),
    .S_AXI_BVALID    (filter_S_AXI_BVALID),
    .S_AXI_BREADY    (filter_S_AXI_BREADY),
    .S_AXI_ARVALID   (filter_S_AXI_ARVALID),
    .S_AXI_ARREADY   (filter_S_AXI_ARREADY),
    .S_AXI_ARADDR    (filter_S_AXI_ARADDR),
    .S_AXI_RDATA     (filter_S_AXI_RDATA),
    .S_AXI_RRESP     (filter_S_AXI_RRESP),
    .S_AXI_RVALID    (filter_S_AXI_RVALID),
    .S_AXI_RREADY    (filter_S_AXI_RREADY),
    .start_o         (c_start[1]),
    .launch_i        (c_launch[1]),
    .working_o       (c_working[1]),
    .done_o          (filter_done_o),
    .bus_err_i       (grp_bus_err & berr_owner[1]),
    .rd_req_vld      (c_rd_req_vld[1]),
    .rd_req_rdy      (c_rd_req_rdy[1]),
    .rd_req_pkt      (c_rd_req_pkt[1*RQ_W +: RQ_W]),
    .rd_resp_vld     (c_rd_resp_vld[1]),
    .rd_resp_rdy     (c_rd_resp_rdy[1]),
    .rd_resp_pkt     (c_rd_resp_pkt),
    .rd_fifo_pop     (c_rd_fifo_pop[1]),
    .wr_req_vld      (c_wr_req_vld[1]),
    .wr_req_rdy      (c_wr_req_rdy[1]),
    .wr_req_pkt      (c_wr_req_pkt[1*WR_W +: WR_W]),
    .wr_rsp_complete (c_wr_rsp_complete[1])
);
`else
common_axi_lite_stub u_filter_stub (
    .clk           (clk),
    .rst_n         (sync_rst_n),
    .S_AXI_AWVALID (filter_S_AXI_AWVALID),
    .S_AXI_AWREADY (filter_S_AXI_AWREADY),
    .S_AXI_AWADDR  (filter_S_AXI_AWADDR),
    .S_AXI_WDATA   (filter_S_AXI_WDATA),
    .S_AXI_WVALID  (filter_S_AXI_WVALID),
    .S_AXI_WREADY  (filter_S_AXI_WREADY),
    .S_AXI_WSTRB   (filter_S_AXI_WSTRB),
    .S_AXI_BRESP   (filter_S_AXI_BRESP),
    .S_AXI_BVALID  (filter_S_AXI_BVALID),
    .S_AXI_BREADY  (filter_S_AXI_BREADY),
    .S_AXI_ARVALID (filter_S_AXI_ARVALID),
    .S_AXI_ARREADY (filter_S_AXI_ARREADY),
    .S_AXI_ARADDR  (filter_S_AXI_ARADDR),
    .S_AXI_RDATA   (filter_S_AXI_RDATA),
    .S_AXI_RRESP   (filter_S_AXI_RRESP),
    .S_AXI_RVALID  (filter_S_AXI_RVALID),
    .S_AXI_RREADY  (filter_S_AXI_RREADY)
);
assign c_start[1] = 1'b0; assign c_working[1] = 1'b0; assign filter_done_o = 1'b0;
assign c_rd_req_vld[1] = 1'b0; assign c_rd_req_pkt[1*RQ_W +: RQ_W] = {RQ_W{1'b0}};
assign c_rd_resp_rdy[1] = 1'b0; assign c_rd_fifo_pop[1] = 1'b0;
assign c_wr_req_vld[1] = 1'b0; assign c_wr_req_pkt[1*WR_W +: WR_W] = {WR_W{1'b0}};
`endif // DISABLE_FILTER

//=== 4. 仲裁(common_mcif_share)=======================================
localparam IDLE_DRAIN_DAT = 0;
localparam IDLE_DRAIN_WT  = 0;
wire                        m_rd_req_vld, m_rd_req_rdy, m_rd_resp_vld, m_rd_resp_rdy, m_rd_fifo_pop;
wire [RQ_W-1:0]             m_rd_req_pkt;
wire [M_AXI_DATA_WIDTH-1:0] m_rd_resp_pkt;
wire                        m_wt_req_vld, m_wt_req_rdy, m_wt_resp_vld, m_wt_resp_rdy, m_wt_fifo_pop;
wire [RQ_W-1:0]             m_wt_req_pkt;
wire [M_AXI_DATA_WIDTH-1:0] m_wt_resp_pkt;
wire                        m_wr_req_vld, m_wr_req_rdy, m_wr_rsp_complete;
wire [WR_W-1:0]             m_wr_req_pkt;
common_mcif_share #(
    .N              (N),
    .AXI_DW         (M_AXI_DATA_WIDTH),
    .LEN_W          (log2_AXI_BURST_LEN),
    .HAS_WT         (2'b00),
    .IDLE_DRAIN_DAT (IDLE_DRAIN_DAT),
    .IDLE_DRAIN_WT  (IDLE_DRAIN_WT)
) u_share (
    .clk               (clk),
    .rst_n             (sync_rst_n),
    .start_i           (c_start),
    .launch_o          (c_launch),
    .working_i         (c_working),
    .sel_o             (),
    .c_rd_req_vld      (c_rd_req_vld),
    .c_rd_req_rdy      (c_rd_req_rdy),
    .c_rd_req_pkt      (c_rd_req_pkt),
    .c_rd_resp_vld     (c_rd_resp_vld),
    .c_rd_resp_rdy     (c_rd_resp_rdy),
    .c_rd_resp_pkt     (c_rd_resp_pkt),
    .c_rd_fifo_pop     (c_rd_fifo_pop),
    .c_wt_req_vld      (c_wt_req_vld),
    .c_wt_req_rdy      (c_wt_req_rdy),
    .c_wt_req_pkt      (c_wt_req_pkt),
    .c_wt_resp_vld     (c_wt_resp_vld),
    .c_wt_resp_rdy     (c_wt_resp_rdy),
    .c_wt_resp_pkt     (c_wt_resp_pkt),
    .c_wt_fifo_pop     (c_wt_fifo_pop),
    .c_wr_req_vld      (c_wr_req_vld),
    .c_wr_req_rdy      (c_wr_req_rdy),
    .c_wr_req_pkt      (c_wr_req_pkt),
    .c_wr_rsp_complete (c_wr_rsp_complete),
    .m_rd_req_vld      (m_rd_req_vld),
    .m_rd_req_rdy      (m_rd_req_rdy),
    .m_rd_req_pkt      (m_rd_req_pkt),
    .m_rd_resp_vld     (m_rd_resp_vld),
    .m_rd_resp_rdy     (m_rd_resp_rdy),
    .m_rd_resp_pkt     (m_rd_resp_pkt),
    .m_rd_fifo_pop     (m_rd_fifo_pop),
    .m_wt_req_vld      (m_wt_req_vld),
    .m_wt_req_rdy      (m_wt_req_rdy),
    .m_wt_req_pkt      (m_wt_req_pkt),
    .m_wt_resp_vld     (m_wt_resp_vld),
    .m_wt_resp_rdy     (m_wt_resp_rdy),
    .m_wt_resp_pkt     (m_wt_resp_pkt),
    .m_wt_fifo_pop     (m_wt_fifo_pop),
    .m_wr_req_vld      (m_wr_req_vld),
    .m_wr_req_rdy      (m_wr_req_rdy),
    .m_wr_req_pkt      (m_wr_req_pkt),
    .m_wr_rsp_complete (m_wr_rsp_complete)
);

// elem_mcif 只有一条读口:权重读通道没有客户,MCIF 侧恒静默
assign m_wt_req_rdy = 1'b0; assign m_wt_resp_vld = 1'b0; assign m_wt_resp_pkt = {M_AXI_DATA_WIDTH{1'b0}};

//=== 5. elem_mcif ====================================================
elem_mcif #(.M_AXI_ID_WIDTH(M_AXI_ID_WIDTH), .M_AXI_DATA_WIDTH(M_AXI_DATA_WIDTH), .log2_AXI_BURST_LEN(log2_AXI_BURST_LEN)) u_mcif (
    .clk              (clk),
    .rst_n            (sync_rst_n),
    .rd_req_vld0      (m_rd_req_vld),
    .rd_req_rdy0      (m_rd_req_rdy),
    .rd_req_pkt0      (m_rd_req_pkt),
    .rd_resp_vld0     (m_rd_resp_vld),
    .rd_resp_rdy0     (m_rd_resp_rdy),
    .rd_resp_pkt0     (m_rd_resp_pkt),
    .rd_fifo_pop0     (m_rd_fifo_pop),
    .wr_req_vld0      (m_wr_req_vld),
    .wr_req_rdy0      (m_wr_req_rdy),
    .wr_req_pkt0      (m_wr_req_pkt),
    .wr_rsp_complete0 (m_wr_rsp_complete),
    .M_AXI_AWID       (M_AXI_AWID),
    .M_AXI_AWADDR     (M_AXI_AWADDR),
    .M_AXI_AWLEN      (M_AXI_AWLEN[log2_AXI_BURST_LEN-1:0]),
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
    .M_AXI_BREADY     (M_AXI_BREADY),
    .M_AXI_ARID       (M_AXI_ARID),
    .M_AXI_ARADDR     (M_AXI_ARADDR),
    .M_AXI_ARLEN      (M_AXI_ARLEN[log2_AXI_BURST_LEN-1:0]),
    .M_AXI_ARSIZE     (M_AXI_ARSIZE),
    .M_AXI_ARBURST    (M_AXI_ARBURST),
    .M_AXI_ARLOCK     (M_AXI_ARLOCK),
    .M_AXI_ARCACHE    (M_AXI_ARCACHE),
    .M_AXI_ARPROT     (M_AXI_ARPROT),
    .M_AXI_ARQOS      (M_AXI_ARQOS),
    .M_AXI_ARVALID    (M_AXI_ARVALID),
    .M_AXI_ARREADY    (M_AXI_ARREADY),
    .M_AXI_RID        (M_AXI_RID),
    .M_AXI_RDATA      (M_AXI_RDATA),
    .M_AXI_RRESP      (M_AXI_RRESP),
    .M_AXI_RLAST      (M_AXI_RLAST),
    .M_AXI_RVALID     (M_AXI_RVALID),
    .M_AXI_RREADY     (M_AXI_RREADY)
);
assign M_AXI_AWLEN[7:log2_AXI_BURST_LEN] = {(8-log2_AXI_BURST_LEN){1'b0}};
assign M_AXI_ARLEN[7:log2_AXI_BURST_LEN] = {(8-log2_AXI_BURST_LEN){1'b0}};

endmodule
