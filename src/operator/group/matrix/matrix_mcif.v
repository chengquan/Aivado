`include "MATRIX_defines.vh"
`include "acc_dbg.vh"
//=================================================================
// matrix_mcif —— matrix 算子专用的 DMA 桥:2 个读口 + 1 个写口 → 一个 AXI4 主口。纯封装,没有复用逻辑。
//
// 谁例化它:matrix_group.v(matrix_group)的 u_mcif。
// 它例化:common/mcif 的 mcif_rd_2r(实例名 u_mcif_rd)→ AR / R,mcif_wr_1w(实例名 u_mcif_wr)→ AW / W / B。
//   testbench 按 u_mcif.u_mcif_rd.… 引用内部信号,这两个实例名不要改。
//
// 接口:
//   读口 0 = 特征数据,读口 1 = 权重(LN 的 γ / β、GEMM 的权重)。
//     请求包 {len, base[32], offset[32]}:mcif_rd_2r 发 ARADDR = base + offset,口 0 用 ARID 0、口 1 用 ARID 1,
//     响应按 RID[0] 分回两个口。rd_fifo_popN:消费者每收下一拍回一个脉冲,归还该口的读 credit
//     (credit 不够装下一条突发时 mcif_rd_2r 不发这条 AR)。
//   写口 0:包最高位 = 1 是命令 {1, 0…, base[32], nonposted, len, offset[32]},= 0 是数据拍;
//     wr_rsp_complete0 在带 nonposted 的那条突发最后一拍 W 握手时为 1(一拍)。
//
// 参数:M_AXI_DATA_WIDTH 是数据宽。
// 7 根 dbg_mcif* 是 ILA 探针(`ACC_DBG_PROBE,见 common/acc_dbg.vh)。
//
// ★ACC_WT_HP3(multi-hp 研究,默认不定义;不定义时电路与原来逐字相同):读口 1(权重)不再和读口 0 共用 u_mcif_rd,
//   改由单口的 u_mcif_rd_wt(mcif_rd_1r)发 AR,从第二个只读主口 W_AXI_AR* / W_AXI_R* 出去,一路透传到板级顶层接 PS 的 HP3。
//   u_mcif_rd 的口 1 输入接死(没有请求)。credit:MCIF_WT_CREDIT_4X 时 4 个突发,否则和口 0 一样(`MCIF_RD_CREDIT_NUM)。
// ★ACC_GEMM_WT_RD512(GEMM 宽装载,默认不定义;不定义时电路与原来逐字相同):多一个读口 2,只给 GEMM 的 F2W + FP16 权重,
//   一拍 512 位(相邻两行)。u_mcif_rd_w2(mcif_rd_1r,512 位,credit 2 个 64 拍突发)发 AR,先过 4 KB 拆分器
//   (axi_rd_4kb_split,512 位;平台的 axi_rd_2path 要求不跨页),再从 G_AXI_* 出去,在平铺顶层并进平台的 512 位读通路
//   (dmax_* → axi_rd_2path → HP2 / HP3)。读口 0 / 1 不变。地址 64 字节对齐由 gemm_shell 的起跑检查保证。
//=================================================================
module matrix_mcif #
(
    parameter M_AXI_ID_WIDTH     = 4,                   // AXI ID 位宽
    parameter M_AXI_DATA_WIDTH   = 256,      // 起作用的数据宽
    parameter log2_AXI_BURST_LEN = `log2_AXI_BURST_LEN  // 命令包里 len 字段的位宽 = log2(AXI_BURST_LEN)
)
(
    input clk,    // 时钟
    input rst_n,  // 复位,低有效

    // 2 读口
    input rd_req_vld0, output rd_req_rdy0, input [log2_AXI_BURST_LEN+32+32-1:0]rd_req_pkt0,  // 读口 0(特征数据):pkt = {len, 基址[31:0], 偏移[31:0]},ARID 0
    output rd_resp_vld0, input rd_resp_rdy0, output [M_AXI_DATA_WIDTH-1:0]rd_resp_pkt0, input rd_fifo_pop0,  // 读口 0 响应:pkt 是一拍数据;pop 每收下一拍给一拍
    input rd_req_vld1, output rd_req_rdy1, input [log2_AXI_BURST_LEN+32+32-1:0]rd_req_pkt1,  // 读口 1(权重):包格式同口 0,ARID 1
    output rd_resp_vld1, input rd_resp_rdy1, output [M_AXI_DATA_WIDTH-1:0]rd_resp_pkt1, input rd_fifo_pop1,  // 读口 1 响应,同口 0

    // 1 写口
    input wr_req_vld0, output wr_req_rdy0,  // 写口握手;rdy 取决于包最高位对应的 FIFO 未满
    input [2+log2_AXI_BURST_LEN+32+M_AXI_DATA_WIDTH-1:0]wr_req_pkt0, output wr_rsp_complete0,  // pkt 最高位 1 = 命令、0 = 数据拍(见文件头);complete 为一拍

    // AW channel
    output [M_AXI_ID_WIDTH-1:0]     M_AXI_AWID,     // 恒 0
    output [32-1:0]                 M_AXI_AWADDR,   // 写地址通道:首拍地址
    output [log2_AXI_BURST_LEN-1:0] M_AXI_AWLEN,    // 只有 log2_AXI_BURST_LEN 位,外壳补高位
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
    output [M_AXI_DATA_WIDTH/8-1:0] M_AXI_WSTRB,    // 恒全 1
    output                          M_AXI_WLAST,    // 写数据通道:突发的最后一拍
    output                          M_AXI_WVALID,   // 写数据通道:有效
    input                           M_AXI_WREADY,   // 写数据通道:就绪
    input  [M_AXI_ID_WIDTH-1:0]     M_AXI_BID,      // 不看
    input  [1:0]                    M_AXI_BRESP,    // 不看
    input                           M_AXI_BVALID,   // 写响应通道:有效
    output                          M_AXI_BREADY,   // 写响应通道:就绪
    // AR channel
    output [M_AXI_ID_WIDTH-1:0]     M_AXI_ARID,     // 口 0 = 0,口 1 = 1
    output [32-1:0]                 M_AXI_ARADDR,   // 读地址通道:首拍地址
    output [log2_AXI_BURST_LEN-1:0] M_AXI_ARLEN,    // 只有 log2_AXI_BURST_LEN 位,外壳补高位
    output [2:0]                    M_AXI_ARSIZE,   // 读地址通道:每拍字节数(log2)
    output [1:0]                    M_AXI_ARBURST,  // 读地址通道:突发类型
    output                          M_AXI_ARLOCK,   // 读地址通道:锁定类型
    output [3:0]                    M_AXI_ARCACHE,  // 读地址通道:缓存属性
    output [2:0]                    M_AXI_ARPROT,   // 读地址通道:保护属性
    output [3:0]                    M_AXI_ARQOS,    // 读地址通道:QoS
    output                          M_AXI_ARVALID,  // 读地址通道:有效
    input                           M_AXI_ARREADY,  // 读地址通道:就绪
    // Rd channel
    input  [M_AXI_ID_WIDTH-1:0]     M_AXI_RID,      // 只看 bit0,按它分回两个口
    input  [M_AXI_DATA_WIDTH-1:0]   M_AXI_RDATA,    // 读数据通道:数据
    input  [1:0]                    M_AXI_RRESP,    // 不看
    input                           M_AXI_RLAST,    // 只给 MCIF 里的调试计数用
    input                           M_AXI_RVALID,   // 读数据通道:有效
    output                          M_AXI_RREADY    // 读数据通道:就绪
`ifdef ACC_GEMM_WT_RD512
    // 读口 2:GEMM 的 F2W + FP16 权重,一拍 512 位(包格式同口 0,len 按 512 位拍数)
   ,input  rd_req_vld2, output rd_req_rdy2, input [log2_AXI_BURST_LEN+32+32-1:0]rd_req_pkt2,
    output rd_resp_vld2, input rd_resp_rdy2, output [2*M_AXI_DATA_WIDTH-1:0]rd_resp_pkt2, input rd_fifo_pop2,
    // 读口 2 的只读主口(512 位,不跨 4 KB,地址 64 字节对齐;ARID 恒 0)
    output [M_AXI_ID_WIDTH-1:0]     G_AXI_ARID,     // 恒 0
    output [32-1:0]                 G_AXI_ARADDR,   // 读地址通道:首拍地址
    output [7:0]                    G_AXI_ARLEN,    // 512 位拍数 - 1(≤ 63)
    output                          G_AXI_ARVALID,  // 读地址通道:有效
    input                           G_AXI_ARREADY,  // 读地址通道:就绪
    input  [2*M_AXI_DATA_WIDTH-1:0] G_AXI_RDATA,    // 读数据通道:数据
    input  [1:0]                    G_AXI_RRESP,    // 读数据通道:响应码(不看,同口 0 / 1)
    input                           G_AXI_RLAST,    // 读数据通道:突发末拍(拆分器用来拼接)
    input                           G_AXI_RVALID,   // 读数据通道:有效
    output                          G_AXI_RREADY    // 读数据通道:就绪
`endif
`ifdef ACC_WT_HP3
    // 第二个只读主口:读口 1(权重)专用,ARID 恒 0
   ,output [M_AXI_ID_WIDTH-1:0]     W_AXI_ARID,     // 恒 0
    output [32-1:0]                 W_AXI_ARADDR,   // 读地址通道:首拍地址
    output [log2_AXI_BURST_LEN-1:0] W_AXI_ARLEN,    // 只有 log2_AXI_BURST_LEN 位,外壳补高位
    output                          W_AXI_ARVALID,  // 读地址通道:有效
    input                           W_AXI_ARREADY,  // 读地址通道:就绪
    input  [M_AXI_DATA_WIDTH-1:0]   W_AXI_RDATA,    // 读数据通道:数据
    input                           W_AXI_RVALID,   // 读数据通道:有效
    output                          W_AXI_RREADY    // 读数据通道:就绪
`endif
);

// ILA probes: mcif 真正看到的 RID/valid + 它的译码结果
//   只探被 mcif 用到的驱动网(RID[0] 判别位/RVALID/RREADY/vld0/1/rdy0/1);上位 RID/RLAST
//   已被 opt 优化掉(mcif 只用 RID[0]),不探,免 undriven-net DRC。
`ACC_DBG_PROBE wire dbg_mcifRID0   = M_AXI_RID[0];
`ACC_DBG_PROBE wire dbg_mcifRVALID = M_AXI_RVALID;
`ACC_DBG_PROBE wire dbg_mcifRREADY = M_AXI_RREADY;
`ACC_DBG_PROBE wire dbg_mcifVLD0   = rd_resp_vld0;
`ACC_DBG_PROBE wire dbg_mcifVLD1   = rd_resp_vld1;
`ACC_DBG_PROBE wire dbg_mcifRDY0   = rd_resp_rdy0;
`ACC_DBG_PROBE wire dbg_mcifRDY1   = rd_resp_rdy1;

mcif_rd_2r #(.M_AXI_ID_WIDTH(M_AXI_ID_WIDTH), .M_AXI_DATA_WIDTH(M_AXI_DATA_WIDTH)) u_mcif_rd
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
`ifdef ACC_WT_HP3
    .rd_req_vld1   (1'b0),            // 口 1 改走 u_mcif_rd_wt
    .rd_req_rdy1   (),
    .rd_req_pkt1   ({(log2_AXI_BURST_LEN+64){1'b0}}),
    .rd_resp_vld1  (),
    .rd_resp_rdy1  (1'b1),
    .rd_resp_pkt1  (),
    .rd_fifo_pop1  (1'b0),
`else
    .rd_req_vld1   (rd_req_vld1),
    .rd_req_rdy1   (rd_req_rdy1),
    .rd_req_pkt1   (rd_req_pkt1),
    .rd_resp_vld1  (rd_resp_vld1),
    .rd_resp_rdy1  (rd_resp_rdy1),
    .rd_resp_pkt1  (rd_resp_pkt1),
    .rd_fifo_pop1  (rd_fifo_pop1),
`endif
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

`ifdef ACC_WT_HP3
// 读口 1(权重)单独一路:第二个只读主口 → 板级顶层 → PS 的 HP3
//   credit 在这里直接按宏算(和 common/TOP_defines.vh 的 MCIF_RD_CREDIT_NUM 同一个规则):matrix 一族不 include TOP_defines.vh,
//   按文件顺序编译时那个宏可能还没定义。
`ifdef MCIF_WT_CREDIT_4X
localparam integer WT_CREDIT_NUM = 4 * `AXI_BURST_LEN;
localparam integer WT_CREDIT_W   = `log2_AXI_BURST_LEN + 3;
`elsif MCIF_CREDIT_2X
localparam integer WT_CREDIT_NUM = 2 * `AXI_BURST_LEN;
localparam integer WT_CREDIT_W   = `log2_AXI_BURST_LEN + 2;
`else
localparam integer WT_CREDIT_NUM = `AXI_BURST_LEN;
localparam integer WT_CREDIT_W   = `log2_AXI_BURST_LEN + 1;
`endif
mcif_rd_1r #(.M_AXI_ID_WIDTH(M_AXI_ID_WIDTH), .M_AXI_DATA_WIDTH(M_AXI_DATA_WIDTH),
             .CREDIT_NUM(WT_CREDIT_NUM), .CREDIT_W(WT_CREDIT_W)) u_mcif_rd_wt
