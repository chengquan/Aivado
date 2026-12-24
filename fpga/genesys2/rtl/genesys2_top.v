//-----------------------------------------------------------------
// genesys2_top.v —— Genesys2(XC7K325T-2FFG900C)板级顶层,阶段①
//-----------------------------------------------------------------
// 时钟:板载 200MHz 差分 → IBUFDS → MMCM ×5/÷20 → 50MHz SoC 时钟。
// 复位:CPU_RESETN(低有效按键)与 MMCM locked 共同异步置位、同步释放。
// 内存:阶段①不接 DDR3,用片上 axi4_bram(256KB,$readmemh 烤程序进 bitstream);
//       阶段②换 MIG + axi_clock_converter,顶层其余不动。
// 加载:boot_mode_i=1(直接放行),CPU 复位释放即从 0x80000000(BRAM)取指。
// UART:板载 FTDI;波特率由综合宏 UART_BIT_DIV 定(50MHz/434 ≈ 115200 8N1)。
//       注意 Digilent 引脚名是 FTDI 视角:uart_tx_in=进FPGA(我们的RX),
//       uart_rx_out=出FPGA(我们的TX)。
// LED:0=boot_done 1=心跳(~1.5Hz) 2=MMCM locked 3=UART TX 活动。
//-----------------------------------------------------------------
module genesys2_top
(
     input        sysclk_p        // 200MHz 差分时钟
    ,input        sysclk_n
    ,input        cpu_resetn      // 板上红色复位键,低有效
    ,input        uart_tx_in      // FTDI → FPGA(SoC 的 RX)
    ,output       uart_rx_out     // FPGA → FTDI(SoC 的 TX)
    ,output [3:0] led
);

//------------- 时钟:IBUFDS + MMCM(200MHz → 50MHz) -------------
wire clk200_ibuf, clk_fb, clk_fb_buf, clk_soc_mmcm, clk_soc, mmcm_locked;

IBUFDS u_ibufds_sys (.I(sysclk_p), .IB(sysclk_n), .O(clk200_ibuf));

