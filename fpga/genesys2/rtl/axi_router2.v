//-----------------------------------------------------------------
// axi_router2.v —— 1 主 2 从 AXI4 地址分流(阶段②:boot ROM 窗口 vs DDR)
//-----------------------------------------------------------------
// 判据:addr[31:24]==WIN_HI8 → 从口 B(boot ROM);否则 → 从口 A(DDR)。
// 读写通道各自独立锁定:AR 接受后锁到目标直到 RLAST,AW 锁到 B 应答,
// 期间去往另一目标的新请求被反压(boot ROM 只在装载期用,性能无所谓,换简单)。
// 信号子集与 biriscv_soc mem_* 口一致(无 size/cache/prot,整拍 burst)。
//-----------------------------------------------------------------
module axi_router2
#(
     parameter integer DATA_WIDTH = 256
    ,parameter [7:0]   WIN_HI8    = 8'h8F     // 从口 B 的地址高 8 位
)
(
     input                       clk_i        // 时钟
    ,input                       rst_i        // 复位,高有效
    // ---- 主侧(来自 SoC mem_*) ----
    ,input                       s_awvalid_i  // 写地址通道:有效
    ,input  [ 31:0]              s_awaddr_i   // 写地址通道:首拍地址
    ,input  [  3:0]              s_awid_i     // 写地址通道:事务 ID
    ,input  [  7:0]              s_awlen_i    // 写地址通道:突发拍数 - 1
    ,input  [  1:0]              s_awburst_i  // 写地址通道:突发类型
    ,output                      s_awready_o  // 写地址通道:就绪
    ,input                       s_wvalid_i   // 写数据通道:有效
    ,input  [DATA_WIDTH-1:0]     s_wdata_i    // 写数据通道:数据
    ,input  [DATA_WIDTH/8-1:0]   s_wstrb_i    // 写数据通道:字节选通
    ,input                       s_wlast_i    // 写数据通道:突发的最后一拍
    ,output                      s_wready_o   // 写数据通道:就绪
    ,output                      s_bvalid_o   // 写响应通道:有效
    ,output [  1:0]              s_bresp_o    // 写响应通道:响应码
    ,output [  3:0]              s_bid_o      // 写响应通道:事务 ID
    ,input                       s_bready_i   // 写响应通道:就绪
    ,input                       s_arvalid_i  // 读地址通道:有效
    ,input  [ 31:0]              s_araddr_i   // 读地址通道:首拍地址
    ,input  [  3:0]              s_arid_i     // 读地址通道:事务 ID
    ,input  [  7:0]              s_arlen_i    // 读地址通道:突发拍数 - 1
    ,input  [  1:0]              s_arburst_i  // 读地址通道:突发类型
    ,output                      s_arready_o  // 读地址通道:就绪
    ,output                      s_rvalid_o   // 读数据通道:有效
    ,output [DATA_WIDTH-1:0]     s_rdata_o    // 读数据通道:数据
    ,output [  1:0]              s_rresp_o    // 读数据通道:响应码
    ,output [  3:0]              s_rid_o      // 读数据通道:事务 ID
    ,output                      s_rlast_o    // 读数据通道:突发的最后一拍
    ,input                       s_rready_i   // 读数据通道:就绪
    // ---- 从口 A(DDR,经 axi_cdc) ----
    ,output                      a_awvalid_o  // 写地址通道:有效
    ,output [ 31:0]              a_awaddr_o   // 写地址通道:首拍地址
    ,output [  3:0]              a_awid_o     // 写地址通道:事务 ID
    ,output [  7:0]              a_awlen_o    // 写地址通道:突发拍数 - 1
    ,output [  1:0]              a_awburst_o  // 写地址通道:突发类型
    ,input                       a_awready_i  // 写地址通道:就绪
    ,output                      a_wvalid_o   // 写数据通道:有效
    ,output [DATA_WIDTH-1:0]     a_wdata_o    // 写数据通道:数据
    ,output [DATA_WIDTH/8-1:0]   a_wstrb_o    // 写数据通道:字节选通
    ,output                      a_wlast_o    // 写数据通道:突发的最后一拍
    ,input                       a_wready_i   // 写数据通道:就绪
    ,input                       a_bvalid_i   // 写响应通道:有效
    ,input  [  1:0]              a_bresp_i    // 写响应通道:响应码
    ,input  [  3:0]              a_bid_i      // 写响应通道:事务 ID
    ,output                      a_bready_o   // 写响应通道:就绪
    ,output                      a_arvalid_o  // 读地址通道:有效
    ,output [ 31:0]              a_araddr_o   // 读地址通道:首拍地址
    ,output [  3:0]              a_arid_o     // 读地址通道:事务 ID
    ,output [  7:0]              a_arlen_o    // 读地址通道:突发拍数 - 1
    ,output [  1:0]              a_arburst_o  // 读地址通道:突发类型
    ,input                       a_arready_i  // 读地址通道:就绪
    ,input                       a_rvalid_i   // 读数据通道:有效
    ,input  [DATA_WIDTH-1:0]     a_rdata_i    // 读数据通道:数据
    ,input  [  1:0]              a_rresp_i    // 读数据通道:响应码
    ,input  [  3:0]              a_rid_i      // 读数据通道:事务 ID
    ,input                       a_rlast_i    // 读数据通道:突发的最后一拍
    ,output                      a_rready_o   // 读数据通道:就绪
    // ---- 从口 B(boot ROM) ----
    ,output                      b_awvalid_o  // 写地址通道:有效
    ,output [ 31:0]              b_awaddr_o   // 写地址通道:首拍地址
    ,output [  3:0]              b_awid_o     // 写地址通道:事务 ID
    ,output [  7:0]              b_awlen_o    // 写地址通道:突发拍数 - 1
    ,output [  1:0]              b_awburst_o  // 写地址通道:突发类型
    ,input                       b_awready_i  // 写地址通道:就绪
    ,output                      b_wvalid_o   // 写数据通道:有效
    ,output [DATA_WIDTH-1:0]     b_wdata_o    // 写数据通道:数据
    ,output [DATA_WIDTH/8-1:0]   b_wstrb_o    // 写数据通道:字节选通
    ,output                      b_wlast_o    // 写数据通道:突发的最后一拍
    ,input                       b_wready_i   // 写数据通道:就绪
    ,input                       b_bvalid_i   // 写响应通道:有效
    ,input  [  1:0]              b_bresp_i    // 写响应通道:响应码
    ,input  [  3:0]              b_bid_i      // 写响应通道:事务 ID
    ,output                      b_bready_o   // 写响应通道:就绪
    ,output                      b_arvalid_o  // 读地址通道:有效
    ,output [ 31:0]              b_araddr_o   // 读地址通道:首拍地址
    ,output [  3:0]              b_arid_o     // 读地址通道:事务 ID
    ,output [  7:0]              b_arlen_o    // 读地址通道:突发拍数 - 1
    ,output [  1:0]              b_arburst_o  // 读地址通道:突发类型
    ,input                       b_arready_i  // 读地址通道:就绪
    ,input                       b_rvalid_i   // 读数据通道:有效
    ,input  [DATA_WIDTH-1:0]     b_rdata_i    // 读数据通道:数据
    ,input  [  1:0]              b_rresp_i    // 读数据通道:响应码
    ,input  [  3:0]              b_rid_i      // 读数据通道:事务 ID
    ,input                       b_rlast_i    // 读数据通道:突发的最后一拍
    ,output                      b_rready_o   // 读数据通道:就绪
);