(
    .clk           (clk),
    .rst_n         (rst_n),
    .rd_req_vld0   (rd_req_vld1),
    .rd_req_rdy0   (rd_req_rdy1),
    .rd_req_pkt0   (rd_req_pkt1),
    .rd_resp_vld0  (rd_resp_vld1),
    .rd_resp_rdy0  (rd_resp_rdy1),
    .rd_resp_pkt0  (rd_resp_pkt1),
    .rd_fifo_pop0  (rd_fifo_pop1),
    .M_AXI_ARID    (W_AXI_ARID),
    .M_AXI_ARADDR  (W_AXI_ARADDR),
    .M_AXI_ARLEN   (W_AXI_ARLEN),
    .M_AXI_ARSIZE  (),
    .M_AXI_ARBURST (),
    .M_AXI_ARLOCK  (),
    .M_AXI_ARCACHE (),
    .M_AXI_ARPROT  (),
    .M_AXI_ARQOS   (),
    .M_AXI_ARVALID (W_AXI_ARVALID),
    .M_AXI_ARREADY (W_AXI_ARREADY),
    .M_AXI_RID     ({M_AXI_ID_WIDTH{1'b0}}),
    .M_AXI_RDATA   (W_AXI_RDATA),
    .M_AXI_RRESP   (2'b00),
    .M_AXI_RLAST   (1'b0),
    .M_AXI_RVALID  (W_AXI_RVALID),
    .M_AXI_RREADY  (W_AXI_RREADY)
);
`endif

`ifdef ACC_GEMM_WT_RD512
// 读口 2:mcif_rd_1r(512 位)→ 4 KB 拆分器 → G_AXI_*
localparam integer W2_DW = 2 * M_AXI_DATA_WIDTH;
wire [M_AXI_ID_WIDTH-1:0]     w2_arid;
wire [31:0]                   w2_araddr;
wire [log2_AXI_BURST_LEN-1:0] w2_arlen;
wire                          w2_arvalid, w2_arready, w2_rvalid, w2_rready;
wire [W2_DW-1:0]              w2_rdata;
mcif_rd_1r #(.M_AXI_ID_WIDTH(M_AXI_ID_WIDTH), .M_AXI_DATA_WIDTH(W2_DW),
             .CREDIT_NUM(`AXI_BURST_LEN), .CREDIT_W(`log2_AXI_BURST_LEN + 1)) u_mcif_rd_w2  // credit = 2 个 64 拍突发
(
    .clk           (clk),
    .rst_n         (rst_n),
    .rd_req_vld0   (rd_req_vld2),
    .rd_req_rdy0   (rd_req_rdy2),
    .rd_req_pkt0   (rd_req_pkt2),
    .rd_resp_vld0  (rd_resp_vld2),
    .rd_resp_rdy0  (rd_resp_rdy2),
    .rd_resp_pkt0  (rd_resp_pkt2),
    .rd_fifo_pop0  (rd_fifo_pop2),
    .M_AXI_ARID    (w2_arid),
    .M_AXI_ARADDR  (w2_araddr),
    .M_AXI_ARLEN   (w2_arlen),
    .M_AXI_ARSIZE  (),
    .M_AXI_ARBURST (),
    .M_AXI_ARLOCK  (),
    .M_AXI_ARCACHE (),
    .M_AXI_ARPROT  (),
    .M_AXI_ARQOS   (),
    .M_AXI_ARVALID (w2_arvalid),
    .M_AXI_ARREADY (w2_arready),
    .M_AXI_RID     ({M_AXI_ID_WIDTH{1'b0}}),
    .M_AXI_RDATA   (w2_rdata),
    .M_AXI_RRESP   (2'b00),
    .M_AXI_RLAST   (1'b0),
    .M_AXI_RVALID  (w2_rvalid),
    .M_AXI_RREADY  (w2_rready)
);
axi_rd_4kb_split #(.DW(W2_DW), .IDW(M_AXI_ID_WIDTH)) u_w2_split
(
    .clk_i       (clk),
    .rst_i       (~rst_n),
    .s_arid_i    (w2_arid),
    .s_araddr_i  (w2_araddr),
    .s_arlen_i   ({{(8-log2_AXI_BURST_LEN){1'b0}}, w2_arlen}),
    .s_arburst_i (2'b01),
    .s_arvalid_i (w2_arvalid),
    .s_arready_o (w2_arready),
    .s_rid_o     (),
    .s_rdata_o   (w2_rdata),
    .s_rresp_o   (),
    .s_rlast_o   (),
    .s_rvalid_o  (w2_rvalid),
    .s_rready_i  (w2_rready),
    .m_arid_o    (G_AXI_ARID),
    .m_araddr_o  (G_AXI_ARADDR),
    .m_arlen_o   (G_AXI_ARLEN),
    .m_arburst_o (),
    .m_arvalid_o (G_AXI_ARVALID),
    .m_arready_i (G_AXI_ARREADY),
    .m_rid_i     ({M_AXI_ID_WIDTH{1'b0}}),
    .m_rdata_i   (G_AXI_RDATA),
    .m_rresp_i   (G_AXI_RRESP),
    .m_rlast_i   (G_AXI_RLAST),
    .m_rvalid_i  (G_AXI_RVALID),
    .m_rready_o  (G_AXI_RREADY)
);
`endif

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
