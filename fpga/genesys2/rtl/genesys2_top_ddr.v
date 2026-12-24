//-----------------------------------------------------------------
// genesys2_top_ddr.v —— Genesys2 阶段②顶层:真 DDR3 + boot ROM 装载器
//-----------------------------------------------------------------
// 结构:
//   200MHz 差分 → MIG(自带 IBUFDS/PLL,DDR3-1800/32bit,AXI 256bit@ui_clk 225MHz)
//   ui_clk 225MHz → MMCM ×4/÷36 → 25MHz SoC 时钟(默认;+define+SOC_50MHZ → ÷18=50MHz)
//   SoC(DRAM_DW=256) mem_* ─ axi_router2 ─┬─ 0x8F000000 窗口 → axi4_bram 8KB(装载器 ROM)
//                                          └─ 其余(0x80000000..1GB) → axi_cdc → MIG
// 复位链:cpu_resetn → MIG sys_rst(低有效);SoC 复位等 MMCM locked + DDR 校准完成。
// 启动:reset_vector=0x8F000000(ROM 装载器),UART 收镜像写 DDR('R')/自测('T')/跳转('G')。
// 波特率:UART_BIT_DIV=24 → 25MHz/25 = 1M baud(host 侧 send_image.py --baud 1000000)。
// LED:0=DDR 校准完成 1=心跳 2=MMCM locked 3=UART TX 活动。
//-----------------------------------------------------------------
module genesys2_top_ddr
(
    // DDR3(引脚由 MIG 生成的 XDC 约束,端口名不可改)
     output [14:0] ddr3_addr
    ,output [ 2:0] ddr3_ba
    ,output        ddr3_cas_n
    ,output [ 0:0] ddr3_ck_n
    ,output [ 0:0] ddr3_ck_p
    ,output [ 0:0] ddr3_cke
    ,output        ddr3_ras_n
    ,output        ddr3_reset_n
    ,output        ddr3_we_n
    ,inout  [31:0] ddr3_dq
    ,inout  [ 3:0] ddr3_dqs_n
    ,inout  [ 3:0] ddr3_dqs_p
    ,output [ 0:0] ddr3_cs_n
    ,output [ 3:0] ddr3_dm
    ,output [ 0:0] ddr3_odt
    // 200MHz 系统差分时钟(MIG 吃,含它自己的 IBUFDS)
    ,input         sys_clk_p
    ,input         sys_clk_n
    // 板级
    ,input         cpu_resetn      // 低有效按键
    ,input         uart_tx_in      // FTDI → FPGA(SoC RX)
    ,output        uart_rx_out     // FPGA → FTDI(SoC TX)
    ,output [3:0]  led
    // QSPI flash(SCK 走 STARTUPE2 借配置引脚 CCLK,无顶层端口)
    ,output        qspi_cs
    ,inout  [3:0]  qspi_dq
    // SW0:启动源选择(下=0 UART 装载器;上=1 flash 自引导)
    ,input         sw0
    // RISC-V 调试 JTAG → PMOD JA 上排(直连外部适配器;FPGA_BSCAN_JTAG 时不用)
    ,input         ja_jtag_tck     // JA1
    ,input         ja_jtag_tms     // JA2
    ,input         ja_jtag_tdi     // JA3
    ,output        ja_jtag_tdo     // JA4(JA5=GND JA6=3V3 在排针上)
);

localparam DW = 256;

//------------- MIG DDR3 -------------
wire        ui_clk, ui_clk_sync_rst, mig_mmcm_locked, init_calib_complete;
wire        mig_aresetn = ~ui_clk_sync_rst;

// cdc(m侧,ui_clk 域) ↔ MIG s_axi
wire        c_awvalid, c_awready, c_wvalid, c_wready, c_wlast;
wire        c_bvalid, c_bready, c_arvalid, c_arready, c_rvalid, c_rready, c_rlast;
wire [31:0] c_awaddr, c_araddr;
wire [ 3:0] c_awid, c_arid, c_bid, c_rid;
wire [ 7:0] c_awlen, c_arlen;
wire [ 2:0] c_awsize, c_arsize;
wire [ 1:0] c_awburst, c_arburst, c_bresp, c_rresp;
wire [ 0:0] c_awlock, c_arlock;
wire [ 3:0] c_awcache, c_arcache, c_awqos, c_arqos, c_awregion, c_arregion;
wire [ 2:0] c_awprot, c_arprot;
wire [DW-1:0]   c_wdata, c_rdata;
wire [DW/8-1:0] c_wstrb;