//------------- 读通道:AR 锁定目标直到 RLAST -------------
reg        r_busy_q, r_tgt_q;                // tgt:0=A 1=B
wire       ar_tgt_w  = (s_araddr_i[31:24] == WIN_HI8);
wire       ar_fire_w = s_arvalid_i && s_arready_o;

always @(posedge clk_i or posedge rst_i) begin
    if (rst_i)                                r_busy_q <= 1'b0;
    else if (ar_fire_w)                       begin r_busy_q <= 1'b1; r_tgt_q <= ar_tgt_w; end
    else if (s_rvalid_o && s_rready_i && s_rlast_o) r_busy_q <= 1'b0;
end

assign s_arready_o = !r_busy_q && (ar_tgt_w ? b_arready_i : a_arready_i);
assign a_arvalid_o = s_arvalid_i && !r_busy_q && !ar_tgt_w;
assign b_arvalid_o = s_arvalid_i && !r_busy_q &&  ar_tgt_w;
assign a_araddr_o = s_araddr_i;  assign b_araddr_o = s_araddr_i;
assign a_arid_o   = s_arid_i;    assign b_arid_o   = s_arid_i;
assign a_arlen_o  = s_arlen_i;   assign b_arlen_o  = s_arlen_i;
assign a_arburst_o= s_arburst_i; assign b_arburst_o= s_arburst_i;