MMCME2_BASE #(
     .CLKIN1_PERIOD   (5.000)     // 200MHz
    ,.CLKFBOUT_MULT_F (5.000)     // VCO = 1000MHz
    ,.DIVCLK_DIVIDE   (1)
    ,.CLKOUT0_DIVIDE_F(20.000)    // 1000/20 = 50MHz
) u_mmcm (
     .CLKIN1   (clk200_ibuf)
    ,.CLKFBIN  (clk_fb_buf)
    ,.CLKFBOUT (clk_fb)
    ,.CLKOUT0  (clk_soc_mmcm)
    ,.CLKOUT0B (), .CLKOUT1(), .CLKOUT1B(), .CLKOUT2(), .CLKOUT2B()
    ,.CLKOUT3  (), .CLKOUT3B(), .CLKOUT4(), .CLKOUT5(), .CLKOUT6()
    ,.LOCKED   (mmcm_locked)
    ,.PWRDWN   (1'b0)
    ,.RST      (1'b0)
);

BUFG u_bufg_fb  (.I(clk_fb),       .O(clk_fb_buf));
BUFG u_bufg_soc (.I(clk_soc_mmcm), .O(clk_soc));

//------------- 复位:异步置位、同步释放(SoC 为高有效 rst_i) -------------
wire rst_async = (~cpu_resetn) | (~mmcm_locked);
reg [3:0] rst_sync_q = 4'hF;
always @(posedge clk_soc or posedge rst_async) begin
    if (rst_async) rst_sync_q <= 4'hF;
    else           rst_sync_q <= {rst_sync_q[2:0], 1'b0};
end
wire rst_soc = rst_sync_q[3];

//------------- SoC ↔ 片上 BRAM 内存(阶段①) -------------
localparam DRAM_DW = 32;

wire        m_awvalid, m_wvalid, m_wlast, m_bready, m_arvalid, m_rready;
wire        m_awready, m_wready, m_bvalid, m_arready, m_rvalid, m_rlast;
wire [31:0] m_awaddr, m_araddr;
wire [ 3:0] m_awid, m_arid, m_bid, m_rid;
wire [ 7:0] m_awlen, m_arlen;
wire [ 1:0] m_awburst, m_arburst, m_bresp, m_rresp;
wire [DRAM_DW-1:0]   m_wdata, m_rdata;
wire [DRAM_DW/8-1:0] m_wstrb;

wire soc_uart_tx, boot_done, boot_active;

biriscv_soc #(.DRAM_DW(DRAM_DW)) u_soc
(
     .clk_i          (clk_soc)
    ,.rst_i          (rst_soc)
    ,.reset_vector_i (32'h8000_0000)
    ,.boot_mode_i    (1'b1)          // 直接放行:程序已在 BRAM,不走 QSPI 引导
    ,.boot_active_o  (boot_active)
    ,.boot_done_o    (boot_done)
    // DRAM AXI 主口 → 片上 BRAM
    ,.mem_awvalid_o(m_awvalid), .mem_awaddr_o(m_awaddr), .mem_awid_o(m_awid)
    ,.mem_awlen_o(m_awlen), .mem_awburst_o(m_awburst), .mem_awready_i(m_awready)
    ,.mem_wvalid_o(m_wvalid), .mem_wdata_o(m_wdata), .mem_wstrb_o(m_wstrb)
    ,.mem_wlast_o(m_wlast), .mem_wready_i(m_wready)
    ,.mem_bvalid_i(m_bvalid), .mem_bresp_i(m_bresp), .mem_bid_i(m_bid), .mem_bready_o(m_bready)
    ,.mem_arvalid_o(m_arvalid), .mem_araddr_o(m_araddr), .mem_arid_o(m_arid)
    ,.mem_arlen_o(m_arlen), .mem_arburst_o(m_arburst), .mem_arready_i(m_arready)
    ,.mem_rvalid_i(m_rvalid), .mem_rdata_i(m_rdata), .mem_rresp_i(m_rresp)
    ,.mem_rid_i(m_rid), .mem_rlast_i(m_rlast), .mem_rready_o(m_rready)
    // UART(FTDI 视角引脚名交叉)
    ,.uart_rx_i      (uart_tx_in)
    ,.uart_tx_o      (soc_uart_tx)
    // SPI:阶段①不接外设
    ,.spi_miso_i     (1'b0)
    ,.spi_clk_o      (), .spi_mosi_o(), .spi_cs_o()
    // QSPI flash:阶段①不用(boot_mode=1 不会访问);IO 输入拉高(空闲态)
    ,.qspi_io_i      (4'hF)
    ,.qspi_io_o      (), .qspi_io_oe_o(), .qspi_clk_o(), .qspi_cs_o()
    // GPIO:未接
    ,.gpio_input_i   (32'h0)
    ,.gpio_output_o  (), .gpio_output_enable_o()
    // JTAG 调试口:阶段①不接(TMS=1/TDI=1 保持 test-logic-reset)
    ,.jtag_tck_i     (1'b0)
    ,.jtag_tms_i     (1'b1)
    ,.jtag_tdi_i     (1'b1)
    ,.jtag_tdo_o     ()
    // (tdmi_* 直驱 DMI 口在 SIM_SELFTEST 下才存在,综合态无此口)
    ,.intr_o         ()
);

axi4_bram #(
     .DATA_WIDTH   (DRAM_DW)
    ,.MEM_KB       (256)
    ,.MEM_INIT_FILE("mem_init.hex")   // build_stage1.tcl 把程序 hex 拷到综合工作目录
) u_bram (
     .clk_i(clk_soc), .rst_i(rst_soc)
    ,.awvalid_i(m_awvalid), .awaddr_i(m_awaddr), .awid_i(m_awid)
    ,.awlen_i(m_awlen), .awburst_i(m_awburst), .awready_o(m_awready)
    ,.wvalid_i(m_wvalid), .wdata_i(m_wdata), .wstrb_i(m_wstrb)
    ,.wlast_i(m_wlast), .wready_o(m_wready)
    ,.bvalid_o(m_bvalid), .bresp_o(m_bresp), .bid_o(m_bid), .bready_i(m_bready)
    ,.arvalid_i(m_arvalid), .araddr_i(m_araddr), .arid_i(m_arid)
    ,.arlen_i(m_arlen), .arburst_i(m_arburst), .arready_o(m_arready)
    ,.rvalid_o(m_rvalid), .rdata_o(m_rdata), .rresp_o(m_rresp)
    ,.rid_o(m_rid), .rlast_o(m_rlast), .rready_i(m_rready)
);

assign uart_rx_out = soc_uart_tx;

//------------- LED 观测 -------------
reg [25:0] heartbeat_q;
always @(posedge clk_soc) heartbeat_q <= heartbeat_q + 26'd1;

// UART TX 活动:低电平(起始位/数据)时拉伸点亮 ~0.1s
reg [22:0] uart_act_q;
always @(posedge clk_soc) begin
    if (!soc_uart_tx)          uart_act_q <= {23{1'b1}};
    else if (uart_act_q != 0)  uart_act_q <= uart_act_q - 23'd1;
end

assign led[0] = boot_done;
assign led[1] = heartbeat_q[25];
assign led[2] = mmcm_locked;
assign led[3] = (uart_act_q != 0);

endmodule
