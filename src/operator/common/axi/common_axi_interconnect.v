//-----------------------------------------------------------------
// common_axi_interconnect.v —— 动态 AXI 互联(类 Vivado AXI SmartConnect)
//-----------------------------------------------------------------
// N 个算子 master(各自位宽 MST_DW)→ 每路自动经 axi_width_resizer 收/放到统一总线宽 BUS_DW
// → axi_xbar_Nto1 仲裁 → 单个 BUS_DW M_AXI 出 DRAM。
//
//   MST_DW == BUS_DW : resizer 内部直通(零开销)
//   MST_DW >  BUS_DW : resizer 下采(宽算子,如 Tout=16 → 256,总线 128)
//   MST_DW <  BUS_DW : resizer 上采(axi_width_resizer 的升宽分支 g_up)
//
// ⚠ 本模块在设计里没有任何例化(只出现在几份 rtl*.f 清单和注释里):平铺顶层的生成器
//   top/gen_acc_top.py 是把 resizer 和 xbar 分别直接发射的,没有用这个包装。
//
// 本步先支持"所有 master 同一 MST_DW"(单参数);结构已为"每路不同位宽"预留(genvar 逐路例化
// resizer),后续把 MST_DW 换成 per-master 参数数组即可支持混合档位算子。slave 侧 flatten,
// 与 axi_xbar_Nto1 同风格,可直接替换 acc_<N>op_top 里的 axi_xbar_Nto1 实例。
//-----------------------------------------------------------------
`include "TOP_defines.vh"
`timescale 1ns/1ps
module common_axi_interconnect #
(
    parameter integer N_MST    = 4,               // 算子主口数
    parameter integer ID_WIDTH = 4,               // ID 位宽,resizer 与 xbar 共用
    parameter integer MST_DW   = 256,  // 算子侧位宽(随 Tout)
    parameter integer BUS_DW   = 128              // 统一总线/DRAM 位宽
)
(
    input                         clk,        // 时钟
    input                         rst_n,      // 复位,低有效

    // ===== N 个算子 M_AXI(slave 侧,各 MST_DW, flattened)=====
    input  [N_MST*ID_WIDTH-1:0]   S_AWID,     // 主口 i 占 [i*ID_WIDTH +: ID_WIDTH];S_* 都按这个规则打包,先进第 i 个 resizer
    input  [N_MST*32-1:0]         S_AWADDR,   // 写地址通道:首拍地址
    input  [N_MST*8-1:0]          S_AWLEN,    // 每口 8 位;变宽时 resizer 折算
    input  [N_MST*3-1:0]          S_AWSIZE,   // 变宽时 resizer 不看
    input  [N_MST*2-1:0]          S_AWBURST,  // 变宽时 resizer 不看
    input  [N_MST-1:0]            S_AWLOCK,   // 不经 resizer,直接送 xbar
    input  [N_MST*4-1:0]          S_AWCACHE,  // 不经 resizer,直接送 xbar
    input  [N_MST*3-1:0]          S_AWPROT,   // 不经 resizer,直接送 xbar
    input  [N_MST*4-1:0]          S_AWQOS,    // 不经 resizer,直接送 xbar
    input  [N_MST-1:0]            S_AWVALID,  // 写地址通道:有效
    output [N_MST-1:0]            S_AWREADY,  // 写地址通道:就绪
    input  [N_MST*MST_DW-1:0]     S_WDATA,    // 每口 MST_DW 位
    input  [N_MST*(MST_DW/8)-1:0] S_WSTRB,    // 每口 MST_DW/8 位
    input  [N_MST-1:0]            S_WLAST,    // 写数据通道:突发的最后一拍
    input  [N_MST-1:0]            S_WVALID,   // 写数据通道:有效
    output [N_MST-1:0]            S_WREADY,   // 写数据通道:就绪
    output [N_MST*ID_WIDTH-1:0]   S_BID,      // 写响应通道:事务 ID
    output [N_MST*2-1:0]          S_BRESP,    // 写响应通道:响应码
    output [N_MST-1:0]            S_BVALID,   // 写响应通道:有效
    input  [N_MST-1:0]            S_BREADY,   // 写响应通道:就绪
    input  [N_MST*ID_WIDTH-1:0]   S_ARID,     // 读地址通道:事务 ID
    input  [N_MST*32-1:0]         S_ARADDR,   // 读地址通道:首拍地址
    input  [N_MST*8-1:0]          S_ARLEN,    // 读地址通道:突发拍数 - 1
    input  [N_MST*3-1:0]          S_ARSIZE,   // 读地址通道:每拍字节数(log2)
    input  [N_MST*2-1:0]          S_ARBURST,  // 读地址通道:突发类型
    input  [N_MST-1:0]            S_ARLOCK,   // 不经 resizer,直接送 xbar
    input  [N_MST*4-1:0]          S_ARCACHE,  // 不经 resizer,直接送 xbar
    input  [N_MST*3-1:0]          S_ARPROT,   // 不经 resizer,直接送 xbar
    input  [N_MST*4-1:0]          S_ARQOS,    // 不经 resizer,直接送 xbar
    input  [N_MST-1:0]            S_ARVALID,  // 读地址通道:有效
    output [N_MST-1:0]            S_ARREADY,  // 读地址通道:就绪
    output [N_MST*ID_WIDTH-1:0]   S_RID,      // 读数据通道:事务 ID
    output [N_MST*MST_DW-1:0]     S_RDATA,    // 每口 MST_DW 位
    output [N_MST*2-1:0]          S_RRESP,    // 变宽时恒 0
    output [N_MST-1:0]            S_RLAST,    // 读数据通道:突发的最后一拍
    output [N_MST-1:0]            S_RVALID,   // 读数据通道:有效
    input  [N_MST-1:0]            S_RREADY,   // 读数据通道:就绪

    // ===== 合并后单 M_AXI(master 侧,BUS_DW,出 DRAM)=====
    output [ID_WIDTH-1:0]   M_AWID, output [31:0] M_AWADDR, output [7:0] M_AWLEN, output [2:0] M_AWSIZE,  // u_xbar 的 AW 出口;M_AWID 高 SEL_W 位是来源口号
    output [1:0] M_AWBURST, output M_AWLOCK, output [3:0] M_AWCACHE, output [2:0] M_AWPROT, output [3:0] M_AWQOS,  // u_xbar 原样转发
    output M_AWVALID, input M_AWREADY,                                                                             // 写地址通道:就绪
    output [BUS_DW-1:0] M_WDATA, output [BUS_DW/8-1:0] M_WSTRB, output M_WLAST, output M_WVALID, input M_WREADY,  // 每拍 BUS_DW 位
    input  [ID_WIDTH-1:0] M_BID, input [1:0] M_BRESP, input M_BVALID, output M_BREADY,  // u_xbar 不看 M_BID,按发出顺序路由 B
    output [ID_WIDTH-1:0]   M_ARID, output [31:0] M_ARADDR, output [7:0] M_ARLEN, output [2:0] M_ARSIZE,  // u_xbar 的 AR 出口;M_ARID 高 SEL_W 位是来源口号
    output [1:0] M_ARBURST, output M_ARLOCK, output [3:0] M_ARCACHE, output [2:0] M_ARPROT, output [3:0] M_ARQOS,                 // 读地址通道:QoS
    output M_ARVALID, input M_ARREADY,                                                                                            // 读地址通道:就绪
    input  [ID_WIDTH-1:0] M_RID, input [BUS_DW-1:0] M_RDATA, input [1:0] M_RRESP, input M_RLAST, input M_RVALID, output M_RREADY  // u_xbar 不看 M_RID,按发出顺序路由 R
);

    // ---- 每路 resizer 输出(已收到 BUS_DW)的 flatten 总线,接 xbar 的 slave 侧 ----
    wire [N_MST*ID_WIDTH-1:0]   b_awid, b_bid, b_arid, b_rid;
    wire [N_MST*32-1:0]         b_awaddr, b_araddr;
    wire [N_MST*8-1:0]          b_awlen, b_arlen;
    wire [N_MST*3-1:0]          b_awsize, b_awprot, b_arsize, b_arprot;
    wire [N_MST*2-1:0]          b_awburst, b_bresp, b_arburst, b_rresp;
    wire [N_MST*4-1:0]          b_awcache, b_awqos, b_arcache, b_arqos;
    wire [N_MST-1:0]            b_awlock, b_awvalid, b_awready, b_arlock, b_arvalid, b_arready;
    wire [N_MST*BUS_DW-1:0]     b_wdata, b_rdata;
    wire [N_MST*(BUS_DW/8)-1:0] b_wstrb;
    wire [N_MST-1:0]            b_wlast, b_wvalid, b_wready, b_bvalid, b_bready, b_rlast, b_rvalid, b_rready;

    // ---- 每路一个宽度转换器:算子 MST_DW → 总线 BUS_DW ----
    genvar i;
    generate
    for (i = 0; i < N_MST; i = i + 1) begin : g_rsz
        // AxLOCK/CACHE/PROT/QOS 宽度无关旁带:直接透传
        assign b_awlock[i] = S_AWLOCK[i]; assign b_awcache[i*4 +:4] = S_AWCACHE[i*4 +:4];
        assign b_awprot[i*3 +:3] = S_AWPROT[i*3 +:3]; assign b_awqos[i*4 +:4] = S_AWQOS[i*4 +:4];
        assign b_arlock[i] = S_ARLOCK[i]; assign b_arcache[i*4 +:4] = S_ARCACHE[i*4 +:4];
        assign b_arprot[i*3 +:3] = S_ARPROT[i*3 +:3]; assign b_arqos[i*4 +:4] = S_ARQOS[i*4 +:4];
        axi_width_resizer #(.ID_WIDTH(ID_WIDTH), .S_DW(MST_DW), .M_DW(BUS_DW)) u_rsz
        (
             .clk_i       (clk),
             .rst_i       (~rst_n)
            ,.s_awid_i    (S_AWID[i*ID_WIDTH +: ID_WIDTH])
            ,.s_awaddr_i  (S_AWADDR[i*32 +:32])
            ,.s_awlen_i   (S_AWLEN[i*8 +:8])
            ,.s_awsize_i  (S_AWSIZE[i*3 +:3])
            ,.s_awburst_i (S_AWBURST[i*2 +:2])
            ,.s_awvalid_i (S_AWVALID[i])
            ,.s_awready_o (S_AWREADY[i])
            ,.s_wdata_i   (S_WDATA[i*MST_DW +: MST_DW])
            ,.s_wstrb_i   (S_WSTRB[i*(MST_DW/8) +: (MST_DW/8)])
            ,.s_wlast_i   (S_WLAST[i])
            ,.s_wvalid_i  (S_WVALID[i])
            ,.s_wready_o  (S_WREADY[i])
            ,.s_bid_o     (S_BID[i*ID_WIDTH +: ID_WIDTH])
            ,.s_bresp_o   (S_BRESP[i*2 +:2])
            ,.s_bvalid_o  (S_BVALID[i])
            ,.s_bready_i  (S_BREADY[i])
            ,.s_arid_i    (S_ARID[i*ID_WIDTH +: ID_WIDTH])
            ,.s_araddr_i  (S_ARADDR[i*32 +:32])
            ,.s_arlen_i   (S_ARLEN[i*8 +:8])
            ,.s_arsize_i  (S_ARSIZE[i*3 +:3])
            ,.s_arburst_i (S_ARBURST[i*2 +:2])
            ,.s_arvalid_i (S_ARVALID[i])
            ,.s_arready_o (S_ARREADY[i])
            ,.s_rid_o     (S_RID[i*ID_WIDTH +: ID_WIDTH])
            ,.s_rdata_o   (S_RDATA[i*MST_DW +: MST_DW])
            ,.s_rresp_o   (S_RRESP[i*2 +:2])
            ,.s_rlast_o   (S_RLAST[i])
            ,.s_rvalid_o  (S_RVALID[i])
            ,.s_rready_i  (S_RREADY[i])
            ,.m_awid_o    (b_awid[i*ID_WIDTH +: ID_WIDTH])
            ,.m_awaddr_o  (b_awaddr[i*32 +:32])
            ,.m_awlen_o   (b_awlen[i*8 +:8])
            ,.m_awsize_o  (b_awsize[i*3 +:3])
            ,.m_awburst_o (b_awburst[i*2 +:2])
            ,.m_awvalid_o (b_awvalid[i])
            ,.m_awready_i (b_awready[i])
            ,.m_wdata_o   (b_wdata[i*BUS_DW +: BUS_DW])
            ,.m_wstrb_o   (b_wstrb[i*(BUS_DW/8) +: (BUS_DW/8)])
            ,.m_wlast_o   (b_wlast[i])
            ,.m_wvalid_o  (b_wvalid[i])
            ,.m_wready_i  (b_wready[i])
            ,.m_bid_i     (b_bid[i*ID_WIDTH +: ID_WIDTH])
            ,.m_bresp_i   (b_bresp[i*2 +:2])
            ,.m_bvalid_i  (b_bvalid[i])
            ,.m_bready_o  (b_bready[i])
            ,.m_arid_o    (b_arid[i*ID_WIDTH +: ID_WIDTH])
            ,.m_araddr_o  (b_araddr[i*32 +:32])
            ,.m_arlen_o   (b_arlen[i*8 +:8])
            ,.m_arsize_o  (b_arsize[i*3 +:3])
            ,.m_arburst_o (b_arburst[i*2 +:2])
            ,.m_arvalid_o (b_arvalid[i])
            ,.m_arready_i (b_arready[i])
            ,.m_rid_i     (b_rid[i*ID_WIDTH +: ID_WIDTH])
            ,.m_rdata_i   (b_rdata[i*BUS_DW +: BUS_DW])
            ,.m_rresp_i   (b_rresp[i*2 +:2])
            ,.m_rlast_i   (b_rlast[i])
            ,.m_rvalid_i  (b_rvalid[i])
            ,.m_rready_o  (b_rready[i])
        );
    end
    endgenerate

    // ---- 统一 BUS_DW 总线 → N→1 仲裁 → 单 M_AXI ----
    axi_xbar_Nto1 #(.N_MST(N_MST), .ID_WIDTH(ID_WIDTH), .DATA_WIDTH(BUS_DW)) u_xbar
    (
        .clk       (clk),
        .rst_n     (rst_n),
        .S_AWID    (b_awid),
        .S_AWADDR  (b_awaddr),
        .S_AWLEN   (b_awlen),
        .S_AWSIZE  (b_awsize),
        .S_AWBURST (b_awburst),
        .S_AWLOCK  (b_awlock),
        .S_AWCACHE (b_awcache),
        .S_AWPROT  (b_awprot),
        .S_AWQOS   (b_awqos),
        .S_AWVALID (b_awvalid),
        .S_AWREADY (b_awready),
        .S_WDATA   (b_wdata),
        .S_WSTRB   (b_wstrb),
        .S_WLAST   (b_wlast),
        .S_WVALID  (b_wvalid),
        .S_WREADY  (b_wready),
        .S_BID     (b_bid),
        .S_BRESP   (b_bresp),
        .S_BVALID  (b_bvalid),
        .S_BREADY  (b_bready),
        .S_ARID    (b_arid),
        .S_ARADDR  (b_araddr),
        .S_ARLEN   (b_arlen),
        .S_ARSIZE  (b_arsize),
        .S_ARBURST (b_arburst),
        .S_ARLOCK  (b_arlock),
        .S_ARCACHE (b_arcache),
        .S_ARPROT  (b_arprot),
        .S_ARQOS   (b_arqos),
        .S_ARVALID (b_arvalid),
        .S_ARREADY (b_arready),
        .S_RID     (b_rid),
        .S_RDATA   (b_rdata),
        .S_RRESP   (b_rresp),
        .S_RLAST   (b_rlast),
        .S_RVALID  (b_rvalid),
        .S_RREADY  (b_rready),
        .M_AWID    (M_AWID),
        .M_AWADDR  (M_AWADDR),
        .M_AWLEN   (M_AWLEN),
        .M_AWSIZE  (M_AWSIZE),
        .M_AWBURST (M_AWBURST),
        .M_AWLOCK  (M_AWLOCK),
        .M_AWCACHE (M_AWCACHE),
        .M_AWPROT  (M_AWPROT),
        .M_AWQOS   (M_AWQOS),
        .M_AWVALID (M_AWVALID),
        .M_AWREADY (M_AWREADY),
        .M_WDATA   (M_WDATA),
        .M_WSTRB   (M_WSTRB),
        .M_WLAST   (M_WLAST),
        .M_WVALID  (M_WVALID),
        .M_WREADY  (M_WREADY),
        .M_BID     (M_BID),
        .M_BRESP   (M_BRESP),
        .M_BVALID  (M_BVALID),
        .M_BREADY  (M_BREADY),
        .M_ARID    (M_ARID),
        .M_ARADDR  (M_ARADDR),
        .M_ARLEN   (M_ARLEN),
        .M_ARSIZE  (M_ARSIZE),
        .M_ARBURST (M_ARBURST),
        .M_ARLOCK  (M_ARLOCK),
        .M_ARCACHE (M_ARCACHE),
        .M_ARPROT  (M_ARPROT),
        .M_ARQOS   (M_ARQOS),
        .M_ARVALID (M_ARVALID),
        .M_ARREADY (M_ARREADY),
        .M_RID     (M_RID),
        .M_RDATA   (M_RDATA),
        .M_RRESP   (M_RRESP),
        .M_RLAST   (M_RLAST),
        .M_RVALID  (M_RVALID),
        .M_RREADY  (M_RREADY)
    );

endmodule