mig_ddr3 u_mig (
     .ddr3_addr(ddr3_addr), .ddr3_ba(ddr3_ba), .ddr3_cas_n(ddr3_cas_n)
    ,.ddr3_ck_n(ddr3_ck_n), .ddr3_ck_p(ddr3_ck_p), .ddr3_cke(ddr3_cke)
    ,.ddr3_ras_n(ddr3_ras_n), .ddr3_reset_n(ddr3_reset_n), .ddr3_we_n(ddr3_we_n)
    ,.ddr3_dq(ddr3_dq), .ddr3_dqs_n(ddr3_dqs_n), .ddr3_dqs_p(ddr3_dqs_p)
    ,.ddr3_cs_n(ddr3_cs_n), .ddr3_dm(ddr3_dm), .ddr3_odt(ddr3_odt)
    ,.init_calib_complete(init_calib_complete)
    ,.ui_clk(ui_clk), .ui_clk_sync_rst(ui_clk_sync_rst)
    ,.mmcm_locked(mig_mmcm_locked)
    ,.aresetn(mig_aresetn)
    ,.app_sr_req(1'b0), .app_ref_req(1'b0), .app_zq_req(1'b0)
    ,.app_sr_active(), .app_ref_ack(), .app_zq_ack()
    ,.s_axi_awid(c_awid), .s_axi_awaddr(c_awaddr[29:0]), .s_axi_awlen(c_awlen)
    ,.s_axi_awsize(c_awsize), .s_axi_awburst(c_awburst), .s_axi_awlock(c_awlock)
    ,.s_axi_awcache(c_awcache), .s_axi_awprot(c_awprot), .s_axi_awqos(c_awqos)
    ,.s_axi_awvalid(c_awvalid), .s_axi_awready(c_awready)
    ,.s_axi_wdata(c_wdata), .s_axi_wstrb(c_wstrb), .s_axi_wlast(c_wlast)
    ,.s_axi_wvalid(c_wvalid), .s_axi_wready(c_wready)
    ,.s_axi_bid(c_bid), .s_axi_bresp(c_bresp), .s_axi_bvalid(c_bvalid), .s_axi_bready(c_bready)
    ,.s_axi_arid(c_arid), .s_axi_araddr(c_araddr[29:0]), .s_axi_arlen(c_arlen)
    ,.s_axi_arsize(c_arsize), .s_axi_arburst(c_arburst), .s_axi_arlock(c_arlock)
    ,.s_axi_arcache(c_arcache), .s_axi_arprot(c_arprot), .s_axi_arqos(c_arqos)
    ,.s_axi_arvalid(c_arvalid), .s_axi_arready(c_arready)
    ,.s_axi_rid(c_rid), .s_axi_rdata(c_rdata), .s_axi_rresp(c_rresp)
    ,.s_axi_rlast(c_rlast), .s_axi_rvalid(c_rvalid), .s_axi_rready(c_rready)
    ,.sys_clk_p(sys_clk_p), .sys_clk_n(sys_clk_n)
    ,.sys_rst(cpu_resetn)                   // RST_ACT_LOW=1
);

//------------- SoC 时钟:ui_clk 225MHz → 50MHz -------------
wire clk_fb, clk_fb_buf, clk_soc_mmcm, clk_soc, soc_mmcm_locked;

// ★SoC 时钟档编译期可配(2026-07-20):
//   默认 25MHz(÷36):全算子档,convint8 reg14 拆分链深度~33ns,50MHz 塌-13ns,25MHz 余量+6ns。
//   +define+SOC_50MHZ → 18.000=50MHz:轻算子工程(如 TinyStories matrix+elem,裁了 convint8)
//     组合浅,50MHz 时序过,且省一半 token 时间。含 convint8 的工程(MNIST)别开(会塌时序)。
//   ★波特率随时钟:host --baud 1000000 时,25MHz 档 UART_BIT_DIV=24(默认)→ 25M/25 = 1M baud(精确);
//     50MHz 档须 UART_BIT_DIV=49(50M/50≈1M)。综合脚本按档配对应 BIT_DIV。
`ifdef SOC_50MHZ
`define SOC_CLK_DIV 18.000
`else
`define SOC_CLK_DIV 36.000
`endif
MMCME2_BASE #(
     .CLKIN1_PERIOD   (4.444)     // 225MHz
    ,.CLKFBOUT_MULT_F (4.000)     // VCO = 900MHz
    ,.DIVCLK_DIVIDE   (1)
    ,.CLKOUT0_DIVIDE_F(`SOC_CLK_DIV)   // ÷36=25MHz(默认) / +SOC_50MHZ→÷18=50MHz(见上)
) u_mmcm_soc (
     .CLKIN1(ui_clk), .CLKFBIN(clk_fb_buf), .CLKFBOUT(clk_fb)
    ,.CLKOUT0(clk_soc_mmcm)
    ,.CLKOUT0B(), .CLKOUT1(), .CLKOUT1B(), .CLKOUT2(), .CLKOUT2B()
    ,.CLKOUT3(), .CLKOUT3B(), .CLKOUT4(), .CLKOUT5(), .CLKOUT6()
    ,.LOCKED(soc_mmcm_locked), .PWRDWN(1'b0), .RST(ui_clk_sync_rst)
);
BUFG u_bufg_fb  (.I(clk_fb),       .O(clk_fb_buf));
BUFG u_bufg_soc (.I(clk_soc_mmcm), .O(clk_soc));

//------------- SoC 复位:等 locked + DDR 校准,同步释放 -------------
wire rst_async = (~cpu_resetn) | (~soc_mmcm_locked) | (~init_calib_complete);
reg [3:0] rst_sync_q = 4'hF;
always @(posedge clk_soc or posedge rst_async) begin
    if (rst_async) rst_sync_q <= 4'hF;
    else           rst_sync_q <= {rst_sync_q[2:0], 1'b0};
end
wire rst_soc   = rst_sync_q[3];
wire soc_rstn  = ~rst_soc;

//------------- SoC(DRAM_DW=256) -------------
wire        m_awvalid, m_wvalid, m_wlast, m_bready, m_arvalid, m_rready;
wire        m_awready, m_wready, m_bvalid, m_arready, m_rvalid, m_rlast;
wire [31:0] m_awaddr, m_araddr;
wire [ 3:0] m_awid, m_arid, m_bid, m_rid;
wire [ 7:0] m_awlen, m_arlen;
wire [ 1:0] m_awburst, m_arburst, m_bresp, m_rresp;
wire [DW-1:0]   m_wdata, m_rdata;
wire [DW/8-1:0] m_wstrb;

wire soc_uart_tx;
wire [3:0] qspi_io_i_w, qspi_io_o_w, qspi_io_oe_w;
wire       qspi_clk_w;

biriscv_soc #(.DRAM_DW(DW), .QSPI_BOOT_LEN(32'd8192)
             ,.QSPI_BOOT_DST(32'h8F00_0000)) u_soc  // flash stub 搬进 boot BRAM(= reset_vector)
(
     .clk_i(clk_soc), .rst_i(rst_soc)
    ,.reset_vector_i (32'h8F00_0000)        // 从 boot ROM 装载器启动
    ,.boot_mode_i    (1'b1)                 // ★恒 1:硬件永不搬 flash(否则 stub 覆盖 loader BRAM,切回 UART 回不去)。
                                            //   改由 loader.c 读 GPIO bit0(SW0)自行分支:1=等UART / 0=软件读 flash。
    ,.boot_active_o  (), .boot_done_o()
    ,.mem_awvalid_o(m_awvalid), .mem_awaddr_o(m_awaddr), .mem_awid_o(m_awid)
    ,.mem_awlen_o(m_awlen), .mem_awburst_o(m_awburst), .mem_awready_i(m_awready)
    ,.mem_wvalid_o(m_wvalid), .mem_wdata_o(m_wdata), .mem_wstrb_o(m_wstrb)
    ,.mem_wlast_o(m_wlast), .mem_wready_i(m_wready)
    ,.mem_bvalid_i(m_bvalid), .mem_bresp_i(m_bresp), .mem_bid_i(m_bid), .mem_bready_o(m_bready)
    ,.mem_arvalid_o(m_arvalid), .mem_araddr_o(m_araddr), .mem_arid_o(m_arid)
    ,.mem_arlen_o(m_arlen), .mem_arburst_o(m_arburst), .mem_arready_i(m_arready)
    ,.mem_rvalid_i(m_rvalid), .mem_rdata_i(m_rdata), .mem_rresp_i(m_rresp)
    ,.mem_rid_i(m_rid), .mem_rlast_i(m_rlast), .mem_rready_o(m_rready)
    ,.uart_rx_i(uart_tx_in), .uart_tx_o(soc_uart_tx)
    ,.spi_miso_i(1'b0), .spi_clk_o(), .spi_mosi_o(), .spi_cs_o()
    ,.qspi_io_i(qspi_io_i_w), .qspi_io_o(qspi_io_o_w), .qspi_io_oe_o(qspi_io_oe_w)
    ,.qspi_clk_o(qspi_clk_w), .qspi_cs_o(qspi_cs)
    ,.gpio_input_i({31'h0, sw0}), .gpio_output_o(), .gpio_output_enable_o()  // bit0=SW0:loader 读它分支 UART/flash
    ,.jtag_tck_i(ja_jtag_tck), .jtag_tms_i(ja_jtag_tms)
    ,.jtag_tdi_i(ja_jtag_tdi), .jtag_tdo_o(ja_jtag_tdo)
    ,.intr_o()
);

//------------- 地址分流:0x8F → boot ROM,其余 → DDR -------------
// A 路(DDR 经 cdc,SoC 时钟域侧)
wire        sa_awvalid, sa_awready, sa_wvalid, sa_wready, sa_wlast;
wire        sa_bvalid, sa_bready, sa_arvalid, sa_arready, sa_rvalid, sa_rready, sa_rlast;
wire [31:0] sa_awaddr, sa_araddr;
wire [ 3:0] sa_awid, sa_arid, sa_bid, sa_rid;
wire [ 7:0] sa_awlen, sa_arlen;
wire [ 1:0] sa_awburst, sa_arburst, sa_bresp, sa_rresp;
wire [DW-1:0]   sa_wdata, sa_rdata;
wire [DW/8-1:0] sa_wstrb;
// B 路(boot ROM)
wire        sb_awvalid, sb_awready, sb_wvalid, sb_wready, sb_wlast;
wire        sb_bvalid, sb_bready, sb_arvalid, sb_arready, sb_rvalid, sb_rready, sb_rlast;
wire [31:0] sb_awaddr, sb_araddr;
wire [ 3:0] sb_awid, sb_arid, sb_bid, sb_rid;
wire [ 7:0] sb_awlen, sb_arlen;
wire [ 1:0] sb_awburst, sb_arburst, sb_bresp, sb_rresp;
wire [DW-1:0]   sb_wdata, sb_rdata;
wire [DW/8-1:0] sb_wstrb;

axi_router2 #(.DATA_WIDTH(DW), .WIN_HI8(8'h8F)) u_router (
     .clk_i(clk_soc), .rst_i(rst_soc)
    ,.s_awvalid_i(m_awvalid), .s_awaddr_i(m_awaddr), .s_awid_i(m_awid)
    ,.s_awlen_i(m_awlen), .s_awburst_i(m_awburst), .s_awready_o(m_awready)
    ,.s_wvalid_i(m_wvalid), .s_wdata_i(m_wdata), .s_wstrb_i(m_wstrb)
    ,.s_wlast_i(m_wlast), .s_wready_o(m_wready)
    ,.s_bvalid_o(m_bvalid), .s_bresp_o(m_bresp), .s_bid_o(m_bid), .s_bready_i(m_bready)
    ,.s_arvalid_i(m_arvalid), .s_araddr_i(m_araddr), .s_arid_i(m_arid)
    ,.s_arlen_i(m_arlen), .s_arburst_i(m_arburst), .s_arready_o(m_arready)
    ,.s_rvalid_o(m_rvalid), .s_rdata_o(m_rdata), .s_rresp_o(m_rresp)
    ,.s_rid_o(m_rid), .s_rlast_o(m_rlast), .s_rready_i(m_rready)
    ,.a_awvalid_o(sa_awvalid), .a_awaddr_o(sa_awaddr), .a_awid_o(sa_awid)
    ,.a_awlen_o(sa_awlen), .a_awburst_o(sa_awburst), .a_awready_i(sa_awready)
    ,.a_wvalid_o(sa_wvalid), .a_wdata_o(sa_wdata), .a_wstrb_o(sa_wstrb)
    ,.a_wlast_o(sa_wlast), .a_wready_i(sa_wready)
    ,.a_bvalid_i(sa_bvalid), .a_bresp_i(sa_bresp), .a_bid_i(sa_bid), .a_bready_o(sa_bready)
    ,.a_arvalid_o(sa_arvalid), .a_araddr_o(sa_araddr), .a_arid_o(sa_arid)
    ,.a_arlen_o(sa_arlen), .a_arburst_o(sa_arburst), .a_arready_i(sa_arready)
    ,.a_rvalid_i(sa_rvalid), .a_rdata_i(sa_rdata), .a_rresp_i(sa_rresp)
    ,.a_rid_i(sa_rid), .a_rlast_i(sa_rlast), .a_rready_o(sa_rready)
    ,.b_awvalid_o(sb_awvalid), .b_awaddr_o(sb_awaddr), .b_awid_o(sb_awid)
    ,.b_awlen_o(sb_awlen), .b_awburst_o(sb_awburst), .b_awready_i(sb_awready)
    ,.b_wvalid_o(sb_wvalid), .b_wdata_o(sb_wdata), .b_wstrb_o(sb_wstrb)
    ,.b_wlast_o(sb_wlast), .b_wready_i(sb_wready)
    ,.b_bvalid_i(sb_bvalid), .b_bresp_i(sb_bresp), .b_bid_i(sb_bid), .b_bready_o(sb_bready)
    ,.b_arvalid_o(sb_arvalid), .b_araddr_o(sb_araddr), .b_arid_o(sb_arid)
    ,.b_arlen_o(sb_arlen), .b_arburst_o(sb_arburst), .b_arready_i(sb_arready)
    ,.b_rvalid_i(sb_rvalid), .b_rdata_i(sb_rdata), .b_rresp_i(sb_rresp)
    ,.b_rid_i(sb_rid), .b_rlast_i(sb_rlast), .b_rready_o(sb_rready)
);

//------------- boot ROM(装载器,8KB,256bit) -------------
axi4_bram #(
     .DATA_WIDTH(DW), .MEM_KB(8)
    ,.MEM_INIT_FILE("loader_init.hex")      // build_stage2.tcl 拷到工作目录
) u_bootrom (
     .clk_i(clk_soc), .rst_i(rst_soc)
    ,.awvalid_i(sb_awvalid), .awaddr_i(sb_awaddr), .awid_i(sb_awid)
    ,.awlen_i(sb_awlen), .awburst_i(sb_awburst), .awready_o(sb_awready)
    ,.wvalid_i(sb_wvalid), .wdata_i(sb_wdata), .wstrb_i(sb_wstrb)
    ,.wlast_i(sb_wlast), .wready_o(sb_wready)
    ,.bvalid_o(sb_bvalid), .bresp_o(sb_bresp), .bid_o(sb_bid), .bready_i(sb_bready)
    ,.arvalid_i(sb_arvalid), .araddr_i(sb_araddr), .arid_i(sb_arid)
    ,.arlen_i(sb_arlen), .arburst_i(sb_arburst), .arready_o(sb_arready)
    ,.rvalid_o(sb_rvalid), .rdata_o(sb_rdata), .rresp_o(sb_rresp)
    ,.rid_o(sb_rid), .rlast_o(sb_rlast), .rready_i(sb_rready)
);

//------------- 时钟域转换:SoC 50MHz ↔ MIG ui_clk -------------
axi_cdc u_cdc (
     .s_axi_aclk(clk_soc), .s_axi_aresetn(soc_rstn)
    ,.s_axi_awid(sa_awid), .s_axi_awaddr(sa_awaddr), .s_axi_awlen(sa_awlen)
    ,.s_axi_awsize(3'b101), .s_axi_awburst(sa_awburst), .s_axi_awlock(1'b0)
    ,.s_axi_awcache(4'b0011), .s_axi_awprot(3'b000), .s_axi_awregion(4'b0), .s_axi_awqos(4'b0)
    ,.s_axi_awvalid(sa_awvalid), .s_axi_awready(sa_awready)
    ,.s_axi_wdata(sa_wdata), .s_axi_wstrb(sa_wstrb), .s_axi_wlast(sa_wlast)
    ,.s_axi_wvalid(sa_wvalid), .s_axi_wready(sa_wready)
    ,.s_axi_bid(sa_bid), .s_axi_bresp(sa_bresp), .s_axi_bvalid(sa_bvalid), .s_axi_bready(sa_bready)
    ,.s_axi_arid(sa_arid), .s_axi_araddr(sa_araddr), .s_axi_arlen(sa_arlen)
    ,.s_axi_arsize(3'b101), .s_axi_arburst(sa_arburst), .s_axi_arlock(1'b0)
    ,.s_axi_arcache(4'b0011), .s_axi_arprot(3'b000), .s_axi_arregion(4'b0), .s_axi_arqos(4'b0)
    ,.s_axi_arvalid(sa_arvalid), .s_axi_arready(sa_arready)
    ,.s_axi_rid(sa_rid), .s_axi_rdata(sa_rdata), .s_axi_rresp(sa_rresp)
    ,.s_axi_rlast(sa_rlast), .s_axi_rvalid(sa_rvalid), .s_axi_rready(sa_rready)
    ,.m_axi_aclk(ui_clk), .m_axi_aresetn(mig_aresetn)
    ,.m_axi_awid(c_awid), .m_axi_awaddr(c_awaddr), .m_axi_awlen(c_awlen)
    ,.m_axi_awsize(c_awsize), .m_axi_awburst(c_awburst), .m_axi_awlock(c_awlock)
    ,.m_axi_awcache(c_awcache), .m_axi_awprot(c_awprot), .m_axi_awregion(c_awregion), .m_axi_awqos(c_awqos)
    ,.m_axi_awvalid(c_awvalid), .m_axi_awready(c_awready)
    ,.m_axi_wdata(c_wdata), .m_axi_wstrb(c_wstrb), .m_axi_wlast(c_wlast)
    ,.m_axi_wvalid(c_wvalid), .m_axi_wready(c_wready)
    ,.m_axi_bid(c_bid), .m_axi_bresp(c_bresp), .m_axi_bvalid(c_bvalid), .m_axi_bready(c_bready)
    ,.m_axi_arid(c_arid), .m_axi_araddr(c_araddr), .m_axi_arlen(c_arlen)
    ,.m_axi_arsize(c_arsize), .m_axi_arburst(c_arburst), .m_axi_arlock(c_arlock)
    ,.m_axi_arcache(c_arcache), .m_axi_arprot(c_arprot), .m_axi_arregion(c_arregion), .m_axi_arqos(c_arqos)
    ,.m_axi_arvalid(c_arvalid), .m_axi_arready(c_arready)
    ,.m_axi_rid(c_rid), .m_axi_rdata(c_rdata), .m_axi_rresp(c_rresp)
    ,.m_axi_rlast(c_rlast), .m_axi_rvalid(c_rvalid), .m_axi_rready(c_rready)
);

assign uart_rx_out = soc_uart_tx;

//------------- QSPI flash:DQ 双向 + SCK 借道 STARTUPE2 -------------
genvar gi;
generate for (gi = 0; gi < 4; gi = gi + 1) begin : g_qspi_io
    IOBUF u_iobuf (.IO(qspi_dq[gi]), .I(qspi_io_o_w[gi]),
                   .O(qspi_io_i_w[gi]), .T(~qspi_io_oe_w[gi]));
end endgenerate

// ★CCLK 暖机:配置结束后 USRCCLKO 的前 3 个沿被内部 mux 吃掉(UG470),
//   先空发 8 拍(CS 此时为高,flash 不理会),再把时钟交给 SoC 的 qspi_clk。
wire startup_eos;
reg  [3:0] cclk_warm_q;
always @(posedge clk_soc or posedge rst_soc) begin
    if (rst_soc)                cclk_warm_q <= 4'd0;
    else if (!cclk_warm_q[3])   cclk_warm_q <= cclk_warm_q + 4'd1;
end
wire cclk_warmup = ~cclk_warm_q[3];
wire usrcclk_w   = cclk_warmup ? cclk_warm_q[0] : qspi_clk_w;

STARTUPE2 u_startup (
     .USRCCLKO (usrcclk_w)      // fabric → CCLK 引脚(flash SCK)
    ,.USRCCLKTS(1'b0)           // 0 = 使能输出
    ,.EOS      (startup_eos)
    ,.CFGCLK(), .CFGMCLK(), .PREQ()
    ,.CLK(1'b0), .GSR(1'b0), .GTS(1'b0), .KEYCLEARB(1'b1)
    ,.PACK(1'b0), .USRDONEO(1'b1), .USRDONETS(1'b1)
);

//------------- LED -------------
reg [25:0] heartbeat_q;
always @(posedge clk_soc) heartbeat_q <= heartbeat_q + 26'd1;
reg [22:0] uart_act_q;
always @(posedge clk_soc) begin
    if (!soc_uart_tx)         uart_act_q <= {23{1'b1}};
    else if (uart_act_q != 0) uart_act_q <= uart_act_q - 23'd1;
end
assign led[0] = init_calib_complete;
assign led[1] = heartbeat_q[25];
assign led[2] = soc_mmcm_locked;
assign led[3] = (uart_act_q != 0);

endmodule
