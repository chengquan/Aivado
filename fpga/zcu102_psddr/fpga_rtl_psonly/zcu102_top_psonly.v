//-----------------------------------------------------------------
// zcu102_top_psonly.v —— ZCU102 纯 PS 平台顶层:不用 PL 侧 DDR4,SoC 的全部 DRAM 访问都经 S_AXI_HP0 进 PS-DDR。
//
// 与以前混合平台的 zcu102_top_psddr.v(2026-12-09 删了)的区别(其余照搬):
//   ① 没有 PL DDR4 / MIG(以前混合平台的 ddr4_0 IP 和 c0_ddr4_* 引脚全部去掉)。
//   ② 时钟:混合平台由 MIG 的 ui_clk(300 MHz)驱动 MMCM;这里直接用板上 Si570 的 300 MHz 差分时钟
//      (AL8/AL7,即混合平台喂给 MIG 的那一对,约束见 zcu102_psonly.xdc),经 IBUFDS 进同一个 MMCME4:
//        CLKOUT0 ÷12 = 100 MHz  SoC 时钟(与混合平台相同)
//        CLKOUT1 ÷4  = 300 MHz  HP 侧时钟,对应混合平台的 ui_clk(TS_WIDE 档 cdc256 / dwconv / HP0 都在这个域)
//      两个时钟频率与混合平台一致,所以两版的周期数可以直接比。
//   ③ 地址:axi_router_psonly 只分两路 —— 0x8F 窗口 → 装载器 ROM,其余全部 → HP0,并换算成 PS 物理地址:
//        SoC 0x8000_0000..0xBFFF_FFFF → PS 0x4000_0000..0x7FFF_FFFF(程序、栈、装载器写入区、默认固件的数据)
//        SoC 0xC000_0000..0xFFFF_FFFF → PS 0x0000_0000..0x3FFF_FFFF(与混合平台相同)
//      HP0 地址 49 位,这里送 {18'b0, phys[30:0]}。CPU 的可缓存窗口仍是 0x8000_0000..0x83FF_FFFF(riscv_top 参数,没动),
//      所以程序和栈照旧走 D/I cache,只是 cache 缺失时的回填走 HP0。
//   ④ 复位:SoC 等 MMCM 锁定即出复位(没有 DDR4 校准要等)。PS-DDR 必须在 SoC 第一次访问 DRAM 之前起来:
//      板级流程是 FSBL(拉起 PS-DDR)→ 烧本 bit → psu_init + 解除 PS/PL 隔离 → 串口装载器才开始写 DRAM。
//      装载器本身跑在 ROM 里、栈也在 ROM 里(link_rom.ld),在收到串口命令以前不碰 DRAM,所以这个顺序是安全的。
//   ⑤ 去掉了调试 ILA(ila_hp)和 mark_debug 计数器。
//   ⑥ ACC_RD512(= ACC_MX_RD512 和 / 或 ACC_GEMM_WT_RD512,见 acc_rd512.vh;要 TS_WIDE):SoC 多出加速器的 512 位只读主口 memx_*
//      (MX 算子的读口、矩阵组 GEMM 的宽装载,两家都编进来时平铺顶层分时合用)。
//      axi_rd_2path 把它拆成两条 256 位读路(突发轮流分),每条照 HP0 那条 256 位路接一份只读的:
//      地址换算(同 axi_router_psonly 的 ps_phys)→ axi_cdc256 → axi_dwconv → S_AXI_HP2_FPD / S_AXI_HP3_FPD。
//      为什么是 HP2 + HP3:两者在 PS 里走 DDR 控制器的不同口(HP1 / HP2 共用一个),又都不碰 CPU 也在用的 HP0 和 SoC 的仲裁器;
//      带宽:512 位 × 100 MHz = 6.4 GB/s,一个 HP 口(128 位 × 300 MHz)只有 4.8 GB/s,两条 256 位 × 100 MHz 的路正好 6.4 GB/s。
//      block design 要同时开 HP2 / HP3(build_ps_common.tcl 认入口设的 MX_HP23 或 GEMM_HP23)。
//   ⑦ ACC_WT_HP3(multi-hp 研究,默认不编;要 TS_WIDE;和 ⑥ 的 ACC_RD512 都用 HP3,只能开一个):SoC 多出一个只读主口 memw_*(矩阵组的权重读,已过 4 KB 拆分),
//      这里照 HP0 那条 256 位路再接一份只读的:地址换算(同 axi_router_psonly 的 ps_phys)→ axi_cdc256 → axi_dwconv → S_AXI_HP3_FPD。
//      HP3 和 HP0 在 PS 里走 DDR 控制器的不同口(HP1 / HP2 共用一个口,所以挑 HP3)。block design 要同时开 HP3(build_ps_common.tcl 认 ACC_WT_HP3)。
//
// LED(高有效):0=MMCM 锁定 1=心跳 2=HP 侧已出复位 3=UART TX 活动 4=SoC 已出复位 5=PS pl_resetn0 6/7=DIP SW0/SW7 回显
//-----------------------------------------------------------------
`include "acc_rd512.vh"   // ACC_RD512 = ACC_MX_RD512 或 ACC_GEMM_WT_RD512(平台 512 位读口的总开关)
module zcu102_top_psonly
(
     input         sys_clk_p       // 板上 Si570 300 MHz 差分时钟,正端(AL8)
    ,input         sys_clk_n       // 板上 Si570 300 MHz 差分时钟,负端(AL7)
    ,input         cpu_reset       // CPU_RESET 按键,高有效
    ,input         uart_rx_in      // CP2108 → FPGA(SoC 串口接收)
    ,output        uart_tx_out     // FPGA → CP2108(SoC 串口发送)
    ,input  [ 7:0] dip_sw          // 8 位用户 DIP 开关(GPIO bit8:1)
    ,output [ 7:0] led             // 8 个用户 LED,含义见文件头
    ,input         pmod_jtag_tck   // RISC-V 调试 JTAG(PMOD0),TCK
    ,input         pmod_jtag_tms   // RISC-V 调试 JTAG(PMOD0),TMS
    ,input         pmod_jtag_tdi   // RISC-V 调试 JTAG(PMOD0),TDI
    ,output        pmod_jtag_tdo   // RISC-V 调试 JTAG(PMOD0),TDO
);

// SoC 侧 DRAM 位宽:默认 128;+define+TS_WIDE → 256(CNN 的交付档都开 TS_WIDE):算子口 256 位(Tout=16)时 DRAM 路若只有 128,
//   加速器 DMA 路上会出现 256→128 真降位(soc.v 记过这种配置会挂死),所以整条 SoC DRAM 路保持 256,降位放到 HP0 前的 axi_dwconv;
//   +define+TS_DW64 → 64(窄平台,tracker 27:8×8 的 INT8 卷积一拍只收 64 位;HP0 仍是 128 位,见下面 g_hp64)
`ifdef TS_WIDE
`ifdef TS_DW64
    TS_WIDE_and_TS_DW64_both_set u_dw_excl ();   // 故意不存在的模块:两个位宽宏只能开一个
`endif
localparam DW = 256;
`elsif TS_DW64
localparam DW = 64;
`else
localparam DW = 128;
`endif

//------------- 时钟:Si570 300 MHz → MMCM → 100 MHz(SoC)+ 300 MHz(HP 侧)-------------
// 档位与以前混合平台的 zcu102_top_psddr.v 相同(VCO 1200 MHz / DIV;DIV 必须是 0.125 的整数倍,每档要配对应的 UART_BIT_DIV)
`ifndef SOC_CLK_DIV
`ifdef SOC_100MHZ
`define SOC_CLK_DIV 12.000           // 100 MHz(CNN 交付档,UART_BIT_DIV=99)
`elsif SOC_50MHZ
`define SOC_CLK_DIV 24.000           //  50 MHz(UART_BIT_DIV=49)
`else
`define SOC_CLK_DIV 12.000           // 默认 100 MHz,与 uart_lite 的默认 BIT_DIV=99 成对
`endif
`endif
wire sys_clk_ibuf;
IBUFDS u_ibufds_sys (.I(sys_clk_p), .IB(sys_clk_n), .O(sys_clk_ibuf));