wire r_from_b = r_busy_q && r_tgt_q;
assign s_rvalid_o = r_from_b ? b_rvalid_i : (r_busy_q ? a_rvalid_i : 1'b0);
assign s_rdata_o  = r_from_b ? b_rdata_i  : a_rdata_i;
assign s_rresp_o  = r_from_b ? b_rresp_i  : a_rresp_i;
assign s_rid_o    = r_from_b ? b_rid_i    : a_rid_i;
assign s_rlast_o  = r_from_b ? b_rlast_i  : a_rlast_i;
assign a_rready_o = r_busy_q && !r_tgt_q && s_rready_i;
assign b_rready_o = r_from_b && s_rready_i;

//------------- 写通道:AW 锁定目标直到 B 应答 -------------
reg        w_busy_q, w_tgt_q;
wire       aw_tgt_w  = (s_awaddr_i[31:24] == WIN_HI8);
wire       aw_fire_w = s_awvalid_i && s_awready_o;

always @(posedge clk_i or posedge rst_i) begin
    if (rst_i)                                 w_busy_q <= 1'b0;
    else if (aw_fire_w)                        begin w_busy_q <= 1'b1; w_tgt_q <= aw_tgt_w; end
    else if (s_bvalid_o && s_bready_i)         w_busy_q <= 1'b0;
end

assign s_awready_o = !w_busy_q && (aw_tgt_w ? b_awready_i : a_awready_i);
assign a_awvalid_o = s_awvalid_i && !w_busy_q && !aw_tgt_w;
assign b_awvalid_o = s_awvalid_i && !w_busy_q &&  aw_tgt_w;
assign a_awaddr_o = s_awaddr_i;  assign b_awaddr_o = s_awaddr_i;
assign a_awid_o   = s_awid_i;    assign b_awid_o   = s_awid_i;
assign a_awlen_o  = s_awlen_i;   assign b_awlen_o  = s_awlen_i;
assign a_awburst_o= s_awburst_i; assign b_awburst_o= s_awburst_i;

wire w_to_b = w_busy_q && w_tgt_q;
assign a_wvalid_o = s_wvalid_i && w_busy_q && !w_tgt_q;
assign b_wvalid_o = s_wvalid_i && w_to_b;
assign a_wdata_o = s_wdata_i;  assign b_wdata_o = s_wdata_i;
assign a_wstrb_o = s_wstrb_i;  assign b_wstrb_o = s_wstrb_i;
assign a_wlast_o = s_wlast_i;  assign b_wlast_o = s_wlast_i;
assign s_wready_o = w_busy_q && (w_tgt_q ? b_wready_i : a_wready_i);

assign s_bvalid_o = w_to_b ? b_bvalid_i : (w_busy_q ? a_bvalid_i : 1'b0);
assign s_bresp_o  = w_to_b ? b_bresp_i  : a_bresp_i;
assign s_bid_o    = w_to_b ? b_bid_i    : a_bid_i;
assign a_bready_o = w_busy_q && !w_tgt_q && s_bready_i;
assign b_bready_o = w_to_b && s_bready_i;

endmodule
