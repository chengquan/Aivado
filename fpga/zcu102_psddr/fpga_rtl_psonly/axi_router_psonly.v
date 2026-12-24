//-----------------------------------------------------------------
// axi_router_psonly.v —— 纯 PS 平台的地址分流:1 个主口,2 个从口。
//
//   B(装载器 ROM):addr[31:24] == WIN_HI8(0x8F),地址原样送出。
//   C(PS-DDR,经 S_AXI_HP0):其余全部地址,换算成 PS 物理地址再送出:
//       SoC 0x8000_0000..0xBFFF_FFFF  ->  PS 0x4000_0000..0x7FFF_FFFF   (程序、栈、默认固件的数据区)
//       SoC 0xC000_0000..0xFFFF_FFFF  ->  PS 0x0000_0000..0x3FFF_FFFF   (与以前混合平台 axi_router3 的 C 窗口相同)
//     即 phys = {1'b0, ~addr[30], addr[29:0]}。两段合起来正好是 PS-DDR 低 2 GiB,互不重叠;
//     0xC 窗口的换算与混合平台逐位相同,所以按 0xC000_0000 写权重的 SD 卡拷贝程序和 -DPS_DDR 固件照样能用。
//     (addr[31]==0 的地址 SoC 不会发到 mem 总线上;万一发了,同一公式也只会落在这 2 GiB 里。)
//   0x8F 窗口在 PS 侧对应 0x4F00_0000..0x4FFF_FFFF,这 16 MiB 在本平台上没人能访问到(被 ROM 窗口挡住),不影响什么。
//
//   通道纪律和以前混合平台的 axi_router3 相同:读通道同一从口最多 R_MAXOUT 笔在途,换从口前先排空;写通道整笔锁到 BRESP。
//   只是去掉了 PL-DDR 那一路(A 口)。
//-----------------------------------------------------------------
module axi_router_psonly
#(
     parameter integer DATA_WIDTH = 128       // 数据位宽(TS_WIDE 档 256)
    ,parameter [7:0]   WIN_HI8    = 8'h8F     // 装载器 ROM 窗口的高字节
)
(
     input                         clk_i      // SoC 时钟
    ,input                         rst_i      // 复位,高有效
    // ---- 主口(SoC mem_*)----
    ,input                         s_awvalid_i   // 写地址有效
    ,input  [31:0]                 s_awaddr_i    // 写地址(SoC 地址)
    ,input  [3:0]                  s_awid_i      // 写事务 ID
    ,input  [7:0]                  s_awlen_i     // 写突发长度 - 1
    ,input  [1:0]                  s_awburst_i   // 写突发类型
    ,output                        s_awready_o   // 写地址就绪
    ,input                         s_wvalid_i    // 写数据有效
    ,input  [DATA_WIDTH-1:0]       s_wdata_i     // 写数据
    ,input  [DATA_WIDTH/8-1:0]     s_wstrb_i     // 写字节选通
    ,input                         s_wlast_i     // 写突发最后一拍
    ,output                        s_wready_o    // 写数据就绪
    ,output                        s_bvalid_o    // 写响应有效
    ,output [1:0]                  s_bresp_o     // 写响应码
    ,output [3:0]                  s_bid_o       // 写响应 ID
    ,input                         s_bready_i    // 写响应就绪
    ,input                         s_arvalid_i   // 读地址有效
    ,input  [31:0]                 s_araddr_i    // 读地址(SoC 地址)
    ,input  [3:0]                  s_arid_i      // 读事务 ID
    ,input  [7:0]                  s_arlen_i     // 读突发长度 - 1
    ,input  [1:0]                  s_arburst_i   // 读突发类型
    ,output                        s_arready_o   // 读地址就绪
    ,output                        s_rvalid_o    // 读数据有效
    ,output [DATA_WIDTH-1:0]       s_rdata_o     // 读数据
    ,output [1:0]                  s_rresp_o     // 读响应码
    ,output [3:0]                  s_rid_o       // 读数据 ID
    ,output                        s_rlast_o     // 读突发最后一拍
    ,input                         s_rready_i    // 读数据就绪
    // ---- 从口 B(装载器 ROM,地址原样)----
    ,output                        b_awvalid_o   // 写地址有效
    ,output [31:0]                 b_awaddr_o    // 写地址
    ,output [3:0]                  b_awid_o      // 写事务 ID
    ,output [7:0]                  b_awlen_o     // 写突发长度 - 1
    ,output [1:0]                  b_awburst_o   // 写突发类型
    ,input                         b_awready_i   // 写地址就绪
    ,output                        b_wvalid_o    // 写数据有效
    ,output [DATA_WIDTH-1:0]       b_wdata_o     // 写数据
    ,output [DATA_WIDTH/8-1:0]     b_wstrb_o     // 写字节选通
    ,output                        b_wlast_o     // 写突发最后一拍
    ,input                         b_wready_i    // 写数据就绪
    ,input                         b_bvalid_i    // 写响应有效
    ,input  [1:0]                  b_bresp_i     // 写响应码
    ,input  [3:0]                  b_bid_i       // 写响应 ID
    ,output                        b_bready_o    // 写响应就绪
    ,output                        b_arvalid_o   // 读地址有效
    ,output [31:0]                 b_araddr_o    // 读地址
    ,output [3:0]                  b_arid_o      // 读事务 ID
    ,output [7:0]                  b_arlen_o     // 读突发长度 - 1
    ,output [1:0]                  b_arburst_o   // 读突发类型
    ,input                         b_arready_i   // 读地址就绪
    ,input                         b_rvalid_i    // 读数据有效
    ,input  [DATA_WIDTH-1:0]       b_rdata_i     // 读数据
    ,input  [1:0]                  b_rresp_i     // 读响应码
    ,input  [3:0]                  b_rid_i       // 读数据 ID
    ,input                         b_rlast_i     // 读突发最后一拍
    ,output                        b_rready_o    // 读数据就绪
    // ---- 从口 C(PS-DDR,地址已换成 PS 物理地址,bit31 恒 0)----
    ,output                        c_awvalid_o   // 写地址有效
    ,output [31:0]                 c_awaddr_o    // 写地址(PS 物理地址)
    ,output [3:0]                  c_awid_o      // 写事务 ID
    ,output [7:0]                  c_awlen_o     // 写突发长度 - 1
    ,output [1:0]                  c_awburst_o   // 写突发类型
    ,input                         c_awready_i   // 写地址就绪
    ,output                        c_wvalid_o    // 写数据有效
    ,output [DATA_WIDTH-1:0]       c_wdata_o     // 写数据
    ,output [DATA_WIDTH/8-1:0]     c_wstrb_o     // 写字节选通
    ,output                        c_wlast_o     // 写突发最后一拍
    ,input                         c_wready_i    // 写数据就绪
    ,input                         c_bvalid_i    // 写响应有效
    ,input  [1:0]                  c_bresp_i     // 写响应码
    ,input  [3:0]                  c_bid_i       // 写响应 ID
    ,output                        c_bready_o    // 写响应就绪
    ,output                        c_arvalid_o   // 读地址有效
    ,output [31:0]                 c_araddr_o    // 读地址(PS 物理地址)
    ,output [3:0]                  c_arid_o      // 读事务 ID
    ,output [7:0]                  c_arlen_o     // 读突发长度 - 1
    ,output [1:0]                  c_arburst_o   // 读突发类型
    ,input                         c_arready_i   // 读地址就绪
    ,input                         c_rvalid_i    // 读数据有效
    ,input  [DATA_WIDTH-1:0]       c_rdata_i     // 读数据
    ,input  [1:0]                  c_rresp_i     // 读响应码
    ,input  [3:0]                  c_rid_i       // 读数据 ID
    ,input                         c_rlast_i     // 读突发最后一拍
    ,output                        c_rready_o    // 读数据就绪
);
    // SoC 地址 -> PS 物理地址(见文件头)
    function [31:0] ps_phys; input [31:0] a;
        ps_phys = {1'b0, ~a[30], a[29:0]};
    endfunction
    function is_rom; input [31:0] a;
        is_rom = (a[31:24] == WIN_HI8);
    endfunction

    //------------- 读通道:同一从口最多 R_MAXOUT 笔在途,换从口前排空 -------------
    localparam [2:0] R_MAXOUT = 3'd4;          // 与以前 axi_router3 的 R3_MAXOUT 相同
    reg  [2:0] r_outst;                        // 在途读笔数
    reg        r_rom_q;                        // 在途读的目标:1 = ROM,0 = PS-DDR
    wire       ar_rom         = is_rom(s_araddr_i);
    wire       r_can_accept   = (r_outst < R_MAXOUT) && ((r_outst == 3'd0) || (ar_rom == r_rom_q));
    wire       ar_fire        = s_arvalid_i && s_arready_o;
    wire       r_done         = s_rvalid_o && s_rready_i && s_rlast_o;
    always @(posedge clk_i or posedge rst_i)
        if (rst_i) begin
            r_outst <= 3'd0;
            r_rom_q <= 1'b0;
        end else begin
            r_outst <= r_outst + (ar_fire ? 3'd1 : 3'd0) - (r_done ? 3'd1 : 3'd0);
            if (ar_fire) r_rom_q <= ar_rom;
        end

    assign s_arready_o = r_can_accept && (ar_rom ? b_arready_i : c_arready_i);
    assign b_arvalid_o = s_arvalid_i && r_can_accept &&  ar_rom;
    assign c_arvalid_o = s_arvalid_i && r_can_accept && !ar_rom;
    assign b_araddr_o  = s_araddr_i;
    assign c_araddr_o  = ps_phys(s_araddr_i);
    assign b_arid_o    = s_arid_i;     assign c_arid_o    = s_arid_i;
    assign b_arlen_o   = s_arlen_i;    assign c_arlen_o   = s_arlen_i;
    assign b_arburst_o = s_arburst_i;  assign c_arburst_o = s_arburst_i;

    wire r_busy = (r_outst != 3'd0);
    wire rB = r_busy &&  r_rom_q;
    wire rC = r_busy && !r_rom_q;
    assign s_rvalid_o = rB ? b_rvalid_i : rC ? c_rvalid_i : 1'b0;
    assign s_rdata_o  = rB ? b_rdata_i  : c_rdata_i;
    assign s_rresp_o  = rB ? b_rresp_i  : c_rresp_i;
    assign s_rid_o    = rB ? b_rid_i    : c_rid_i;
    assign s_rlast_o  = rB ? b_rlast_i  : c_rlast_i;
    assign b_rready_o = rB && s_rready_i;
    assign c_rready_o = rC && s_rready_i;

    //------------- 写通道:整笔锁到 BRESP -------------
    reg  w_busy_q;                             // 有一笔写在途
    reg  w_rom_q;                              // 在途写的目标:1 = ROM,0 = PS-DDR
    wire aw_rom  = is_rom(s_awaddr_i);
    wire aw_fire = s_awvalid_i && s_awready_o;
    always @(posedge clk_i or posedge rst_i)
        if (rst_i) begin
            w_busy_q <= 1'b0;
            w_rom_q  <= 1'b0;
        end else if (aw_fire) begin
            w_busy_q <= 1'b1;
            w_rom_q  <= aw_rom;
        end else if (s_bvalid_o && s_bready_i) begin
            w_busy_q <= 1'b0;
        end

    assign s_awready_o = !w_busy_q && (aw_rom ? b_awready_i : c_awready_i);
    assign b_awvalid_o = s_awvalid_i && !w_busy_q &&  aw_rom;
    assign c_awvalid_o = s_awvalid_i && !w_busy_q && !aw_rom;
    assign b_awaddr_o  = s_awaddr_i;
    assign c_awaddr_o  = ps_phys(s_awaddr_i);
    assign b_awid_o    = s_awid_i;     assign c_awid_o    = s_awid_i;
    assign b_awlen_o   = s_awlen_i;    assign c_awlen_o   = s_awlen_i;
    assign b_awburst_o = s_awburst_i;  assign c_awburst_o = s_awburst_i;

    wire wB = w_busy_q &&  w_rom_q;
    wire wC = w_busy_q && !w_rom_q;
    assign b_wvalid_o = s_wvalid_i && wB;
    assign c_wvalid_o = s_wvalid_i && wC;
    assign b_wdata_o  = s_wdata_i;     assign c_wdata_o  = s_wdata_i;
    assign b_wstrb_o  = s_wstrb_i;     assign c_wstrb_o  = s_wstrb_i;
    assign b_wlast_o  = s_wlast_i;     assign c_wlast_o  = s_wlast_i;
    assign s_wready_o = wB ? b_wready_i : wC ? c_wready_i : 1'b0;
    assign s_bvalid_o = wB ? b_bvalid_i : wC ? c_bvalid_i : 1'b0;
    assign s_bresp_o  = wB ? b_bresp_i  : c_bresp_i;
    assign s_bid_o    = wB ? b_bid_i    : c_bid_i;
    assign b_bready_o = wB && s_bready_i;
    assign c_bready_o = wC && s_bready_i;
endmodule