wire clk_fb, clk_fb_buf, clk_soc_mmcm, clk_hp_mmcm, clk_soc, clk_hp, mmcm_locked;
MMCME4_BASE #(
     .CLKIN1_PERIOD   (3.333)        // 300 MHz
    ,.CLKFBOUT_MULT_F (4.000)        // VCO = 1200 MHz
    ,.DIVCLK_DIVIDE   (1)
    ,.CLKOUT0_DIVIDE_F(`SOC_CLK_DIV) // SoC:÷12 = 100 MHz
    ,.CLKOUT1_DIVIDE  (4)            // HP 侧:÷4 = 300 MHz
) u_mmcm_soc (
     .CLKIN1(sys_clk_ibuf), .CLKFBIN(clk_fb_buf), .CLKFBOUT(clk_fb), .CLKFBOUTB()
    ,.CLKOUT0(clk_soc_mmcm), .CLKOUT0B()
    ,.CLKOUT1(clk_hp_mmcm),  .CLKOUT1B()
    ,.CLKOUT2(), .CLKOUT2B(), .CLKOUT3(), .CLKOUT3B(), .CLKOUT4(), .CLKOUT5(), .CLKOUT6()
    ,.LOCKED(mmcm_locked), .PWRDWN(1'b0), .RST(cpu_reset)
);
BUFGCE u_bufg_fb  (.I(clk_fb),       .CE(1'b1), .O(clk_fb_buf));
BUFGCE u_bufg_soc (.I(clk_soc_mmcm), .CE(1'b1), .O(clk_soc));
BUFGCE u_bufg_hp  (.I(clk_hp_mmcm),  .CE(1'b1), .O(clk_hp));

//------------- 复位:等 MMCM 锁定,两个时钟域各自异步置位、同步释放 -------------
wire rst_async = cpu_reset | ~mmcm_locked;
reg [3:0] rst_soc_q = 4'hF;
always @(posedge clk_soc or posedge rst_async)
    if (rst_async) rst_soc_q <= 4'hF;
    else           rst_soc_q <= {rst_soc_q[2:0], 1'b0};
wire rst_soc  = rst_soc_q[3];
wire soc_rstn = ~rst_soc;

reg [3:0] rst_hp_q = 4'hF;
always @(posedge clk_hp or posedge rst_async)
    if (rst_async) rst_hp_q <= 4'hF;
    else           rst_hp_q <= {rst_hp_q[2:0], 1'b0};
wire hp_aresetn = ~rst_hp_q[3];

//------------- SoC -------------
wire        m_awvalid, m_wvalid, m_wlast, m_bready, m_arvalid, m_rready;
wire        m_awready, m_wready, m_bvalid, m_arready, m_rvalid, m_rlast;
wire [31:0] m_awaddr, m_araddr;
wire [ 3:0] m_awid, m_arid, m_bid, m_rid;
wire [ 7:0] m_awlen, m_arlen;
wire [ 1:0] m_awburst, m_arburst, m_bresp, m_rresp;
wire [DW-1:0]   m_wdata, m_rdata;
wire [DW/8-1:0] m_wstrb;
wire soc_uart_tx;
`ifdef ACC_WT_HP3
// 第二个只读主口(权重 → HP3)
wire        mw_arvalid, mw_arready, mw_rvalid, mw_rready, mw_rlast;
wire [31:0] mw_araddr;
wire [ 3:0] mw_arid, mw_rid;
wire [ 7:0] mw_arlen;
wire [ 1:0] mw_arburst, mw_rresp;
wire [DW-1:0] mw_rdata;
`endif
`ifdef ACC_RD512
// MX 算子的 512 位只读主口
wire         mx_arvalid, mx_arready, mx_rvalid, mx_rready, mx_rlast;
wire [ 31:0] mx_araddr;
wire [  3:0] mx_arid;
wire [  7:0] mx_arlen;
wire [511:0] mx_rdata;
wire [  1:0] mx_rresp;
`endif

biriscv_soc #(.DRAM_DW(DW), .QSPI_BOOT_LEN(32'd8192)
             ,.QSPI_BOOT_DST(32'h8F00_0000)) u_soc
(
     .clk_i(clk_soc), .rst_i(rst_soc)
    ,.reset_vector_i (32'h8F00_0000)        // 从装载器 ROM 启动
    ,.boot_mode_i    (1'b1)                 // 恒 1:硬件不搬 flash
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
    ,.uart_rx_i(uart_rx_in), .uart_tx_o(soc_uart_tx)
    ,.spi_miso_i(1'b0), .spi_clk_o(), .spi_mosi_o(), .spi_cs_o()
    ,.qspi_io_i(4'hF), .qspi_io_o(), .qspi_io_oe_o(), .qspi_clk_o(), .qspi_cs_o()
    ,.gpio_input_i({23'h0, dip_sw, 1'b1}), .gpio_output_o(), .gpio_output_enable_o()  // bit0 恒 1 = 装载器走 UART
    ,.jtag_tck_i(pmod_jtag_tck), .jtag_tms_i(pmod_jtag_tms)
    ,.jtag_tdi_i(pmod_jtag_tdi), .jtag_tdo_o(pmod_jtag_tdo)
    ,.intr_o()
`ifdef ACC_RD512
    ,.memx_arid_o(mx_arid), .memx_araddr_o(mx_araddr), .memx_arlen_o(mx_arlen), .memx_arvalid_o(mx_arvalid), .memx_arready_i(mx_arready)
    ,.memx_rdata_i(mx_rdata), .memx_rresp_i(mx_rresp), .memx_rlast_i(mx_rlast), .memx_rvalid_i(mx_rvalid), .memx_rready_o(mx_rready)
`endif
`ifdef ACC_WT_HP3
    ,.memw_arid_o(mw_arid), .memw_araddr_o(mw_araddr), .memw_arlen_o(mw_arlen), .memw_arburst_o(mw_arburst)
    ,.memw_arvalid_o(mw_arvalid), .memw_arready_i(mw_arready)
    ,.memw_rid_i(mw_rid), .memw_rdata_i(mw_rdata), .memw_rresp_i(mw_rresp), .memw_rlast_i(mw_rlast)
    ,.memw_rvalid_i(mw_rvalid), .memw_rready_o(mw_rready)
`endif
);

//------------- 地址分流:0x8F → ROM(B),其余 → PS-DDR(C,地址已换算)-------------
wire        sb_awvalid, sb_awready, sb_wvalid, sb_wready, sb_wlast;
wire        sb_bvalid, sb_bready, sb_arvalid, sb_arready, sb_rvalid, sb_rready, sb_rlast;
wire [31:0] sb_awaddr, sb_araddr;
wire [ 3:0] sb_awid, sb_arid, sb_bid, sb_rid;
wire [ 7:0] sb_awlen, sb_arlen;
wire [ 1:0] sb_awburst, sb_arburst, sb_bresp, sb_rresp;
wire [DW-1:0]   sb_wdata, sb_rdata;
wire [DW/8-1:0] sb_wstrb;

wire        sc_awvalid, sc_awready, sc_wvalid, sc_wready, sc_wlast;
wire        sc_bvalid, sc_bready, sc_arvalid, sc_arready, sc_rvalid, sc_rready, sc_rlast;
wire [31:0] sc_awaddr, sc_araddr;
wire [ 3:0] sc_awid, sc_arid, sc_bid, sc_rid;
wire [ 7:0] sc_awlen, sc_arlen;
wire [ 1:0] sc_awburst, sc_arburst, sc_bresp, sc_rresp;
wire [DW-1:0]   sc_wdata, sc_rdata;
wire [DW/8-1:0] sc_wstrb;

axi_router_psonly #(.DATA_WIDTH(DW), .WIN_HI8(8'h8F)) u_router (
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
    ,.b_awvalid_o(sb_awvalid), .b_awaddr_o(sb_awaddr), .b_awid_o(sb_awid)
    ,.b_awlen_o(sb_awlen), .b_awburst_o(sb_awburst), .b_awready_i(sb_awready)
    ,.b_wvalid_o(sb_wvalid), .b_wdata_o(sb_wdata), .b_wstrb_o(sb_wstrb)
    ,.b_wlast_o(sb_wlast), .b_wready_i(sb_wready)
    ,.b_bvalid_i(sb_bvalid), .b_bresp_i(sb_bresp), .b_bid_i(sb_bid), .b_bready_o(sb_bready)
    ,.b_arvalid_o(sb_arvalid), .b_araddr_o(sb_araddr), .b_arid_o(sb_arid)
    ,.b_arlen_o(sb_arlen), .b_arburst_o(sb_arburst), .b_arready_i(sb_arready)
    ,.b_rvalid_i(sb_rvalid), .b_rdata_i(sb_rdata), .b_rresp_i(sb_rresp)
    ,.b_rid_i(sb_rid), .b_rlast_i(sb_rlast), .b_rready_o(sb_rready)
    ,.c_awvalid_o(sc_awvalid), .c_awaddr_o(sc_awaddr), .c_awid_o(sc_awid)
    ,.c_awlen_o(sc_awlen), .c_awburst_o(sc_awburst), .c_awready_i(sc_awready)
    ,.c_wvalid_o(sc_wvalid), .c_wdata_o(sc_wdata), .c_wstrb_o(sc_wstrb)
    ,.c_wlast_o(sc_wlast), .c_wready_i(sc_wready)
    ,.c_bvalid_i(sc_bvalid), .c_bresp_i(sc_bresp), .c_bid_i(sc_bid), .c_bready_o(sc_bready)
    ,.c_arvalid_o(sc_arvalid), .c_araddr_o(sc_araddr), .c_arid_o(sc_arid)
    ,.c_arlen_o(sc_arlen), .c_arburst_o(sc_arburst), .c_arready_i(sc_arready)
    ,.c_rvalid_i(sc_rvalid), .c_rdata_i(sc_rdata), .c_rresp_i(sc_rresp)
    ,.c_rid_i(sc_rid), .c_rlast_i(sc_rlast), .c_rready_o(sc_rready)
);

//------------- 装载器 ROM(8 KB,位宽 = DW;loader_init.hex 由构建脚本放到综合工作目录)-------------
axi4_bram #(
     .DATA_WIDTH(DW), .MEM_KB(8)
    ,.MEM_INIT_FILE("loader_init.hex")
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

//------------- C 路 → HP0(128 位)-------------
// 两档照搬以前混合平台的 zcu102_top_psddr.v(2026-12-09 删了):
//   DW==64:axi_width_resizer 64 → 128 升宽,再同 DW==128(tracker 27 加的)。
//   DW==128:同 clk_soc 单域 axi_cdc 缓冲后直接进 HP0(HP0 时钟 = clk_soc)。
//   DW==256:axi_cdc256 先跨到 300 MHz HP 侧时钟(256 位整拍),再由 axi_dwconv 降到 128 位进 HP0(HP0 时钟 = clk_hp)。
// 进入跨域 FIFO 的地址按 16 字节取整(混合平台上 HP0 写对齐问题留下的做法,wstrb 选字节,读整拍)。
wire        hp_awvalid, hp_awready, hp_wvalid, hp_wready, hp_wlast;
wire        hp_bvalid, hp_bready, hp_arvalid, hp_arready, hp_rvalid, hp_rready, hp_rlast;
wire [31:0] hp_awaddr, hp_araddr;
wire [ 3:0] hp_awid, hp_arid;
wire [ 7:0] hp_awlen, hp_arlen;
wire [ 2:0] hp_awsize, hp_arsize, hp_awprot, hp_arprot;
wire [ 1:0] hp_awburst, hp_arburst, hp_bresp, hp_rresp;
wire [ 0:0] hp_awlock, hp_arlock;
wire [ 3:0] hp_awcache, hp_arcache, hp_awqos, hp_arqos;
wire [127:0] hp_wdata, hp_rdata;
wire [ 15:0] hp_wstrb;

generate
if (DW == 64) begin : g_hp64
    //   DW==64:先用仓库自己的 axi_width_resizer 把 64 位升到 128 位(同 clk_soc,升宽:写攒拍、读拆拍,UP_RD_PIPE 4 笔在途),
    //   再走 g_hp128 那条:axi_cdc(128)→ HP0(128 位,HP0 时钟 = clk_soc)。不另开 HP 口宽度、不另生成 IP;块设计和 128 位那档一样。
    //   读突发经升宽变短,不会超过 256 拍。
    wire        u64_awvalid, u64_awready, u64_wvalid, u64_wready, u64_wlast;
    wire        u64_bvalid, u64_bready, u64_arvalid, u64_arready, u64_rvalid, u64_rready, u64_rlast;
    wire [31:0] u64_awaddr, u64_araddr;
    wire [ 3:0] u64_awid, u64_arid, u64_bid, u64_rid;
    wire [ 7:0] u64_awlen, u64_arlen;
    wire [ 2:0] u64_awsize_unused, u64_arsize_unused;
    wire [ 1:0] u64_awburst, u64_arburst, u64_bresp, u64_rresp;
    wire [127:0] u64_wdata, u64_rdata;
    wire [ 15:0] u64_wstrb;
    axi_width_resizer #(.ID_WIDTH(4), .S_DW(64), .M_DW(128), .UP_RD_PIPE(1)) u_up64_hp (
         .clk_i(clk_soc), .rst_i(rst_soc)
        ,.s_awid_i(sc_awid), .s_awaddr_i(sc_awaddr), .s_awlen_i(sc_awlen), .s_awsize_i(3'b011), .s_awburst_i(sc_awburst)
        ,.s_awvalid_i(sc_awvalid), .s_awready_o(sc_awready)
        ,.s_wdata_i(sc_wdata), .s_wstrb_i(sc_wstrb), .s_wlast_i(sc_wlast), .s_wvalid_i(sc_wvalid), .s_wready_o(sc_wready)
        ,.s_bid_o(sc_bid), .s_bresp_o(sc_bresp), .s_bvalid_o(sc_bvalid), .s_bready_i(sc_bready)
        ,.s_arid_i(sc_arid), .s_araddr_i(sc_araddr), .s_arlen_i(sc_arlen), .s_arsize_i(3'b011), .s_arburst_i(sc_arburst)
        ,.s_arvalid_i(sc_arvalid), .s_arready_o(sc_arready)
        ,.s_rid_o(sc_rid), .s_rdata_o(sc_rdata), .s_rresp_o(sc_rresp), .s_rlast_o(sc_rlast), .s_rvalid_o(sc_rvalid), .s_rready_i(sc_rready)
        ,.m_awid_o(u64_awid), .m_awaddr_o(u64_awaddr), .m_awlen_o(u64_awlen), .m_awsize_o(u64_awsize_unused), .m_awburst_o(u64_awburst)
        ,.m_awvalid_o(u64_awvalid), .m_awready_i(u64_awready)
        ,.m_wdata_o(u64_wdata), .m_wstrb_o(u64_wstrb), .m_wlast_o(u64_wlast), .m_wvalid_o(u64_wvalid), .m_wready_i(u64_wready)
        ,.m_bid_i(u64_bid), .m_bresp_i(u64_bresp), .m_bvalid_i(u64_bvalid), .m_bready_o(u64_bready)
        ,.m_arid_o(u64_arid), .m_araddr_o(u64_araddr), .m_arlen_o(u64_arlen), .m_arsize_o(u64_arsize_unused), .m_arburst_o(u64_arburst)
        ,.m_arvalid_o(u64_arvalid), .m_arready_i(u64_arready)
        ,.m_rid_i(u64_rid), .m_rdata_i(u64_rdata), .m_rresp_i(u64_rresp), .m_rlast_i(u64_rlast), .m_rvalid_i(u64_rvalid), .m_rready_o(u64_rready)
    );
    axi_cdc u_cdc_hp (   // 和 g_hp128 同一个 axi_cdc,上游换成升宽之后的 128 位
         .s_axi_aclk(clk_soc), .s_axi_aresetn(soc_rstn)
        ,.s_axi_awid(u64_awid), .s_axi_awaddr({u64_awaddr[31:4],4'b0000}), .s_axi_awlen(u64_awlen)
        ,.s_axi_awsize(3'b100), .s_axi_awburst(u64_awburst), .s_axi_awlock(1'b0)
        ,.s_axi_awcache(4'b0011), .s_axi_awprot(3'b010), .s_axi_awregion(4'b0), .s_axi_awqos(4'b0)
        ,.s_axi_awvalid(u64_awvalid), .s_axi_awready(u64_awready)
        ,.s_axi_wdata(u64_wdata), .s_axi_wstrb(u64_wstrb), .s_axi_wlast(u64_wlast)
        ,.s_axi_wvalid(u64_wvalid), .s_axi_wready(u64_wready)
        ,.s_axi_bid(u64_bid), .s_axi_bresp(u64_bresp), .s_axi_bvalid(u64_bvalid), .s_axi_bready(u64_bready)
        ,.s_axi_arid(u64_arid), .s_axi_araddr({u64_araddr[31:4],4'b0000}), .s_axi_arlen(u64_arlen)
        ,.s_axi_arsize(3'b100), .s_axi_arburst(u64_arburst), .s_axi_arlock(1'b0)
        ,.s_axi_arcache(4'b0011), .s_axi_arprot(3'b010), .s_axi_arregion(4'b0), .s_axi_arqos(4'b0)
        ,.s_axi_arvalid(u64_arvalid), .s_axi_arready(u64_arready)
        ,.s_axi_rid(u64_rid), .s_axi_rdata(u64_rdata), .s_axi_rresp(u64_rresp)
        ,.s_axi_rlast(u64_rlast), .s_axi_rvalid(u64_rvalid), .s_axi_rready(u64_rready)
        ,.m_axi_aclk(clk_soc), .m_axi_aresetn(soc_rstn)
        ,.m_axi_awid(hp_awid), .m_axi_awaddr(hp_awaddr), .m_axi_awlen(hp_awlen)
        ,.m_axi_awsize(hp_awsize), .m_axi_awburst(hp_awburst), .m_axi_awlock(hp_awlock)
        ,.m_axi_awcache(hp_awcache), .m_axi_awprot(hp_awprot), .m_axi_awregion(), .m_axi_awqos(hp_awqos)
        ,.m_axi_awvalid(hp_awvalid), .m_axi_awready(hp_awready)
        ,.m_axi_wdata(hp_wdata), .m_axi_wstrb(hp_wstrb), .m_axi_wlast(hp_wlast)
        ,.m_axi_wvalid(hp_wvalid), .m_axi_wready(hp_wready)
        ,.m_axi_bid(4'b0), .m_axi_bresp(hp_bresp), .m_axi_bvalid(hp_bvalid), .m_axi_bready(hp_bready)
        ,.m_axi_arid(hp_arid), .m_axi_araddr(hp_araddr), .m_axi_arlen(hp_arlen)
        ,.m_axi_arsize(hp_arsize), .m_axi_arburst(hp_arburst), .m_axi_arlock(hp_arlock)
        ,.m_axi_arcache(hp_arcache), .m_axi_arprot(hp_arprot), .m_axi_arregion(), .m_axi_arqos(hp_arqos)
        ,.m_axi_arvalid(hp_arvalid), .m_axi_arready(hp_arready)
        ,.m_axi_rid(4'b0), .m_axi_rdata(hp_rdata), .m_axi_rresp(hp_rresp)
        ,.m_axi_rlast(hp_rlast), .m_axi_rvalid(hp_rvalid), .m_axi_rready(hp_rready)
    );
end else if (DW == 128) begin : g_hp128
    axi_cdc u_cdc_hp (
         .s_axi_aclk(clk_soc), .s_axi_aresetn(soc_rstn)
        ,.s_axi_awid(sc_awid), .s_axi_awaddr({sc_awaddr[31:4],4'b0000}), .s_axi_awlen(sc_awlen)
        ,.s_axi_awsize(3'b100), .s_axi_awburst(sc_awburst), .s_axi_awlock(1'b0)
        ,.s_axi_awcache(4'b0011), .s_axi_awprot(3'b010), .s_axi_awregion(4'b0), .s_axi_awqos(4'b0)
        ,.s_axi_awvalid(sc_awvalid), .s_axi_awready(sc_awready)
        ,.s_axi_wdata(sc_wdata), .s_axi_wstrb(sc_wstrb), .s_axi_wlast(sc_wlast)
        ,.s_axi_wvalid(sc_wvalid), .s_axi_wready(sc_wready)
        ,.s_axi_bid(sc_bid), .s_axi_bresp(sc_bresp), .s_axi_bvalid(sc_bvalid), .s_axi_bready(sc_bready)
        ,.s_axi_arid(sc_arid), .s_axi_araddr({sc_araddr[31:4],4'b0000}), .s_axi_arlen(sc_arlen)
        ,.s_axi_arsize(3'b100), .s_axi_arburst(sc_arburst), .s_axi_arlock(1'b0)
        ,.s_axi_arcache(4'b0011), .s_axi_arprot(3'b010), .s_axi_arregion(4'b0), .s_axi_arqos(4'b0)
        ,.s_axi_arvalid(sc_arvalid), .s_axi_arready(sc_arready)
        ,.s_axi_rid(sc_rid), .s_axi_rdata(sc_rdata), .s_axi_rresp(sc_rresp)
        ,.s_axi_rlast(sc_rlast), .s_axi_rvalid(sc_rvalid), .s_axi_rready(sc_rready)
        ,.m_axi_aclk(clk_soc), .m_axi_aresetn(soc_rstn)
        ,.m_axi_awid(hp_awid), .m_axi_awaddr(hp_awaddr), .m_axi_awlen(hp_awlen)
        ,.m_axi_awsize(hp_awsize), .m_axi_awburst(hp_awburst), .m_axi_awlock(hp_awlock)
        ,.m_axi_awcache(hp_awcache), .m_axi_awprot(hp_awprot), .m_axi_awregion(), .m_axi_awqos(hp_awqos)
        ,.m_axi_awvalid(hp_awvalid), .m_axi_awready(hp_awready)
        ,.m_axi_wdata(hp_wdata), .m_axi_wstrb(hp_wstrb), .m_axi_wlast(hp_wlast)
        ,.m_axi_wvalid(hp_wvalid), .m_axi_wready(hp_wready)
        ,.m_axi_bid(4'b0), .m_axi_bresp(hp_bresp), .m_axi_bvalid(hp_bvalid), .m_axi_bready(hp_bready)
        ,.m_axi_arid(hp_arid), .m_axi_araddr(hp_araddr), .m_axi_arlen(hp_arlen)
        ,.m_axi_arsize(hp_arsize), .m_axi_arburst(hp_arburst), .m_axi_arlock(hp_arlock)
        ,.m_axi_arcache(hp_arcache), .m_axi_arprot(hp_arprot), .m_axi_arregion(), .m_axi_arqos(hp_arqos)
        ,.m_axi_arvalid(hp_arvalid), .m_axi_arready(hp_arready)
        ,.m_axi_rid(4'b0), .m_axi_rdata(hp_rdata), .m_axi_rresp(hp_rresp)
        ,.m_axi_rlast(hp_rlast), .m_axi_rvalid(hp_rvalid), .m_axi_rready(hp_rready)
    );
end else begin : g_hp256
    wire        hx_awvalid, hx_awready, hx_wvalid, hx_wready, hx_wlast;
    wire        hx_bvalid, hx_bready, hx_arvalid, hx_arready, hx_rvalid, hx_rready, hx_rlast;
    wire [31:0] hx_awaddr, hx_araddr;
    wire [ 3:0] hx_awid, hx_arid, hx_bid, hx_rid;
    wire [ 7:0] hx_awlen, hx_arlen;
    wire [ 2:0] hx_awsize, hx_arsize;
    wire [ 1:0] hx_awburst, hx_arburst, hx_bresp, hx_rresp;
    wire [ 0:0] hx_awlock, hx_arlock;
    wire [ 3:0] hx_awcache, hx_arcache, hx_awqos, hx_arqos, hx_awregion, hx_arregion;
    wire [ 2:0] hx_awprot, hx_arprot;
    wire [255:0] hx_wdata, hx_rdata;
    wire [ 31:0] hx_wstrb;

    axi_cdc256 u_cdc256_hp (
         .s_axi_aclk(clk_soc), .s_axi_aresetn(soc_rstn)
        ,.s_axi_awid(sc_awid), .s_axi_awaddr({sc_awaddr[31:4],4'b0000}), .s_axi_awlen(sc_awlen)
        ,.s_axi_awsize(3'b101), .s_axi_awburst(sc_awburst), .s_axi_awlock(1'b0)
        ,.s_axi_awcache(4'b0011), .s_axi_awprot(3'b010), .s_axi_awregion(4'b0), .s_axi_awqos(4'b0)
        ,.s_axi_awvalid(sc_awvalid), .s_axi_awready(sc_awready)
        ,.s_axi_wdata(sc_wdata), .s_axi_wstrb(sc_wstrb), .s_axi_wlast(sc_wlast)
        ,.s_axi_wvalid(sc_wvalid), .s_axi_wready(sc_wready)
        ,.s_axi_bid(sc_bid), .s_axi_bresp(sc_bresp), .s_axi_bvalid(sc_bvalid), .s_axi_bready(sc_bready)
        ,.s_axi_arid(sc_arid), .s_axi_araddr({sc_araddr[31:4],4'b0000}), .s_axi_arlen(sc_arlen)
        ,.s_axi_arsize(3'b101), .s_axi_arburst(sc_arburst), .s_axi_arlock(1'b0)
        ,.s_axi_arcache(4'b0011), .s_axi_arprot(3'b010), .s_axi_arregion(4'b0), .s_axi_arqos(4'b0)
        ,.s_axi_arvalid(sc_arvalid), .s_axi_arready(sc_arready)
        ,.s_axi_rid(sc_rid), .s_axi_rdata(sc_rdata), .s_axi_rresp(sc_rresp)
        ,.s_axi_rlast(sc_rlast), .s_axi_rvalid(sc_rvalid), .s_axi_rready(sc_rready)
        ,.m_axi_aclk(clk_hp), .m_axi_aresetn(hp_aresetn)
        ,.m_axi_awid(hx_awid), .m_axi_awaddr(hx_awaddr), .m_axi_awlen(hx_awlen)
        ,.m_axi_awsize(hx_awsize), .m_axi_awburst(hx_awburst), .m_axi_awlock(hx_awlock)
        ,.m_axi_awcache(hx_awcache), .m_axi_awprot(hx_awprot), .m_axi_awregion(hx_awregion), .m_axi_awqos(hx_awqos)
        ,.m_axi_awvalid(hx_awvalid), .m_axi_awready(hx_awready)
        ,.m_axi_wdata(hx_wdata), .m_axi_wstrb(hx_wstrb), .m_axi_wlast(hx_wlast)
        ,.m_axi_wvalid(hx_wvalid), .m_axi_wready(hx_wready)
        ,.m_axi_bid(hx_bid), .m_axi_bresp(hx_bresp), .m_axi_bvalid(hx_bvalid), .m_axi_bready(hx_bready)
        ,.m_axi_arid(hx_arid), .m_axi_araddr(hx_araddr), .m_axi_arlen(hx_arlen)
        ,.m_axi_arsize(hx_arsize), .m_axi_arburst(hx_arburst), .m_axi_arlock(hx_arlock)
        ,.m_axi_arcache(hx_arcache), .m_axi_arprot(hx_arprot), .m_axi_arregion(hx_arregion), .m_axi_arqos(hx_arqos)
        ,.m_axi_arvalid(hx_arvalid), .m_axi_arready(hx_arready)
        ,.m_axi_rid(hx_rid), .m_axi_rdata(hx_rdata), .m_axi_rresp(hx_rresp)
        ,.m_axi_rlast(hx_rlast), .m_axi_rvalid(hx_rvalid), .m_axi_rready(hx_rready)
    );

    axi_dwconv u_dwidth_conv_hp (
         .s_axi_aclk(clk_hp), .s_axi_aresetn(hp_aresetn)
        ,.s_axi_awid(hx_awid), .s_axi_awaddr(hx_awaddr), .s_axi_awlen(hx_awlen)
        ,.s_axi_awsize(hx_awsize), .s_axi_awburst(hx_awburst), .s_axi_awlock(hx_awlock)
        ,.s_axi_awcache(hx_awcache), .s_axi_awprot(hx_awprot), .s_axi_awregion(hx_awregion), .s_axi_awqos(hx_awqos)
        ,.s_axi_awvalid(hx_awvalid), .s_axi_awready(hx_awready)
        ,.s_axi_wdata(hx_wdata), .s_axi_wstrb(hx_wstrb), .s_axi_wlast(hx_wlast)
        ,.s_axi_wvalid(hx_wvalid), .s_axi_wready(hx_wready)
        ,.s_axi_bid(hx_bid), .s_axi_bresp(hx_bresp), .s_axi_bvalid(hx_bvalid), .s_axi_bready(hx_bready)
        ,.s_axi_arid(hx_arid), .s_axi_araddr(hx_araddr), .s_axi_arlen(hx_arlen)
        ,.s_axi_arsize(hx_arsize), .s_axi_arburst(hx_arburst), .s_axi_arlock(hx_arlock)
        ,.s_axi_arcache(hx_arcache), .s_axi_arprot(hx_arprot), .s_axi_arregion(hx_arregion), .s_axi_arqos(hx_arqos)
        ,.s_axi_arvalid(hx_arvalid), .s_axi_arready(hx_arready)
        ,.s_axi_rid(hx_rid), .s_axi_rdata(hx_rdata), .s_axi_rresp(hx_rresp)
        ,.s_axi_rlast(hx_rlast), .s_axi_rvalid(hx_rvalid), .s_axi_rready(hx_rready)
        ,.m_axi_awaddr(hp_awaddr), .m_axi_awlen(hp_awlen), .m_axi_awsize(hp_awsize)
        ,.m_axi_awburst(hp_awburst), .m_axi_awlock(hp_awlock), .m_axi_awcache(hp_awcache)
        ,.m_axi_awprot(hp_awprot), .m_axi_awregion(), .m_axi_awqos(hp_awqos)
        ,.m_axi_awvalid(hp_awvalid), .m_axi_awready(hp_awready)
        ,.m_axi_wdata(hp_wdata), .m_axi_wstrb(hp_wstrb), .m_axi_wlast(hp_wlast)
        ,.m_axi_wvalid(hp_wvalid), .m_axi_wready(hp_wready)
        ,.m_axi_bresp(hp_bresp), .m_axi_bvalid(hp_bvalid), .m_axi_bready(hp_bready)
        ,.m_axi_araddr(hp_araddr), .m_axi_arlen(hp_arlen), .m_axi_arsize(hp_arsize)
        ,.m_axi_arburst(hp_arburst), .m_axi_arlock(hp_arlock), .m_axi_arcache(hp_arcache)
        ,.m_axi_arprot(hp_arprot), .m_axi_arregion(), .m_axi_arqos(hp_arqos)
        ,.m_axi_arvalid(hp_arvalid), .m_axi_arready(hp_arready)
        ,.m_axi_rdata(hp_rdata), .m_axi_rresp(hp_rresp), .m_axi_rlast(hp_rlast)
        ,.m_axi_rvalid(hp_rvalid), .m_axi_rready(hp_rready)
    );
    assign hp_awid = 4'b0;   // 降位器 M 侧没有 ID 口;响应恒按序
    assign hp_arid = 4'b0;
end
endgenerate

//------------- MX 算子的 512 位读 → 两条 256 位链 → HP2 / HP3(ACC_MX_RD512)-------------
`ifdef ACC_RD512
`ifndef TS_WIDE
    ACC_RD512_needs_TS_WIDE u_mx512_width_check ();   // 故意不存在的模块:只接了 256 位这一档
`endif
axi_rd_2path u_mx_2path (
     .clk_i(clk_soc), .rst_i(rst_soc)
    ,.s_arid_i(mx_arid), .s_araddr_i(mx_araddr), .s_arlen_i(mx_arlen), .s_arvalid_i(mx_arvalid), .s_arready_o(mx_arready)
    ,.s_rid_o(), .s_rdata_o(mx_rdata), .s_rresp_o(mx_rresp), .s_rlast_o(mx_rlast), .s_rvalid_o(mx_rvalid), .s_rready_i(mx_rready)
    ,.m0_araddr_o(x0_araddr), .m0_arlen_o(x0_arlen), .m0_arvalid_o(x0_arvalid), .m0_arready_i(x0_arready)
    ,.m0_rdata_i(x0_rdata), .m0_rresp_i(x0_rresp), .m0_rvalid_i(x0_rvalid), .m0_rready_o(x0_rready)
    ,.m1_araddr_o(x1_araddr), .m1_arlen_o(x1_arlen), .m1_arvalid_o(x1_arvalid), .m1_arready_i(x1_arready)
    ,.m1_rdata_i(x1_rdata), .m1_rresp_i(x1_rresp), .m1_rvalid_i(x1_rvalid), .m1_rready_o(x1_rready)
);

// ---- 第 0 条路 → HP2 ----
wire        x0_arvalid, x0_arready, x0_rvalid, x0_rready, x0_rlast;
wire [31:0] x0_araddr;
wire [ 7:0] x0_arlen;
wire [255:0] x0_rdata;
wire [  1:0] x0_rresp;   // 这条链的读响应码,拆路模块并进上游的 RRESP
wire [31:0] x0_phys = {1'b0, ~x0_araddr[30], x0_araddr[29:0]};   // = axi_router_psonly 的 ps_phys
wire        y0_arvalid, y0_arready, y0_rvalid, y0_rready, y0_rlast;
wire [31:0] y0_araddr;
wire [ 3:0] y0_arid, y0_rid, y0_arcache, y0_arqos, y0_arregion;
wire [ 7:0] y0_arlen;
wire [ 2:0] y0_arsize, y0_arprot;
wire [ 1:0] y0_arburst, y0_rresp;
wire [ 0:0] y0_arlock;
wire [255:0] y0_rdata;
wire        h2_arvalid, h2_arready, h2_rvalid, h2_rready, h2_rlast;
wire [31:0] h2_araddr;
wire [ 7:0] h2_arlen;
wire [ 2:0] h2_arsize, h2_arprot;
wire [ 1:0] h2_arburst, h2_rresp;
wire [ 0:0] h2_arlock;
wire [ 3:0] h2_arcache, h2_arqos;
wire [127:0] h2_rdata;
axi_cdc256 u_cdc256_mx0 (
     .s_axi_aclk(clk_soc), .s_axi_aresetn(soc_rstn)
    ,.s_axi_awid(4'b0), .s_axi_awaddr(32'b0), .s_axi_awlen(8'b0)
    ,.s_axi_awsize(3'b101), .s_axi_awburst(2'b01), .s_axi_awlock(1'b0)
    ,.s_axi_awcache(4'b0011), .s_axi_awprot(3'b010), .s_axi_awregion(4'b0), .s_axi_awqos(4'b0)
    ,.s_axi_awvalid(1'b0), .s_axi_awready()
    ,.s_axi_wdata(256'b0), .s_axi_wstrb(32'b0), .s_axi_wlast(1'b0)
    ,.s_axi_wvalid(1'b0), .s_axi_wready()
    ,.s_axi_bid(), .s_axi_bresp(), .s_axi_bvalid(), .s_axi_bready(1'b1)
    ,.s_axi_arid(4'b0), .s_axi_araddr({x0_phys[31:4],4'b0000}), .s_axi_arlen(x0_arlen)
    ,.s_axi_arsize(3'b101), .s_axi_arburst(2'b01), .s_axi_arlock(1'b0)
    ,.s_axi_arcache(4'b0011), .s_axi_arprot(3'b010), .s_axi_arregion(4'b0), .s_axi_arqos(4'b0)
    ,.s_axi_arvalid(x0_arvalid), .s_axi_arready(x0_arready)
    ,.s_axi_rid(), .s_axi_rdata(x0_rdata), .s_axi_rresp(x0_rresp)
    ,.s_axi_rlast(x0_rlast), .s_axi_rvalid(x0_rvalid), .s_axi_rready(x0_rready)
    ,.m_axi_aclk(clk_hp), .m_axi_aresetn(hp_aresetn)
    ,.m_axi_awid(), .m_axi_awaddr(), .m_axi_awlen()
    ,.m_axi_awsize(), .m_axi_awburst(), .m_axi_awlock()
    ,.m_axi_awcache(), .m_axi_awprot(), .m_axi_awregion(), .m_axi_awqos()
    ,.m_axi_awvalid(), .m_axi_awready(1'b0)
    ,.m_axi_wdata(), .m_axi_wstrb(), .m_axi_wlast()
    ,.m_axi_wvalid(), .m_axi_wready(1'b0)
    ,.m_axi_bid(4'b0), .m_axi_bresp(2'b0), .m_axi_bvalid(1'b0), .m_axi_bready()
    ,.m_axi_arid(y0_arid), .m_axi_araddr(y0_araddr), .m_axi_arlen(y0_arlen)
    ,.m_axi_arsize(y0_arsize), .m_axi_arburst(y0_arburst), .m_axi_arlock(y0_arlock)
    ,.m_axi_arcache(y0_arcache), .m_axi_arprot(y0_arprot), .m_axi_arregion(y0_arregion), .m_axi_arqos(y0_arqos)
    ,.m_axi_arvalid(y0_arvalid), .m_axi_arready(y0_arready)
    ,.m_axi_rid(y0_rid), .m_axi_rdata(y0_rdata), .m_axi_rresp(y0_rresp)
    ,.m_axi_rlast(y0_rlast), .m_axi_rvalid(y0_rvalid), .m_axi_rready(y0_rready)
);
axi_dwconv u_dwidth_conv_mx0 (
     .s_axi_aclk(clk_hp), .s_axi_aresetn(hp_aresetn)
    ,.s_axi_awid(4'b0), .s_axi_awaddr(32'b0), .s_axi_awlen(8'b0)
    ,.s_axi_awsize(3'b101), .s_axi_awburst(2'b01), .s_axi_awlock(1'b0)
    ,.s_axi_awcache(4'b0011), .s_axi_awprot(3'b010), .s_axi_awregion(4'b0), .s_axi_awqos(4'b0)
    ,.s_axi_awvalid(1'b0), .s_axi_awready()
    ,.s_axi_wdata(256'b0), .s_axi_wstrb(32'b0), .s_axi_wlast(1'b0)
    ,.s_axi_wvalid(1'b0), .s_axi_wready()
    ,.s_axi_bid(), .s_axi_bresp(), .s_axi_bvalid(), .s_axi_bready(1'b1)
    ,.s_axi_arid(y0_arid), .s_axi_araddr(y0_araddr), .s_axi_arlen(y0_arlen)
    ,.s_axi_arsize(y0_arsize), .s_axi_arburst(y0_arburst), .s_axi_arlock(y0_arlock)
    ,.s_axi_arcache(y0_arcache), .s_axi_arprot(y0_arprot), .s_axi_arregion(y0_arregion), .s_axi_arqos(y0_arqos)
    ,.s_axi_arvalid(y0_arvalid), .s_axi_arready(y0_arready)
    ,.s_axi_rid(y0_rid), .s_axi_rdata(y0_rdata), .s_axi_rresp(y0_rresp)
    ,.s_axi_rlast(y0_rlast), .s_axi_rvalid(y0_rvalid), .s_axi_rready(y0_rready)
    ,.m_axi_awaddr(), .m_axi_awlen(), .m_axi_awsize()
    ,.m_axi_awburst(), .m_axi_awlock(), .m_axi_awcache()
    ,.m_axi_awprot(), .m_axi_awregion(), .m_axi_awqos()
    ,.m_axi_awvalid(), .m_axi_awready(1'b0)
    ,.m_axi_wdata(), .m_axi_wstrb(), .m_axi_wlast()
    ,.m_axi_wvalid(), .m_axi_wready(1'b0)
    ,.m_axi_bresp(2'b0), .m_axi_bvalid(1'b0), .m_axi_bready()
    ,.m_axi_araddr(h2_araddr), .m_axi_arlen(h2_arlen), .m_axi_arsize(h2_arsize)
    ,.m_axi_arburst(h2_arburst), .m_axi_arlock(h2_arlock), .m_axi_arcache(h2_arcache)
    ,.m_axi_arprot(h2_arprot), .m_axi_arregion(), .m_axi_arqos(h2_arqos)
    ,.m_axi_arvalid(h2_arvalid), .m_axi_arready(h2_arready)
    ,.m_axi_rdata(h2_rdata), .m_axi_rresp(h2_rresp), .m_axi_rlast(h2_rlast)
    ,.m_axi_rvalid(h2_rvalid), .m_axi_rready(h2_rready)
);

// ---- 第 1 条路 → HP3 ----
wire        x1_arvalid, x1_arready, x1_rvalid, x1_rready, x1_rlast;
wire [31:0] x1_araddr;
wire [ 7:0] x1_arlen;
wire [255:0] x1_rdata;
wire [  1:0] x1_rresp;   // 这条链的读响应码,拆路模块并进上游的 RRESP
wire [31:0] x1_phys = {1'b0, ~x1_araddr[30], x1_araddr[29:0]};   // = axi_router_psonly 的 ps_phys
wire        y1_arvalid, y1_arready, y1_rvalid, y1_rready, y1_rlast;
wire [31:0] y1_araddr;
wire [ 3:0] y1_arid, y1_rid, y1_arcache, y1_arqos, y1_arregion;
wire [ 7:0] y1_arlen;
wire [ 2:0] y1_arsize, y1_arprot;
wire [ 1:0] y1_arburst, y1_rresp;
wire [ 0:0] y1_arlock;
wire [255:0] y1_rdata;
wire        h3_arvalid, h3_arready, h3_rvalid, h3_rready, h3_rlast;
wire [31:0] h3_araddr;
wire [ 7:0] h3_arlen;
wire [ 2:0] h3_arsize, h3_arprot;
wire [ 1:0] h3_arburst, h3_rresp;
wire [ 0:0] h3_arlock;
wire [ 3:0] h3_arcache, h3_arqos;
wire [127:0] h3_rdata;
axi_cdc256 u_cdc256_mx1 (
     .s_axi_aclk(clk_soc), .s_axi_aresetn(soc_rstn)
    ,.s_axi_awid(4'b0), .s_axi_awaddr(32'b0), .s_axi_awlen(8'b0)
    ,.s_axi_awsize(3'b101), .s_axi_awburst(2'b01), .s_axi_awlock(1'b0)
    ,.s_axi_awcache(4'b0011), .s_axi_awprot(3'b010), .s_axi_awregion(4'b0), .s_axi_awqos(4'b0)
    ,.s_axi_awvalid(1'b0), .s_axi_awready()
    ,.s_axi_wdata(256'b0), .s_axi_wstrb(32'b0), .s_axi_wlast(1'b0)
    ,.s_axi_wvalid(1'b0), .s_axi_wready()
    ,.s_axi_bid(), .s_axi_bresp(), .s_axi_bvalid(), .s_axi_bready(1'b1)
    ,.s_axi_arid(4'b0), .s_axi_araddr({x1_phys[31:4],4'b0000}), .s_axi_arlen(x1_arlen)
    ,.s_axi_arsize(3'b101), .s_axi_arburst(2'b01), .s_axi_arlock(1'b0)
    ,.s_axi_arcache(4'b0011), .s_axi_arprot(3'b010), .s_axi_arregion(4'b0), .s_axi_arqos(4'b0)
    ,.s_axi_arvalid(x1_arvalid), .s_axi_arready(x1_arready)
    ,.s_axi_rid(), .s_axi_rdata(x1_rdata), .s_axi_rresp(x1_rresp)
    ,.s_axi_rlast(x1_rlast), .s_axi_rvalid(x1_rvalid), .s_axi_rready(x1_rready)
    ,.m_axi_aclk(clk_hp), .m_axi_aresetn(hp_aresetn)
    ,.m_axi_awid(), .m_axi_awaddr(), .m_axi_awlen()
    ,.m_axi_awsize(), .m_axi_awburst(), .m_axi_awlock()
    ,.m_axi_awcache(), .m_axi_awprot(), .m_axi_awregion(), .m_axi_awqos()
    ,.m_axi_awvalid(), .m_axi_awready(1'b0)
    ,.m_axi_wdata(), .m_axi_wstrb(), .m_axi_wlast()
    ,.m_axi_wvalid(), .m_axi_wready(1'b0)
    ,.m_axi_bid(4'b0), .m_axi_bresp(2'b0), .m_axi_bvalid(1'b0), .m_axi_bready()
    ,.m_axi_arid(y1_arid), .m_axi_araddr(y1_araddr), .m_axi_arlen(y1_arlen)
    ,.m_axi_arsize(y1_arsize), .m_axi_arburst(y1_arburst), .m_axi_arlock(y1_arlock)
    ,.m_axi_arcache(y1_arcache), .m_axi_arprot(y1_arprot), .m_axi_arregion(y1_arregion), .m_axi_arqos(y1_arqos)
    ,.m_axi_arvalid(y1_arvalid), .m_axi_arready(y1_arready)
    ,.m_axi_rid(y1_rid), .m_axi_rdata(y1_rdata), .m_axi_rresp(y1_rresp)
    ,.m_axi_rlast(y1_rlast), .m_axi_rvalid(y1_rvalid), .m_axi_rready(y1_rready)
);
axi_dwconv u_dwidth_conv_mx1 (
     .s_axi_aclk(clk_hp), .s_axi_aresetn(hp_aresetn)
    ,.s_axi_awid(4'b0), .s_axi_awaddr(32'b0), .s_axi_awlen(8'b0)
    ,.s_axi_awsize(3'b101), .s_axi_awburst(2'b01), .s_axi_awlock(1'b0)
    ,.s_axi_awcache(4'b0011), .s_axi_awprot(3'b010), .s_axi_awregion(4'b0), .s_axi_awqos(4'b0)
    ,.s_axi_awvalid(1'b0), .s_axi_awready()
    ,.s_axi_wdata(256'b0), .s_axi_wstrb(32'b0), .s_axi_wlast(1'b0)
    ,.s_axi_wvalid(1'b0), .s_axi_wready()
    ,.s_axi_bid(), .s_axi_bresp(), .s_axi_bvalid(), .s_axi_bready(1'b1)
    ,.s_axi_arid(y1_arid), .s_axi_araddr(y1_araddr), .s_axi_arlen(y1_arlen)
    ,.s_axi_arsize(y1_arsize), .s_axi_arburst(y1_arburst), .s_axi_arlock(y1_arlock)
    ,.s_axi_arcache(y1_arcache), .s_axi_arprot(y1_arprot), .s_axi_arregion(y1_arregion), .s_axi_arqos(y1_arqos)
    ,.s_axi_arvalid(y1_arvalid), .s_axi_arready(y1_arready)
    ,.s_axi_rid(y1_rid), .s_axi_rdata(y1_rdata), .s_axi_rresp(y1_rresp)
    ,.s_axi_rlast(y1_rlast), .s_axi_rvalid(y1_rvalid), .s_axi_rready(y1_rready)
    ,.m_axi_awaddr(), .m_axi_awlen(), .m_axi_awsize()
    ,.m_axi_awburst(), .m_axi_awlock(), .m_axi_awcache()
    ,.m_axi_awprot(), .m_axi_awregion(), .m_axi_awqos()
    ,.m_axi_awvalid(), .m_axi_awready(1'b0)
    ,.m_axi_wdata(), .m_axi_wstrb(), .m_axi_wlast()
    ,.m_axi_wvalid(), .m_axi_wready(1'b0)
    ,.m_axi_bresp(2'b0), .m_axi_bvalid(1'b0), .m_axi_bready()
    ,.m_axi_araddr(h3_araddr), .m_axi_arlen(h3_arlen), .m_axi_arsize(h3_arsize)
    ,.m_axi_arburst(h3_arburst), .m_axi_arlock(h3_arlock), .m_axi_arcache(h3_arcache)
    ,.m_axi_arprot(h3_arprot), .m_axi_arregion(), .m_axi_arqos(h3_arqos)
    ,.m_axi_arvalid(h3_arvalid), .m_axi_arready(h3_arready)
    ,.m_axi_rdata(h3_rdata), .m_axi_rresp(h3_rresp), .m_axi_rlast(h3_rlast)
    ,.m_axi_rvalid(h3_rvalid), .m_axi_rready(h3_rready)
);
`endif

//------------- 权重读 → HP3(ACC_WT_HP3;只读,256 位 @ clk_soc → 300 MHz → 128 位)-------------
`ifdef ACC_WT_HP3
`ifndef TS_WIDE
    ACC_WT_HP3_needs_TS_WIDE u_hp3_width_check ();   // 故意不存在的模块:只接了 256 位这一档
`endif
wire        g3_arvalid, g3_arready, g3_rvalid, g3_rready, g3_rlast;
wire [31:0] g3_araddr;
wire [ 7:0] g3_arlen;
wire [ 2:0] g3_arsize, g3_arprot;
wire [ 1:0] g3_arburst, g3_rresp;
wire [ 0:0] g3_arlock;
wire [ 3:0] g3_arcache, g3_arqos;
wire [127:0] g3_rdata;
wire [31:0] mw_phys = {1'b0, ~mw_araddr[30], mw_araddr[29:0]};   // = axi_router_psonly 的 ps_phys
wire        w3_arvalid, w3_arready, w3_rvalid, w3_rready, w3_rlast;
wire [31:0] w3_araddr;
wire [ 3:0] w3_arid, w3_rid, w3_arcache, w3_arqos, w3_arregion;
wire [ 7:0] w3_arlen;
wire [ 2:0] w3_arsize, w3_arprot;
wire [ 1:0] w3_arburst, w3_rresp;
wire [ 0:0] w3_arlock;
wire [255:0] w3_rdata;

axi_cdc256 u_cdc256_hp3 (
     .s_axi_aclk(clk_soc), .s_axi_aresetn(soc_rstn)
    ,.s_axi_awid(4'b0), .s_axi_awaddr(32'b0), .s_axi_awlen(8'b0)
    ,.s_axi_awsize(3'b101), .s_axi_awburst(2'b01), .s_axi_awlock(1'b0)
    ,.s_axi_awcache(4'b0011), .s_axi_awprot(3'b010), .s_axi_awregion(4'b0), .s_axi_awqos(4'b0)
    ,.s_axi_awvalid(1'b0), .s_axi_awready()
    ,.s_axi_wdata(256'b0), .s_axi_wstrb(32'b0), .s_axi_wlast(1'b0)
    ,.s_axi_wvalid(1'b0), .s_axi_wready()
    ,.s_axi_bid(), .s_axi_bresp(), .s_axi_bvalid(), .s_axi_bready(1'b1)
    ,.s_axi_arid(mw_arid), .s_axi_araddr({mw_phys[31:4],4'b0000}), .s_axi_arlen(mw_arlen)
    ,.s_axi_arsize(3'b101), .s_axi_arburst(mw_arburst), .s_axi_arlock(1'b0)
    ,.s_axi_arcache(4'b0011), .s_axi_arprot(3'b010), .s_axi_arregion(4'b0), .s_axi_arqos(4'b0)
    ,.s_axi_arvalid(mw_arvalid), .s_axi_arready(mw_arready)
    ,.s_axi_rid(mw_rid), .s_axi_rdata(mw_rdata), .s_axi_rresp(mw_rresp)
    ,.s_axi_rlast(mw_rlast), .s_axi_rvalid(mw_rvalid), .s_axi_rready(mw_rready)
    ,.m_axi_aclk(clk_hp), .m_axi_aresetn(hp_aresetn)
    ,.m_axi_awid(), .m_axi_awaddr(), .m_axi_awlen()
    ,.m_axi_awsize(), .m_axi_awburst(), .m_axi_awlock()
    ,.m_axi_awcache(), .m_axi_awprot(), .m_axi_awregion(), .m_axi_awqos()
    ,.m_axi_awvalid(), .m_axi_awready(1'b0)
    ,.m_axi_wdata(), .m_axi_wstrb(), .m_axi_wlast()
    ,.m_axi_wvalid(), .m_axi_wready(1'b0)
    ,.m_axi_bid(4'b0), .m_axi_bresp(2'b0), .m_axi_bvalid(1'b0), .m_axi_bready()
    ,.m_axi_arid(w3_arid), .m_axi_araddr(w3_araddr), .m_axi_arlen(w3_arlen)
    ,.m_axi_arsize(w3_arsize), .m_axi_arburst(w3_arburst), .m_axi_arlock(w3_arlock)
    ,.m_axi_arcache(w3_arcache), .m_axi_arprot(w3_arprot), .m_axi_arregion(w3_arregion), .m_axi_arqos(w3_arqos)
    ,.m_axi_arvalid(w3_arvalid), .m_axi_arready(w3_arready)
    ,.m_axi_rid(w3_rid), .m_axi_rdata(w3_rdata), .m_axi_rresp(w3_rresp)
    ,.m_axi_rlast(w3_rlast), .m_axi_rvalid(w3_rvalid), .m_axi_rready(w3_rready)
);

axi_dwconv u_dwidth_conv_hp3 (
     .s_axi_aclk(clk_hp), .s_axi_aresetn(hp_aresetn)
    ,.s_axi_awid(4'b0), .s_axi_awaddr(32'b0), .s_axi_awlen(8'b0)
    ,.s_axi_awsize(3'b101), .s_axi_awburst(2'b01), .s_axi_awlock(1'b0)
    ,.s_axi_awcache(4'b0011), .s_axi_awprot(3'b010), .s_axi_awregion(4'b0), .s_axi_awqos(4'b0)
    ,.s_axi_awvalid(1'b0), .s_axi_awready()
    ,.s_axi_wdata(256'b0), .s_axi_wstrb(32'b0), .s_axi_wlast(1'b0)
    ,.s_axi_wvalid(1'b0), .s_axi_wready()
    ,.s_axi_bid(), .s_axi_bresp(), .s_axi_bvalid(), .s_axi_bready(1'b1)
    ,.s_axi_arid(w3_arid), .s_axi_araddr(w3_araddr), .s_axi_arlen(w3_arlen)
    ,.s_axi_arsize(w3_arsize), .s_axi_arburst(w3_arburst), .s_axi_arlock(w3_arlock)
    ,.s_axi_arcache(w3_arcache), .s_axi_arprot(w3_arprot), .s_axi_arregion(w3_arregion), .s_axi_arqos(w3_arqos)
    ,.s_axi_arvalid(w3_arvalid), .s_axi_arready(w3_arready)
    ,.s_axi_rid(w3_rid), .s_axi_rdata(w3_rdata), .s_axi_rresp(w3_rresp)
    ,.s_axi_rlast(w3_rlast), .s_axi_rvalid(w3_rvalid), .s_axi_rready(w3_rready)
    ,.m_axi_awaddr(), .m_axi_awlen(), .m_axi_awsize()
    ,.m_axi_awburst(), .m_axi_awlock(), .m_axi_awcache()
    ,.m_axi_awprot(), .m_axi_awregion(), .m_axi_awqos()
    ,.m_axi_awvalid(), .m_axi_awready(1'b0)
    ,.m_axi_wdata(), .m_axi_wstrb(), .m_axi_wlast()
    ,.m_axi_wvalid(), .m_axi_wready(1'b0)
    ,.m_axi_bresp(2'b0), .m_axi_bvalid(1'b0), .m_axi_bready()
    ,.m_axi_araddr(g3_araddr), .m_axi_arlen(g3_arlen), .m_axi_arsize(g3_arsize)
    ,.m_axi_arburst(g3_arburst), .m_axi_arlock(g3_arlock), .m_axi_arcache(g3_arcache)
    ,.m_axi_arprot(g3_arprot), .m_axi_arregion(), .m_axi_arqos(g3_arqos)
    ,.m_axi_arvalid(g3_arvalid), .m_axi_arready(g3_arready)
    ,.m_axi_rdata(g3_rdata), .m_axi_rresp(g3_rresp), .m_axi_rlast(g3_rlast)
    ,.m_axi_rvalid(g3_rvalid), .m_axi_rready(g3_rready)
);
`endif

`ifdef ACC_WT_HP3
`ifdef ACC_RD512
    ACC_WT_HP3_and_ACC_RD512_both_use_HP3 u_hp3_excl ();   // 故意不存在的模块:两个研究宏都接 HP3,只能开一个
`endif
`endif

//------------- PS(block design ps_sys,只开 S_AXI_HP0,128 位)-------------
wire ps_pl_clk0, ps_pl_resetn0;
ps_sys_wrapper u_ps (
     .saxihp0_fpd_aclk_0     (DW == 256 ? clk_hp : clk_soc)   // DW 是常量,编译期折成一路时钟
    ,.pl_clk0_0              (ps_pl_clk0)                     // 本设计不用
    ,.pl_resetn0_0           (ps_pl_resetn0)                  // 只接到 LED 上看
    ,.S_AXI_HP0_FPD_0_awid    ({2'b00, hp_awid})
    ,.S_AXI_HP0_FPD_0_awaddr  ({18'b0, hp_awaddr[30:0]})      // PS 物理地址 0..0x7FFF_FFFF(PS-DDR 低 2 GiB)
    ,.S_AXI_HP0_FPD_0_awlen   (hp_awlen)
    ,.S_AXI_HP0_FPD_0_awsize  (hp_awsize)
    ,.S_AXI_HP0_FPD_0_awburst (hp_awburst)
    ,.S_AXI_HP0_FPD_0_awlock  (hp_awlock)
    ,.S_AXI_HP0_FPD_0_awcache (hp_awcache)
    ,.S_AXI_HP0_FPD_0_awprot  (hp_awprot)
    ,.S_AXI_HP0_FPD_0_awqos   (hp_awqos)
    ,.S_AXI_HP0_FPD_0_awuser  (1'b0)
    ,.S_AXI_HP0_FPD_0_awvalid (hp_awvalid)
    ,.S_AXI_HP0_FPD_0_awready (hp_awready)
    ,.S_AXI_HP0_FPD_0_wdata   (hp_wdata)
    ,.S_AXI_HP0_FPD_0_wstrb   (hp_wstrb)
    ,.S_AXI_HP0_FPD_0_wlast   (hp_wlast)
    ,.S_AXI_HP0_FPD_0_wvalid  (hp_wvalid)
    ,.S_AXI_HP0_FPD_0_wready  (hp_wready)
    ,.S_AXI_HP0_FPD_0_bid     ()
    ,.S_AXI_HP0_FPD_0_bresp   (hp_bresp)
    ,.S_AXI_HP0_FPD_0_bvalid  (hp_bvalid)
    ,.S_AXI_HP0_FPD_0_bready  (hp_bready)
    ,.S_AXI_HP0_FPD_0_arid    ({2'b00, hp_arid})
    ,.S_AXI_HP0_FPD_0_araddr  ({18'b0, hp_araddr[30:0]})
    ,.S_AXI_HP0_FPD_0_arlen   (hp_arlen)
    ,.S_AXI_HP0_FPD_0_arsize  (hp_arsize)
    ,.S_AXI_HP0_FPD_0_arburst (hp_arburst)
    ,.S_AXI_HP0_FPD_0_arlock  (hp_arlock)
    ,.S_AXI_HP0_FPD_0_arcache (hp_arcache)
    ,.S_AXI_HP0_FPD_0_arprot  (hp_arprot)
    ,.S_AXI_HP0_FPD_0_arqos   (hp_arqos)
    ,.S_AXI_HP0_FPD_0_aruser  (1'b0)
    ,.S_AXI_HP0_FPD_0_arvalid (hp_arvalid)
    ,.S_AXI_HP0_FPD_0_arready (hp_arready)
    ,.S_AXI_HP0_FPD_0_rid     ()
    ,.S_AXI_HP0_FPD_0_rdata   (hp_rdata)
    ,.S_AXI_HP0_FPD_0_rresp   (hp_rresp)
    ,.S_AXI_HP0_FPD_0_rlast   (hp_rlast)
    ,.S_AXI_HP0_FPD_0_rvalid  (hp_rvalid)
    ,.S_AXI_HP0_FPD_0_rready  (hp_rready)
`ifdef ACC_RD512
    ,.saxihp2_fpd_aclk_0      (clk_hp)
    ,.S_AXI_HP2_FPD_0_awid    (6'b0)                           // 只读:写通道接死
    ,.S_AXI_HP2_FPD_0_awaddr  (49'b0)
    ,.S_AXI_HP2_FPD_0_awlen   (8'b0)
    ,.S_AXI_HP2_FPD_0_awsize  (3'b100)
    ,.S_AXI_HP2_FPD_0_awburst (2'b01)
    ,.S_AXI_HP2_FPD_0_awlock  (1'b0)
    ,.S_AXI_HP2_FPD_0_awcache (4'b0011)
    ,.S_AXI_HP2_FPD_0_awprot  (3'b010)
    ,.S_AXI_HP2_FPD_0_awqos   (4'b0)
    ,.S_AXI_HP2_FPD_0_awuser  (1'b0)
    ,.S_AXI_HP2_FPD_0_awvalid (1'b0)
    ,.S_AXI_HP2_FPD_0_awready ()
    ,.S_AXI_HP2_FPD_0_wdata   (128'b0)
    ,.S_AXI_HP2_FPD_0_wstrb   (16'b0)
    ,.S_AXI_HP2_FPD_0_wlast   (1'b0)
    ,.S_AXI_HP2_FPD_0_wvalid  (1'b0)
    ,.S_AXI_HP2_FPD_0_wready  ()
    ,.S_AXI_HP2_FPD_0_bid     ()
    ,.S_AXI_HP2_FPD_0_bresp   ()
    ,.S_AXI_HP2_FPD_0_bvalid  ()
    ,.S_AXI_HP2_FPD_0_bready  (1'b1)
    ,.S_AXI_HP2_FPD_0_arid    (6'b0)
    ,.S_AXI_HP2_FPD_0_araddr  ({18'b0, h2_araddr[30:0]})        // PS 物理地址,和 HP0 同一片 PS-DDR
    ,.S_AXI_HP2_FPD_0_arlen   (h2_arlen)
    ,.S_AXI_HP2_FPD_0_arsize  (h2_arsize)
    ,.S_AXI_HP2_FPD_0_arburst (h2_arburst)
    ,.S_AXI_HP2_FPD_0_arlock  (h2_arlock)
    ,.S_AXI_HP2_FPD_0_arcache (h2_arcache)
    ,.S_AXI_HP2_FPD_0_arprot  (h2_arprot)
    ,.S_AXI_HP2_FPD_0_arqos   (h2_arqos)
    ,.S_AXI_HP2_FPD_0_aruser  (1'b0)
    ,.S_AXI_HP2_FPD_0_arvalid (h2_arvalid)
    ,.S_AXI_HP2_FPD_0_arready (h2_arready)
    ,.S_AXI_HP2_FPD_0_rid     ()
    ,.S_AXI_HP2_FPD_0_rdata   (h2_rdata)
    ,.S_AXI_HP2_FPD_0_rresp   (h2_rresp)
    ,.S_AXI_HP2_FPD_0_rlast   (h2_rlast)
    ,.S_AXI_HP2_FPD_0_rvalid  (h2_rvalid)
    ,.S_AXI_HP2_FPD_0_rready  (h2_rready)
    ,.saxihp3_fpd_aclk_0      (clk_hp)
    ,.S_AXI_HP3_FPD_0_awid    (6'b0)                           // 只读:写通道接死
    ,.S_AXI_HP3_FPD_0_awaddr  (49'b0)
    ,.S_AXI_HP3_FPD_0_awlen   (8'b0)
    ,.S_AXI_HP3_FPD_0_awsize  (3'b100)
    ,.S_AXI_HP3_FPD_0_awburst (2'b01)
    ,.S_AXI_HP3_FPD_0_awlock  (1'b0)
    ,.S_AXI_HP3_FPD_0_awcache (4'b0011)
    ,.S_AXI_HP3_FPD_0_awprot  (3'b010)
    ,.S_AXI_HP3_FPD_0_awqos   (4'b0)
    ,.S_AXI_HP3_FPD_0_awuser  (1'b0)
    ,.S_AXI_HP3_FPD_0_awvalid (1'b0)
    ,.S_AXI_HP3_FPD_0_awready ()
    ,.S_AXI_HP3_FPD_0_wdata   (128'b0)
    ,.S_AXI_HP3_FPD_0_wstrb   (16'b0)
    ,.S_AXI_HP3_FPD_0_wlast   (1'b0)
    ,.S_AXI_HP3_FPD_0_wvalid  (1'b0)
    ,.S_AXI_HP3_FPD_0_wready  ()
    ,.S_AXI_HP3_FPD_0_bid     ()
    ,.S_AXI_HP3_FPD_0_bresp   ()
    ,.S_AXI_HP3_FPD_0_bvalid  ()
    ,.S_AXI_HP3_FPD_0_bready  (1'b1)
    ,.S_AXI_HP3_FPD_0_arid    (6'b0)
    ,.S_AXI_HP3_FPD_0_araddr  ({18'b0, h3_araddr[30:0]})        // PS 物理地址,和 HP0 同一片 PS-DDR
    ,.S_AXI_HP3_FPD_0_arlen   (h3_arlen)
    ,.S_AXI_HP3_FPD_0_arsize  (h3_arsize)
    ,.S_AXI_HP3_FPD_0_arburst (h3_arburst)
    ,.S_AXI_HP3_FPD_0_arlock  (h3_arlock)
    ,.S_AXI_HP3_FPD_0_arcache (h3_arcache)
    ,.S_AXI_HP3_FPD_0_arprot  (h3_arprot)
    ,.S_AXI_HP3_FPD_0_arqos   (h3_arqos)
    ,.S_AXI_HP3_FPD_0_aruser  (1'b0)
    ,.S_AXI_HP3_FPD_0_arvalid (h3_arvalid)
    ,.S_AXI_HP3_FPD_0_arready (h3_arready)
    ,.S_AXI_HP3_FPD_0_rid     ()
    ,.S_AXI_HP3_FPD_0_rdata   (h3_rdata)
    ,.S_AXI_HP3_FPD_0_rresp   (h3_rresp)
    ,.S_AXI_HP3_FPD_0_rlast   (h3_rlast)
    ,.S_AXI_HP3_FPD_0_rvalid  (h3_rvalid)
    ,.S_AXI_HP3_FPD_0_rready  (h3_rready)
`endif
`ifdef ACC_WT_HP3
    ,.saxihp3_fpd_aclk_0      (clk_hp)
    ,.S_AXI_HP3_FPD_0_awid    (6'b0)                           // 只读:写通道接死
    ,.S_AXI_HP3_FPD_0_awaddr  (49'b0)
    ,.S_AXI_HP3_FPD_0_awlen   (8'b0)
    ,.S_AXI_HP3_FPD_0_awsize  (3'b100)
    ,.S_AXI_HP3_FPD_0_awburst (2'b01)
    ,.S_AXI_HP3_FPD_0_awlock  (1'b0)
    ,.S_AXI_HP3_FPD_0_awcache (4'b0011)
    ,.S_AXI_HP3_FPD_0_awprot  (3'b010)
    ,.S_AXI_HP3_FPD_0_awqos   (4'b0)
    ,.S_AXI_HP3_FPD_0_awuser  (1'b0)
    ,.S_AXI_HP3_FPD_0_awvalid (1'b0)
    ,.S_AXI_HP3_FPD_0_awready ()
    ,.S_AXI_HP3_FPD_0_wdata   (128'b0)
    ,.S_AXI_HP3_FPD_0_wstrb   (16'b0)
    ,.S_AXI_HP3_FPD_0_wlast   (1'b0)
    ,.S_AXI_HP3_FPD_0_wvalid  (1'b0)
    ,.S_AXI_HP3_FPD_0_wready  ()
    ,.S_AXI_HP3_FPD_0_bid     ()
    ,.S_AXI_HP3_FPD_0_bresp   ()
    ,.S_AXI_HP3_FPD_0_bvalid  ()
    ,.S_AXI_HP3_FPD_0_bready  (1'b1)
    ,.S_AXI_HP3_FPD_0_arid    (6'b0)
    ,.S_AXI_HP3_FPD_0_araddr  ({18'b0, g3_araddr[30:0]})        // PS 物理地址,和 HP0 同一片 PS-DDR
    ,.S_AXI_HP3_FPD_0_arlen   (g3_arlen)
    ,.S_AXI_HP3_FPD_0_arsize  (g3_arsize)
    ,.S_AXI_HP3_FPD_0_arburst (g3_arburst)
    ,.S_AXI_HP3_FPD_0_arlock  (g3_arlock)
    ,.S_AXI_HP3_FPD_0_arcache (g3_arcache)
    ,.S_AXI_HP3_FPD_0_arprot  (g3_arprot)
    ,.S_AXI_HP3_FPD_0_arqos   (g3_arqos)
    ,.S_AXI_HP3_FPD_0_aruser  (1'b0)
    ,.S_AXI_HP3_FPD_0_arvalid (g3_arvalid)
    ,.S_AXI_HP3_FPD_0_arready (g3_arready)
    ,.S_AXI_HP3_FPD_0_rid     ()
    ,.S_AXI_HP3_FPD_0_rdata   (g3_rdata)
    ,.S_AXI_HP3_FPD_0_rresp   (g3_rresp)
    ,.S_AXI_HP3_FPD_0_rlast   (g3_rlast)
    ,.S_AXI_HP3_FPD_0_rvalid  (g3_rvalid)
    ,.S_AXI_HP3_FPD_0_rready  (g3_rready)
`endif
);

assign uart_tx_out = soc_uart_tx;

//------------- LED -------------
reg [25:0] heartbeat_q = 26'd0;
always @(posedge clk_soc) heartbeat_q <= heartbeat_q + 26'd1;
reg [22:0] uart_act_q = 23'd0;
always @(posedge clk_soc) begin
    if (!soc_uart_tx)         uart_act_q <= {23{1'b1}};
    else if (uart_act_q != 0) uart_act_q <= uart_act_q - 23'd1;
end
assign led[0] = mmcm_locked;
assign led[1] = heartbeat_q[25];        // 100 MHz / 2^26 ≈ 1.5 Hz 翻转
assign led[2] = hp_aresetn;
assign led[3] = (uart_act_q != 0);
assign led[4] = ~rst_soc;
assign led[5] = ps_pl_resetn0;
assign led[6] = dip_sw[0];
assign led[7] = dip_sw[7];

endmodule
