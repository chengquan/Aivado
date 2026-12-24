//-----------------------------------------------------------------
// zcu102_top.v —— ZCU102(XCZU9EG-2FFVB1156E)板级顶层,阶段①【新板亮机探针】
//                 (Genesys2 genesys2_top.v 的 UltraScale+ 移植)
//-----------------------------------------------------------------
// 时钟:板载 300MHz 差分 `user_si570_sysclk`(AL8/AL7,DIFF_SSTL12)
//       → IBUFDS → MMCME4 ×4/÷24 → 50.02MHz。
//       不用 125MHz sysclk(G21/F21):那两个脚在 **HD(高密度)IO bank** 里,
//         而 HD bank **没有能驱动 MMCM 的站点**,`place_design` 会被 `[DRC PLHDIO-4]`
//         拒跑(综合阶段查不出来,DRC 在 place 前才做)。
//       用 SI570 这一路的理由:它是这块板**板卡文件里唯一的**时钟接口
//         (`get_board_part_interfaces` 查得);它在 1.2V 的 DDR4 bank 里,
//         本板 **PL DDR4 校准 17 级全 PASS** 证明那路 SI570 在、那个 bank 上电。
// 复位:CPU_RESET 按键【高有效】(ZCU102 与 Genesys2 相反!)与 MMCM locked 共同
//       异步置位、同步释放。
// 内存:阶段①不接 DDR4,用片上 axi4_bram(256KB,$readmemh 把程序烤进 bitstream);
//       阶段②以前换 ddr4 IP + axi_clock_converter(zcu102_top_ddr.v,2026-12-09 删了);现在阶段②是纯 PS 平台
//       (fpga/zcu102_psddr/fpga_rtl_psonly/zcu102_top_psonly.v:不接 PL DDR4,DRAM 全经 S_AXI_HP0 进 PS-DDR)。
// 加载:boot_mode_i=1(直接放行),CPU 复位释放即从 0x80000000(BRAM)取指。
// UART:板载 CP2108 的 PL 通道;波特率由综合宏 UART_BIT_DIV 定(50MHz/434 ≈ 115200 8N1)。
//       ZCU102 的引脚名是 FPGA 视角(与 Digilent 的 FTDI 视角相反):
//       uart2_PL_RX(E13)= 进 FPGA = 我们的 RX;uart2_PL_TX(F13)= 出 FPGA = 我们的 TX。
// LED(高有效,8 个):0=boot_done 1=心跳 2=MMCM locked 3=UART TX 活动 4=已出复位 5..7=保留
//-----------------------------------------------------------------
module zcu102_top
(
     input        sys_clk_p       // 300MHz 差分时钟(user_si570_sysclk,AL8/AL7)
    ,input        sys_clk_n
    ,input        cpu_reset       // 高有效按键(ZCU102 CPU_RESET,AM13)
    ,input        uart_rx_in      // CP2108 → FPGA(SoC 的 RX)
    ,output       uart_tx_out     // FPGA → CP2108(SoC 的 TX)
    ,output [7:0] led
);

//------------- 时钟:IBUFDS + MMCME4(300MHz → 50.02MHz) -------------
wire clk125_ibuf, clk_fb, clk_fb_buf, clk_soc_mmcm, clk_soc, mmcm_locked;
//   (网名沿用 clk125_ibuf,只为少改动;它现在带的是 300MHz)

IBUFDS u_ibufds_sys (.I(sys_clk_p), .IB(sys_clk_n), .O(clk125_ibuf));

MMCME4_BASE #(                 // UltraScale+ 是 MMCME4,不是 7 系的 MMCME2
     .CLKIN1_PERIOD   (3.332)  // 300.12MHz(user_si570_sysclk)
    ,.CLKFBOUT_MULT_F (4.000)  // VCO = 1200.48MHz(ZU+ -2 档 MMCM VCO 800~1600MHz)
    ,.DIVCLK_DIVIDE   (1)
    ,.CLKOUT0_DIVIDE_F(24.000) // 1200.48/24 = 50.02MHz;24.000 是 0.125 的整数倍
                               //   (非整数倍会在 write_bitstream 前被 DRC AVAL-168 挡死,§9.55)
) u_mmcm (
     .CLKIN1   (clk125_ibuf)
    ,.CLKFBIN  (clk_fb_buf)
    ,.CLKFBOUT (clk_fb)
    ,.CLKFBOUTB()
    ,.CLKOUT0  (clk_soc_mmcm)
    ,.CLKOUT0B (), .CLKOUT1(), .CLKOUT1B(), .CLKOUT2(), .CLKOUT2B()
    ,.CLKOUT3  (), .CLKOUT3B(), .CLKOUT4(), .CLKOUT5(), .CLKOUT6()
    ,.LOCKED   (mmcm_locked)
    ,.PWRDWN   (1'b0)
    ,.RST      (1'b0)
);

BUFGCE u_bufg_fb  (.I(clk_fb),       .CE(1'b1), .O(clk_fb_buf));
BUFGCE u_bufg_soc (.I(clk_soc_mmcm), .CE(1'b1), .O(clk_soc));

//------------- 复位:异步置位、同步释放(SoC 为高有效 rst_i) -------------
wire rst_async = cpu_reset | (~mmcm_locked);      // 按键高有效,不取反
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
    // UART
    ,.uart_rx_i      (uart_rx_in)
    ,.uart_tx_o      (soc_uart_tx)
    // SPI:阶段①不接外设
    ,.spi_miso_i     (1'b0)
    ,.spi_clk_o      (), .spi_mosi_o(), .spi_cs_o()
    // QSPI flash:本板 PL 侧没有(挂 PS MIO);IO 输入拉高(空闲态)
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
    ,.MEM_INIT_FILE("mem_init.hex")   // build_stage1.tcl 把程序 hex 摆到综合工作目录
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

assign uart_tx_out = soc_uart_tx;

//------------- LED 观测(ZCU102 的 LED 高有效)-------------
reg [25:0] heartbeat_q;
always @(posedge clk_soc) heartbeat_q <= heartbeat_q + 26'd1;

// UART TX 活动:低电平(起始位/数据)时拉伸点亮 ~0.1s
reg [22:0] uart_act_q;
always @(posedge clk_soc) begin
    if (!soc_uart_tx)          uart_act_q <= {23{1'b1}};
    else if (uart_act_q != 0)  uart_act_q <= uart_act_q - 23'd1;
end

assign led[0] = boot_done;
assign led[1] = heartbeat_q[25];        // 50MHz/2^26 ≈ 0.75Hz 翻转
assign led[2] = mmcm_locked;
assign led[3] = (uart_act_q != 0);
assign led[4] = ~rst_soc;
assign led[7:5] = 3'b000;

endmodule
