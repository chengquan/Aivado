//-----------------------------------------------------------------
// biriscv_soc.v —— 把 biRISC-V 双发射核接进 ultraembedded riscv_soc 的
//                  互联 + 全套真 RTL 外设(uart_lite/timer/gpio/spi/irq_ctrl)。
//
//   core(biriscv riscv_top, 2 路 AXI 主口) ──► soc(arb→tap)
//        ├─ 0x80000000.. (else)  → mem_* AXI4 主口 → 外部 DRAM(tb 提供)
//        ├─ 0x90000000 PERIPH0   → irq_ctrl
//        ├─ 0x91000000 PERIPH1   → timer
//        ├─ 0x92000000 PERIPH2   → uart_lite(真串行 tx_o/rx_i)  ← Linux 控制台
//        ├─ 0x93000000 PERIPH3   → spi_lite
//        └─ 0x94000000 PERIPH4   → gpio
//   soc.intr_o → core.intr_i(timer/uart/spi/gpio 经 irq_ctrl 汇聚)
//
// 外部只暴露:DRAM 的 AXI4 主口 + UART 串行线 + spi/gpio 引脚。
//-----------------------------------------------------------------
`include "acc_rd512.vh"   // ACC_RD512 = ACC_MX_RD512 或 ACC_GEMM_WT_RD512(平台 512 位读口的总开关)
module biriscv_soc
#(
    // DRAM 数据位宽:32/64/128/256。CPU/boot 32-bit 路经升宽器(=32 时直通)、加速器宽路
    //   经宽 arb,合流到 DRAM_DW 宽 mem_* 口(方案②;DRAM_DW 取任何值都是这一条路)。
     parameter integer DRAM_DW = 32
    ,parameter [31:0] QSPI_BOOT_LEN = 32'd4096   // flash 引导搬运字节数(4B 对齐)
    ,parameter [31:0] QSPI_BOOT_DST = 32'h8000_0000 // flash 引导搬运目的(须 = reset_vector;FPGA 传 0x8F00_0000)
)
(
     input           clk_i              // 时钟
    ,input           rst_i                 // 复位,高有效
    ,input  [ 31:0]  reset_vector_i        // CPU 复位后取指的起始地址
    ,input           boot_mode_i      // QSPI 启动模式:0=从 flash 拷贝到 RAM,1=XIP/直接放行
    ,output          boot_active_o    // 调试观测:1=硬件引导器正在拷贝
    ,output          boot_done_o      // 调试观测:1=引导完成(CPU 已放行)

    // 外部 DRAM(AXI4 master,数据位宽 = DRAM_DW)—— 由 tb 的 axi4_ram_wide 承接
    ,input           mem_awready_i      // 写地址通道:就绪
    ,input           mem_wready_i       // 写数据通道:就绪
    ,input           mem_bvalid_i       // 写响应通道:有效
    ,input  [  1:0]  mem_bresp_i        // 写响应通道:响应码
    ,input  [  3:0]  mem_bid_i          // 写响应通道:事务 ID
    ,input           mem_arready_i      // 读地址通道:就绪
    ,input           mem_rvalid_i       // 读数据通道:有效
    ,input  [DRAM_DW-1:0]  mem_rdata_i  // 读数据通道:数据
    ,input  [  1:0]  mem_rresp_i        // 读数据通道:响应码
    ,input  [  3:0]  mem_rid_i          // 读数据通道:事务 ID
    ,input           mem_rlast_i        // 读数据通道:突发的最后一拍
    ,output          mem_awvalid_o      // 写地址通道:有效
    ,output [ 31:0]  mem_awaddr_o       // 写地址通道:首拍地址
    ,output [  3:0]  mem_awid_o         // 写地址通道:事务 ID
    ,output [  7:0]  mem_awlen_o        // 写地址通道:突发拍数 - 1
    ,output [  1:0]  mem_awburst_o      // 写地址通道:突发类型
    ,output          mem_wvalid_o       // 写数据通道:有效
    ,output [DRAM_DW-1:0]  mem_wdata_o  // 写数据通道:数据
    ,output [DRAM_DW/8-1:0]  mem_wstrb_o   // 写数据通道:字节选通
    ,output          mem_wlast_o           // 写数据通道:突发的最后一拍
    ,output          mem_bready_o          // 写响应通道:就绪
    ,output          mem_arvalid_o         // 读地址通道:有效
    ,output [ 31:0]  mem_araddr_o          // 读地址通道:首拍地址
    ,output [  3:0]  mem_arid_o            // 读地址通道:事务 ID
    ,output [  7:0]  mem_arlen_o           // 读地址通道:突发拍数 - 1
    ,output [  1:0]  mem_arburst_o         // 读地址通道:突发类型
    ,output          mem_rready_o          // 读数据通道:就绪

    // 真实串行 UART
    ,input           uart_rx_i      // 进 SoC(soc.uart_txd_i)
    ,output          uart_tx_o      // 出 SoC(soc.uart_rxd_o)

    // 其它外设引脚
    ,input           spi_miso_i            // SPI 主入从出
    ,output          spi_clk_o             // SPI 时钟
    ,output          spi_mosi_o            // SPI 主出从入
    ,output          spi_cs_o              // SPI 片选
    // QSPI flash 四线 IO 总线(单线命令用 IO0=MOSI/IO1=MISO;XIP quad 用全 4 线)
    ,input  [ 3:0]   qspi_io_i        // 从 flash 读回的 IO[3:0]
    ,output [ 3:0]   qspi_io_o        // 驱动 flash 的 IO[3:0]
    ,output [ 3:0]   qspi_io_oe_o     // 每位输出使能(1=本 SoC 驱动该 IO)
    ,output          qspi_clk_o            // QSPI flash 时钟
    ,output          qspi_cs_o             // QSPI flash 片选
    ,input  [ 31:0]  gpio_input_i          // GPIO 输入
    ,output [ 31:0]  gpio_output_o         // GPIO 输出
    ,output [ 31:0]  gpio_output_enable_o  // GPIO 输出使能(1 = 驱动该位)

    // OpenOCD 兼容的 JTAG 调试口(SBA:读写内存/外设,不暂停 CPU)
    ,input           jtag_tck_i            // JTAG 时钟
    ,input           jtag_tms_i            // JTAG 模式选择
    ,input           jtag_tdi_i            // JTAG 数据入
    ,output          jtag_tdo_o            // JTAG 数据出

`ifdef SIM_SELFTEST
    // 测试 DMI 注入口(仅 +DBGTEST/+QSPITEST 快速自测用;综合时整片消失,芯片无此口)
    ,input           tdmi_en_i
    ,input           tdmi_req_i
    ,input  [  6:0]  tdmi_addr_i
    ,input  [ 31:0]  tdmi_wdata_i  // DMI(调试模块接口)的写数据
    ,input  [  1:0]  tdmi_op_i
    ,output [ 31:0]  tdmi_rdata_o  // DMI(调试模块接口)的读数据
    ,output [  1:0]  tdmi_resp_o
`endif

    ,output          intr_o         // 调试用:观察汇聚后的中断
`ifdef ACC_RD512
    // ---- MX 算子的 512 位只读主口(multi-hp 研究,默认不编):板级顶层经 axi_rd_2path 拆到 HP2 / HP3 两条 256 位链 ----
    ,output [  3:0]  memx_arid_o     // 读地址通道:事务 ID(恒 0)
    ,output [ 31:0]  memx_araddr_o   // 读地址通道:首拍地址(SoC 地址,64 字节对齐)
    ,output [  7:0]  memx_arlen_o    // 读地址通道:512 位拍数 - 1(不跨 4 KB)
    ,output          memx_arvalid_o  // 读地址通道:有效
    ,input           memx_arready_i  // 读地址通道:就绪
    ,input  [511:0]  memx_rdata_i    // 读数据通道:数据
    ,input  [  1:0]  memx_rresp_i    // 读数据通道:响应码
    ,input           memx_rlast_i    // 读数据通道:突发末拍
    ,input           memx_rvalid_i   // 读数据通道:有效
    ,output          memx_rready_o   // 读数据通道:就绪
`endif
`ifdef ACC_WT_HP3
    // ---- 加速器第二个只读主口(multi-hp 研究,默认不编):矩阵组的权重读,已过 4 KB 拆分(u_accwt_rd_split),板级顶层接 HP3 ----
    ,output [  3:0]  memw_arid_o     // 读地址通道:事务 ID(恒 0)
    ,output [ 31:0]  memw_araddr_o   // 读地址通道:首拍地址(SoC 地址,顶层换算成 PS 物理地址)
    ,output [  7:0]  memw_arlen_o    // 读地址通道:突发拍数 - 1(已不跨 4 KB)
    ,output [  1:0]  memw_arburst_o  // 读地址通道:恒 INCR
    ,output          memw_arvalid_o  // 读地址通道:有效
    ,input           memw_arready_i  // 读地址通道:就绪
    ,input  [  3:0]  memw_rid_i      // 读数据通道:事务 ID
    ,input  [DRAM_DW-1:0] memw_rdata_i  // 读数据通道:数据
    ,input  [  1:0]  memw_rresp_i    // 读数据通道:响应码
    ,input           memw_rlast_i    // 读数据通道:突发末拍(拆分器靠它数段)
    ,input           memw_rvalid_i   // 读数据通道:有效
    ,output          memw_rready_o   // 读数据通道:就绪
`endif
);

//-----------------------------------------------------------------
// flash 引脚 mux:优先级 qe_init(上电设QE) > xip(取指) > jtagspi(调试) > boot(拷贝) > 控制器。
//   单线源(qe_init/jtagspi/boot/ctrl):驱动 IO0=mosi、读 IO1=miso,IO2/IO3 不驱动。
//   四线源(xip):按 xip_io_oe 驱动 IO[3:0]、采 IO[3:0]。
//   qe_init 复位后最先跑(单线 WREN+WRSR2 设 QE),跑完才放行 xip/boot。
wire jtagspi_active_w, jtagspi_clk_w, jtagspi_mosi_w, jtagspi_cs_w;
wire qspi_ctrl_clk_w, qspi_ctrl_mosi_w, qspi_ctrl_cs_w;
wire boot_active_w, boot_clk_w, boot_mosi_w, boot_cs_w;
wire xip_active_w, xip_clk_w, xip_cs_w;
wire [3:0] xip_io_o_w, xip_io_oe_w;
wire qe_active_w, qe_done_w, qe_clk_w, qe_cs_w, qe_mosi_w;
wire qspi_miso_w = qspi_io_i[1];     // 单线读线 = IO1

// 单线源选出的 clk/mosi/cs(优先级 qe_init > jtagspi > boot > ctrl)
wire sgl_clk_w  = qe_active_w ? qe_clk_w  : jtagspi_active_w ? jtagspi_clk_w  : boot_active_w ? boot_clk_w  : qspi_ctrl_clk_w;
wire sgl_mosi_w = qe_active_w ? qe_mosi_w : jtagspi_active_w ? jtagspi_mosi_w : boot_active_w ? boot_mosi_w : qspi_ctrl_mosi_w;
wire sgl_cs_w   = qe_active_w ? qe_cs_w   : jtagspi_active_w ? jtagspi_cs_w   : boot_active_w ? boot_cs_w   : qspi_ctrl_cs_w;

// 顶层:xip 占用时走 quad,否则走单线源(qe_init 期间一定走单线)
wire quad_sel_w = xip_active_w && !qe_active_w;
assign qspi_clk_o   = quad_sel_w ? xip_clk_w : sgl_clk_w;
assign qspi_cs_o    = quad_sel_w ? xip_cs_w  : sgl_cs_w;
assign qspi_io_o    = quad_sel_w ? xip_io_o_w  : {2'b0, 1'b0 /*IO1 不驱动*/, sgl_mosi_w};
assign qspi_io_oe_o = quad_sel_w ? xip_io_oe_w : 4'b0001;   // 单线只驱动 IO0
assign boot_active_o = boot_active_w;

// core <-> soc 之间的 CPU I/D AXI 交叉连线
//-----------------------------------------------------------------
// I 口(core 主 -> soc 从)
wire        ci_awvalid, ci_wvalid, ci_bready, ci_arvalid, ci_rready, ci_wlast;
wire [31:0] ci_awaddr,  ci_wdata,  ci_araddr;
wire [3:0]  ci_awid,    ci_wstrb,  ci_arid;
wire [7:0]  ci_awlen,   ci_arlen;
wire [1:0]  ci_awburst, ci_arburst;
wire        ci_awready, ci_wready, ci_bvalid, ci_arready, ci_rvalid, ci_rlast;
wire [31:0] ci_rdata;
wire [3:0]  ci_bid,     ci_rid;
wire [1:0]  ci_bresp,   ci_rresp;
// D 口
wire        cd_awvalid, cd_wvalid, cd_bready, cd_arvalid, cd_rready, cd_wlast;
wire [31:0] cd_awaddr,  cd_wdata,  cd_araddr;
wire [3:0]  cd_awid,    cd_wstrb,  cd_arid;
wire [7:0]  cd_awlen,   cd_arlen;
wire [1:0]  cd_awburst, cd_arburst;
wire        cd_awready, cd_wready, cd_bvalid, cd_arready, cd_rvalid, cd_rlast;
wire [31:0] cd_rdata;
wire [3:0]  cd_bid,     cd_rid;
wire [1:0]  cd_bresp,   cd_rresp;

wire        intr_w;
assign      intr_o = intr_w;

//-----------------------------------------------------------------
// biRISC-V 核(Linux Capable 参数)
//-----------------------------------------------------------------
riscv_top
#(
     .SUPPORT_SUPER(1)
    ,.SUPPORT_MMU(1)
`ifdef CPU_NO_EXTRA_DECODE
    ,.EXTRA_DECODE_STAGE(0)   // 关掉本仓库加的额外译码级(上游默认 0)。
                              //   它改变前端取指节拍和指令流对齐,与下面双发射的布局敏感错误有关。
`else
    ,.EXTRA_DECODE_STAGE(1)
`endif
`ifdef CPU_SINGLE_ISSUE
    // 关双发射(可编译行覆盖)。SUPER+MMU+EXTRA_DECODE 这组参数下,上游双发射的写回 / 记分板
    //   逻辑会写出野值(如 t1=0xf):时序零违例时,同一逻辑不同布局的 bin 输出也不同 ——
    //   双发射配对随指令地址对齐而变,所以错误随布局漂移,属逻辑错误而非时序。
    //   单发射代价:本负载 CPU 只做控制 / 杂活(~10ms/token),约 13 → 11.5 tok/s,换来结果与布局无关。
    //   要恢复双发射,先查清上游 issue 逻辑的根因。
    ,.SUPPORT_DUAL_ISSUE(0)
`endif
    // 关键:soc 的 axi4_arb 按 rid[3:2] 把读响应路由回 inport。
    //   soc.v 接法:inport1=cpu_d,inport2=cpu_i。所以:
    //     icache(cpu_i) 的 AXI ID 必须 [3:2]=2'b10 → 8
    //     dcache(cpu_d) 的 AXI ID 必须 [3:2]=2'b01 → 4
    //   biriscv 默认两者都是 0 → 响应全被路由到 inport0(没接核)→ 取指 stall。
    ,.ICACHE_AXI_ID(4'd8)
    ,.DCACHE_AXI_ID(4'd4)
)
u_core
(
     .clk_i(clk_i)
    ,.rst_i(cpu_rst_all_w)          // 复位:外部 rst | QE 初始化未完 | 硬件引导拷贝期间
    ,.intr_i(intr_w)
    ,.reset_vector_i(reset_vector_i)

    // I 口:core 主 -> 线
    ,.axi_i_awvalid_o(ci_awvalid) ,.axi_i_awaddr_o(ci_awaddr) ,.axi_i_awid_o(ci_awid)
    ,.axi_i_awlen_o(ci_awlen) ,.axi_i_awburst_o(ci_awburst)
    ,.axi_i_wvalid_o(ci_wvalid) ,.axi_i_wdata_o(ci_wdata) ,.axi_i_wstrb_o(ci_wstrb) ,.axi_i_wlast_o(ci_wlast)
    ,.axi_i_bready_o(ci_bready)
    ,.axi_i_arvalid_o(ci_arvalid) ,.axi_i_araddr_o(ci_araddr) ,.axi_i_arid_o(ci_arid)
    ,.axi_i_arlen_o(ci_arlen) ,.axi_i_arburst_o(ci_arburst) ,.axi_i_rready_o(ci_rready)
    // I 口:线 -> core
    ,.axi_i_awready_i(ci_awready) ,.axi_i_wready_i(ci_wready)
    ,.axi_i_bvalid_i(ci_bvalid) ,.axi_i_bresp_i(ci_bresp) ,.axi_i_bid_i(ci_bid)
    ,.axi_i_arready_i(ci_arready)
    ,.axi_i_rvalid_i(ci_rvalid) ,.axi_i_rdata_i(ci_rdata) ,.axi_i_rresp_i(ci_rresp)
    ,.axi_i_rid_i(ci_rid) ,.axi_i_rlast_i(ci_rlast)

    // D 口:core 主 -> 线
    ,.axi_d_awvalid_o(cd_awvalid) ,.axi_d_awaddr_o(cd_awaddr) ,.axi_d_awid_o(cd_awid)
    ,.axi_d_awlen_o(cd_awlen) ,.axi_d_awburst_o(cd_awburst)
    ,.axi_d_wvalid_o(cd_wvalid) ,.axi_d_wdata_o(cd_wdata) ,.axi_d_wstrb_o(cd_wstrb) ,.axi_d_wlast_o(cd_wlast)
    ,.axi_d_bready_o(cd_bready)
    ,.axi_d_arvalid_o(cd_arvalid) ,.axi_d_araddr_o(cd_araddr) ,.axi_d_arid_o(cd_arid)
    ,.axi_d_arlen_o(cd_arlen) ,.axi_d_arburst_o(cd_arburst) ,.axi_d_rready_o(cd_rready)
    // D 口:线 -> core
    ,.axi_d_awready_i(cd_awready) ,.axi_d_wready_i(cd_wready)
    ,.axi_d_bvalid_i(cd_bvalid) ,.axi_d_bresp_i(cd_bresp) ,.axi_d_bid_i(cd_bid)
    ,.axi_d_arready_i(cd_arready)
    ,.axi_d_rvalid_i(cd_rvalid) ,.axi_d_rdata_i(cd_rdata) ,.axi_d_rresp_i(cd_rresp)
    ,.axi_d_rid_i(cd_rid) ,.axi_d_rlast_i(cd_rlast)
    ,.dbg_halt_i(dbg_halt) ,.dbg_pc_o(dbg_pc) ,.dbg_fetch_ready_o(dbg_fetch_ready)
    ,.dbg_reg_idx_i(dbg_reg_idx) ,.dbg_reg_rdata_o(dbg_reg_rdata)
    ,.dbg_reg_we_i(dbg_reg_we) ,.dbg_reg_wdata_i(dbg_reg_wdata)
    ,.dbg_step_i(dbg_step) ,.dbg_issued_o(dbg_issued)
    ,.dbg_ebreakm_i(dbg_ebreakm) ,.dbg_ebreak_o(dbg_ebreak) ,.dbg_ebreak_pc_o(dbg_ebreak_pc)
    ,.dbg_redirect_i(dbg_redirect) ,.dbg_redirect_pc_i(dbg_redirect_pc)
);
wire        dbg_step;     // DM -> core:单步(强制单发射)
wire        dbg_issued;   // core -> DM:发射一条指令脉冲
wire        dbg_ebreakm;  // DM -> core:ebreak 进调试使能
wire        dbg_ebreak;   // core -> DM:ebreak 命中脉冲
wire [31:0] dbg_ebreak_pc;// core -> DM:ebreak 的 PC
wire        dbg_redirect; // DM -> core:恢复时重定向取指
wire [31:0] dbg_redirect_pc;
wire        dbg_halt;     // Debug Module -> core:请求暂停
wire [31:0] dbg_pc;       // core -> Debug Module:下一条待发射 PC(= dpc)
wire        dbg_fetch_ready; // core -> DM:重定向后前端已取回对齐 dpc 的指令(可撤 halt)
wire [4:0]  dbg_reg_idx;  // DM -> core:要读写的 GPR 号
wire [31:0] dbg_reg_rdata;// core -> DM:GPR 读出
wire        dbg_reg_we;   // DM -> core:写 GPR 使能
wire [31:0] dbg_reg_wdata;// DM -> core:GPR 写值

//-----------------------------------------------------------------
// riscv_soc 的 soc:arb + tap + 全外设
//-----------------------------------------------------------------
// JTAG 调试子系统(OpenOCD 兼容,SBA)—— 主口接到 soc 的 inport
//-----------------------------------------------------------------
wire        dbg_awvalid, dbg_wvalid, dbg_bready, dbg_arvalid, dbg_rready, dbg_wlast;
wire [31:0] dbg_awaddr,  dbg_wdata,  dbg_araddr;
wire [3:0]  dbg_awid,    dbg_wstrb,  dbg_arid;
wire [7:0]  dbg_awlen,   dbg_arlen;
wire [1:0]  dbg_awburst, dbg_arburst;
wire        dbg_awready, dbg_wready, dbg_bvalid, dbg_arready, dbg_rvalid, dbg_rlast;
wire [31:0] dbg_rdata;
wire [1:0]  dbg_bresp,   dbg_rresp;

// 调试器系统软复位(RISC-V Debug Spec 标准 ndmreset:OpenOCD 写 dmcontrol.ndmreset)。
// 取代仿真门铃 —— 真实芯片的 DM 就有这个能力,不占 I/O、不靠魔法地址。复位【除 DM 外】
// 的系统(QE 初始化 + 引导器 + CPU),让它们重跑、从(刚烧的)flash 重新引导。DM 自身仍只
// 由 rst_i 复位(见 u_debug.rst_i),否则 ndmreset 会复位掉自己 -> OpenOCD 掉线 + 位自清。
wire ndmreset_w;

riscv_debug u_debug
(
     .clk_i(clk_i), .rst_i(rst_i)                 // DM 只认外部 rst_i,绝不含 ndmreset
    ,.jtag_tck_i(jtag_tck_i), .jtag_tms_i(jtag_tms_i)
    ,.jtag_tdi_i(jtag_tdi_i), .jtag_tdo_o(jtag_tdo_o)
    ,.ndmreset_o(ndmreset_w)
    ,.dbg_halt_o(dbg_halt), .dbg_pc_i(dbg_pc)   // 暂停核 / 读核 PC
    ,.dbg_fetch_ready_i(dbg_fetch_ready)        // 重定向就绪(撤 halt 时机)
    ,.dbg_reg_idx_o(dbg_reg_idx), .dbg_reg_rdata_i(dbg_reg_rdata)
    ,.dbg_reg_we_o(dbg_reg_we), .dbg_reg_wdata_o(dbg_reg_wdata)
    ,.dbg_step_o(dbg_step), .dbg_issued_i(dbg_issued)
    ,.dbg_ebreakm_o(dbg_ebreakm), .dbg_ebreak_i(dbg_ebreak), .dbg_ebreak_pc_i(dbg_ebreak_pc)
    ,.dbg_redirect_o(dbg_redirect), .dbg_redirect_pc_o(dbg_redirect_pc)
`ifdef SIM_SELFTEST
    // 测试 DMI 注入口(引出到 tb 顶层做快速自测;综合时不存在)
    ,.tdmi_en_i(tdmi_en_i), .tdmi_req_i(tdmi_req_i), .tdmi_addr_i(tdmi_addr_i)
    ,.tdmi_wdata_i(tdmi_wdata_i), .tdmi_op_i(tdmi_op_i)
    ,.tdmi_rdata_o(tdmi_rdata_o), .tdmi_resp_o(tdmi_resp_o)
`endif
    ,.awvalid_o(dbg_awvalid), .awaddr_o(dbg_awaddr), .awid_o(dbg_awid)
    ,.awlen_o(dbg_awlen), .awburst_o(dbg_awburst), .awready_i(dbg_awready)
    ,.wvalid_o(dbg_wvalid), .wdata_o(dbg_wdata), .wstrb_o(dbg_wstrb)
    ,.wlast_o(dbg_wlast), .wready_i(dbg_wready)
    ,.bvalid_i(dbg_bvalid), .bresp_i(dbg_bresp), .bready_o(dbg_bready)
    ,.arvalid_o(dbg_arvalid), .araddr_o(dbg_araddr), .arid_o(dbg_arid)
    ,.arlen_o(dbg_arlen), .arburst_o(dbg_arburst), .arready_i(dbg_arready)
    ,.rvalid_i(dbg_rvalid), .rdata_i(dbg_rdata), .rresp_i(dbg_rresp)
    ,.rlast_i(dbg_rlast), .rready_o(dbg_rready)
    // jtagspi 旁路
    ,.jtagspi_active_o(jtagspi_active_w), .jtagspi_clk_o(jtagspi_clk_w)
    ,.jtagspi_mosi_o(jtagspi_mosi_w), .jtagspi_cs_o(jtagspi_cs_w)
    ,.jtagspi_miso_i(qspi_miso_w)        // flash MISO 同时喂 jtagspi 和 qspi 控制器
);

//-----------------------------------------------------------------
soc #(.DRAM_DW(DRAM_DW)) u_soc
(
     .clk_i(clk_i)
    ,.rst_i(rst_i)

    // 方案② 加速器宽 DMA master(DRAM_DW>32 时有效;=32 时 soc 内部 tie-off)
    ,.accw_dma_awid_o(accu_awid_w) ,.accw_dma_awaddr_o(accu_awaddr_w) ,.accw_dma_awlen_o(accu_awlen_w)
    ,.accw_dma_awburst_o(accu_awburst_w) ,.accw_dma_awvalid_o(accu_awvalid_w) ,.accw_dma_awready_i(accu_awready_w)
    ,.accw_dma_wdata_o(accu_wdata_w) ,.accw_dma_wstrb_o(accu_wstrb_w) ,.accw_dma_wlast_o(accu_wlast_w)
    ,.accw_dma_wvalid_o(accu_wvalid_w) ,.accw_dma_wready_i(accu_wready_w)
    ,.accw_dma_bid_i(accu_bid_w) ,.accw_dma_bresp_i(accu_bresp_w) ,.accw_dma_bvalid_i(accu_bvalid_w) ,.accw_dma_bready_o(accu_bready_w)
    ,.accw_dma_arid_o(accr_arid_w) ,.accw_dma_araddr_o(accr_araddr_w) ,.accw_dma_arlen_o(accr_arlen_w)
    ,.accw_dma_arburst_o(accr_arburst_w) ,.accw_dma_arvalid_o(accr_arvalid_w) ,.accw_dma_arready_i(accr_arready_w)
    ,.accw_dma_rid_i(accr_rid_w) ,.accw_dma_rdata_i(accr_rdata_w) ,.accw_dma_rresp_i(accr_rresp_w)
    ,.accw_dma_rlast_i(accr_rlast_w) ,.accw_dma_rvalid_i(accr_rvalid_w) ,.accw_dma_rready_o(accr_rready_w)
`ifdef ACC_RD512
    ,.accmx_dma_arid_o(memx_arid_o) ,.accmx_dma_araddr_o(memx_araddr_o) ,.accmx_dma_arlen_o(memx_arlen_o)
    ,.accmx_dma_arvalid_o(memx_arvalid_o) ,.accmx_dma_arready_i(memx_arready_i)
    ,.accmx_dma_rdata_i(memx_rdata_i) ,.accmx_dma_rresp_i(memx_rresp_i) ,.accmx_dma_rlast_i(memx_rlast_i) ,.accmx_dma_rvalid_i(memx_rvalid_i) ,.accmx_dma_rready_o(memx_rready_o)
`endif
`ifdef ACC_WT_HP3
    ,.accwt_dma_arid_o(accwt_arid_w) ,.accwt_dma_araddr_o(accwt_araddr_w) ,.accwt_dma_arlen_o(accwt_arlen_w)
    ,.accwt_dma_arvalid_o(accwt_arvalid_w) ,.accwt_dma_arready_i(accwt_arready_w)
    ,.accwt_dma_rdata_i(accwt_rdata_w) ,.accwt_dma_rresp_i(accwt_rresp_w) ,.accwt_dma_rvalid_i(accwt_rvalid_w) ,.accwt_dma_rready_o(accwt_rready_w)
`endif

    // inport AXI 从口 —— 接 JTAG 调试子系统的 SBA 主口(OpenOCD 读写内存/外设)
    ,.inport_awvalid_i(dbg_awvalid) ,.inport_awaddr_i(dbg_awaddr) ,.inport_awid_i(dbg_awid)
    ,.inport_awlen_i(dbg_awlen) ,.inport_awburst_i(dbg_awburst)
    ,.inport_wvalid_i(dbg_wvalid) ,.inport_wdata_i(dbg_wdata) ,.inport_wstrb_i(dbg_wstrb) ,.inport_wlast_i(dbg_wlast)
    ,.inport_bready_i(dbg_bready)
    ,.inport_arvalid_i(dbg_arvalid) ,.inport_araddr_i(dbg_araddr) ,.inport_arid_i(dbg_arid)
    ,.inport_arlen_i(dbg_arlen) ,.inport_arburst_i(dbg_arburst) ,.inport_rready_i(dbg_rready)
    ,.inport_awready_o(dbg_awready) ,.inport_wready_o(dbg_wready) ,.inport_bvalid_o(dbg_bvalid) ,.inport_bresp_o(dbg_bresp)
    ,.inport_bid_o() ,.inport_arready_o(dbg_arready) ,.inport_rvalid_o(dbg_rvalid) ,.inport_rdata_o(dbg_rdata)
    ,.inport_rresp_o(dbg_rresp) ,.inport_rid_o() ,.inport_rlast_o(dbg_rlast)

    // 外部 DRAM 主口 —— 写通道经 boot mux(引导期间归 u_boot),读通道直连。
    //   引导期间 u_soc 的 mem 输出被屏蔽(CPU 在复位,不会发请求),
    //   写地址/数据/响应回握来自 u_boot;引导完成后全部归 u_soc。
    //   u_soc 始终看 32-bit DRAM 接口;读响应(rdata/ready)来自 cpumem_* 桥接(generate 提供)。
    ,.mem_awready_i(boot_active_w ? 1'b0 : cpumem_awready_w) ,.mem_wready_i(boot_active_w ? 1'b0 : cpumem_wready_w)
    ,.mem_bvalid_i(boot_active_w ? 1'b0 : cpumem_bvalid_w) ,.mem_bresp_i(cpumem_bresp_w) ,.mem_bid_i(cpumem_bid_w)
    ,.mem_arready_i(cpumem_arready_w) ,.mem_rvalid_i(cpumem_rvalid_w) ,.mem_rdata_i(cpumem_rdata_w)
    ,.mem_rresp_i(cpumem_rresp_w) ,.mem_rid_i(cpumem_rid_w) ,.mem_rlast_i(cpumem_rlast_w)
    ,.mem_awvalid_o(soc_mem_awvalid_w) ,.mem_awaddr_o(soc_mem_awaddr_w) ,.mem_awid_o(soc_mem_awid_w)
    ,.mem_awlen_o(soc_mem_awlen_w) ,.mem_awburst_o(soc_mem_awburst_w)
    ,.mem_wvalid_o(soc_mem_wvalid_w) ,.mem_wdata_o(soc_mem_wdata_w) ,.mem_wstrb_o(soc_mem_wstrb_w) ,.mem_wlast_o(soc_mem_wlast_w)
    ,.mem_bready_o(soc_mem_bready_w)
    ,.mem_arvalid_o(cpumem_arvalid_w) ,.mem_araddr_o(cpumem_araddr_w) ,.mem_arid_o(cpumem_arid_w)
    ,.mem_arlen_o(cpumem_arlen_w) ,.mem_arburst_o(cpumem_arburst_w) ,.mem_rready_o(cpumem_rready_w)

    // CPU I 口(经 XIP 路由后接入:XIP 区读走 qspi_xip,其余走 u_soc)
    ,.cpu_i_awvalid_i(ci_awvalid) ,.cpu_i_awaddr_i(ci_awaddr) ,.cpu_i_awid_i(ci_awid)
    ,.cpu_i_awlen_i(ci_awlen) ,.cpu_i_awburst_i(ci_awburst)
    ,.cpu_i_wvalid_i(ci_wvalid) ,.cpu_i_wdata_i(ci_wdata) ,.cpu_i_wstrb_i(ci_wstrb) ,.cpu_i_wlast_i(ci_wlast)
    ,.cpu_i_bready_i(ci_bready)
    ,.cpu_i_arvalid_i(si_arvalid) ,.cpu_i_araddr_i(ci_araddr) ,.cpu_i_arid_i(ci_arid)
    ,.cpu_i_arlen_i(ci_arlen) ,.cpu_i_arburst_i(ci_arburst) ,.cpu_i_rready_i(si_rready)
    ,.cpu_i_awready_o(ci_awready) ,.cpu_i_wready_o(ci_wready)
    ,.cpu_i_bvalid_o(ci_bvalid) ,.cpu_i_bresp_o(ci_bresp) ,.cpu_i_bid_o(ci_bid)
    ,.cpu_i_arready_o(si_arready)
    ,.cpu_i_rvalid_o(si_rvalid) ,.cpu_i_rdata_o(si_rdata) ,.cpu_i_rresp_o(si_rresp)
    ,.cpu_i_rid_o(si_rid) ,.cpu_i_rlast_o(si_rlast)

    // CPU D 口(读通道经 XIP 路由:XIP 区读走 qspi_xip,其余走 u_soc)
    ,.cpu_d_awvalid_i(cd_awvalid) ,.cpu_d_awaddr_i(cd_awaddr) ,.cpu_d_awid_i(cd_awid)
    ,.cpu_d_awlen_i(cd_awlen) ,.cpu_d_awburst_i(cd_awburst)
    ,.cpu_d_wvalid_i(cd_wvalid) ,.cpu_d_wdata_i(cd_wdata) ,.cpu_d_wstrb_i(cd_wstrb) ,.cpu_d_wlast_i(cd_wlast)
    ,.cpu_d_bready_i(cd_bready)
    ,.cpu_d_arvalid_i(sd_arvalid) ,.cpu_d_araddr_i(cd_araddr) ,.cpu_d_arid_i(cd_arid)
    ,.cpu_d_arlen_i(cd_arlen) ,.cpu_d_arburst_i(cd_arburst) ,.cpu_d_rready_i(sd_rready)
    ,.cpu_d_awready_o(cd_awready) ,.cpu_d_wready_o(cd_wready)
    ,.cpu_d_bvalid_o(cd_bvalid) ,.cpu_d_bresp_o(cd_bresp) ,.cpu_d_bid_o(cd_bid)
    ,.cpu_d_arready_o(sd_arready)
    ,.cpu_d_rvalid_o(sd_rvalid) ,.cpu_d_rdata_o(sd_rdata) ,.cpu_d_rresp_o(sd_rresp)
    ,.cpu_d_rid_o(sd_rid) ,.cpu_d_rlast_o(sd_rlast)

    // 外设引脚
    ,.spi_miso_i(spi_miso_i)
    ,.uart_txd_i(uart_rx_i)
    ,.gpio_input_i(gpio_input_i)
    ,.intr_o(intr_w)
    ,.spi_clk_o(spi_clk_o) ,.spi_mosi_o(spi_mosi_o) ,.spi_cs_o(spi_cs_o)
    ,.qspi_miso_i(qspi_miso_w)
    ,.qspi_clk_o(qspi_ctrl_clk_w) ,.qspi_mosi_o(qspi_ctrl_mosi_w) ,.qspi_cs_o(qspi_ctrl_cs_w)
    ,.uart_rxd_o(uart_tx_o)
    ,.gpio_output_o(gpio_output_o) ,.gpio_output_enable_o(gpio_output_enable_o)
);

//-----------------------------------------------------------------
// QSPI flash 硬件引导器(boot-from-flash):copy-to-RAM / XIP 由 boot_mode_i 选。
//   引导期间(boot_active_w):占用 flash 引脚(见上 3 路 mux)+ DRAM 写口(下 mux),
//   并把 CPU 维持在复位(cpu_rst_w);拷完放行 CPU 从 reset_vector 启动。
//-----------------------------------------------------------------
// u_soc 的 mem 写通道输出(经 mux 决定是否上顶层)
wire        soc_mem_awvalid_w, soc_mem_wvalid_w, soc_mem_bready_w, soc_mem_wlast_w;
wire [31:0] soc_mem_awaddr_w,  soc_mem_wdata_w;
wire [3:0]  soc_mem_awid_w,    soc_mem_wstrb_w;
wire [7:0]  soc_mem_awlen_w;
wire [1:0]  soc_mem_awburst_w;

// CPU/boot 合并后的 32-bit DRAM 流(generate 桥接到 DRAM_DW 宽 mem_* 口)
wire        cpumem_awvalid_w, cpumem_wvalid_w, cpumem_bready_w, cpumem_wlast_w, cpumem_rready_w, cpumem_arvalid_w;
wire [31:0] cpumem_awaddr_w,  cpumem_wdata_w,  cpumem_araddr_w;
wire [3:0]  cpumem_awid_w,    cpumem_wstrb_w,  cpumem_arid_w;
wire [7:0]  cpumem_awlen_w,   cpumem_arlen_w;
wire [1:0]  cpumem_awburst_w, cpumem_arburst_w;
wire        cpumem_awready_w, cpumem_wready_w, cpumem_bvalid_w, cpumem_arready_w, cpumem_rvalid_w, cpumem_rlast_w;
wire [1:0]  cpumem_bresp_w,   cpumem_rresp_w;
wire [3:0]  cpumem_bid_w,     cpumem_rid_w;
wire [31:0] cpumem_rdata_w;

// 方案② 加速器宽 DMA(DRAM_DW 宽;DRAM_DW=32 时 soc 内部已 tie-off,这些线悬空无害)
// 加速器写口:accu_* = 加速器出来的原样(可能跨 4KB),accw_* = 过了 u_acc_wr_split 之后(合规)。接上写拆分器。
wire [3:0]         accu_awid_w;   wire [31:0] accu_awaddr_w; wire [7:0] accu_awlen_w;
wire [1:0]         accu_awburst_w; wire accu_awvalid_w; wire accu_awready_w;
wire [DRAM_DW-1:0] accu_wdata_w;  wire [DRAM_DW/8-1:0] accu_wstrb_w; wire accu_wlast_w;
wire               accu_wvalid_w; wire accu_wready_w;
wire [3:0]         accu_bid_w;    wire [1:0] accu_bresp_w; wire accu_bvalid_w; wire accu_bready_w;
wire [3:0]         accw_awid_w;   wire [31:0] accw_awaddr_w; wire [7:0] accw_awlen_w;
wire [1:0]         accw_awburst_w; wire accw_awvalid_w; wire accw_awready_w;
wire [DRAM_DW-1:0] accw_wdata_w;  wire [DRAM_DW/8-1:0] accw_wstrb_w; wire accw_wlast_w;
wire               accw_wvalid_w; wire accw_wready_w;
wire [3:0]         accw_bid_w;    wire [1:0] accw_bresp_w; wire accw_bvalid_w; wire accw_bready_w;
wire [3:0]         accw_arid_w;   wire [31:0] accw_araddr_w; wire [7:0] accw_arlen_w;
wire [1:0]         accw_arburst_w; wire accw_arvalid_w; wire accw_arready_w;
wire [3:0]         accw_rid_w;    wire [DRAM_DW-1:0] accw_rdata_w; wire [1:0] accw_rresp_w;
wire               accw_rlast_w;  wire accw_rvalid_w; wire accw_rready_w;
// 加速器读口原始信号(soc → 4KB 拆分器;拆分器出口才是 accw_ar*/accw_r* → 仲裁器)
wire [3:0]         accr_arid_w;   wire [31:0] accr_araddr_w; wire [7:0] accr_arlen_w;
wire [1:0]         accr_arburst_w; wire accr_arvalid_w; wire accr_arready_w;
wire [3:0]         accr_rid_w;    wire [DRAM_DW-1:0] accr_rdata_w; wire [1:0] accr_rresp_w;
wire               accr_rlast_w;  wire accr_rvalid_w; wire accr_rready_w;
`ifdef ACC_WT_HP3
wire [  3:0]       accwt_arid_w;  wire [31:0] accwt_araddr_w;  wire [7:0] accwt_arlen_w;
wire               accwt_arvalid_w, accwt_arready_w, accwt_rvalid_w, accwt_rready_w;
wire [DRAM_DW-1:0] accwt_rdata_w;
wire [  1:0]       accwt_rresp_w;   // 拆分器原样转上来的 RRESP(一拍对一拍,不合拍),进矩阵组的 STATUS.berr
`endif
// u_boot 的 DRAM 写口
wire        boot_awvalid_w, boot_wvalid_w, boot_bready_w, boot_wlast_w;
wire [31:0] boot_awaddr_w,   boot_wdata_w;
wire [3:0]  boot_awid_w,     boot_wstrb_w;
wire [7:0]  boot_awlen_w;
wire [1:0]  boot_awburst_w;
wire        cpu_rst_w;

//-----------------------------------------------------------------
// QE 初始化:复位后最先跑(单线 WREN+WRSR2 把 flash QE 置 1),期间占 flash 引脚。
//   qe_done 前:CPU 保持复位、boot 保持复位(不碰 flash)、xip 也不会被取指触发。
//   真实 W25Q 必须先设 QE 才能 0xEB 四线读;本序列等价真机的上电固件设 QE 步骤。
//-----------------------------------------------------------------
// ndmreset 脉冲展宽:OpenOCD 写的 ndmreset 可能只持续几拍,而引导器/QE 要复位保持够久才
//   稳。这里检到 ndmreset 上升沿后,把软复位拉高 ~128 拍(对齐 tb 门铃 100 拍的经验值)。
//   注:即便不展宽,ndmreset 一旦让 qe_done_w=0,~qe_done_w 也会自维持引导/CPU 复位直到
//   QE 重跑完成;展宽只是保证 QE 自身确实看到复位重启。展宽器只由 rst_i 复位。
reg [7:0] ndm_stretch_q;
reg       ndmreset_d1;
always @(posedge clk_i or posedge rst_i)
if (rst_i) begin
    ndm_stretch_q <= 8'd0; ndmreset_d1 <= 1'b0;
end else begin
    ndmreset_d1 <= ndmreset_w;
    if (ndmreset_w & ~ndmreset_d1)        // 上升沿:装载展宽计数
        ndm_stretch_q <= 8'd128;
    else if (ndm_stretch_q != 8'd0)
        ndm_stretch_q <= ndm_stretch_q - 8'd1;
end
// 系统软复位 = 外部复位 | ndmreset(原始电平 + 展宽尾巴)。不含 DM。
wire sys_soft_rst = rst_i | ndmreset_w | (ndm_stretch_q != 8'd0);

qspi_qe_init #(.SCK_DIV(8'd4), .SR2_VAL(8'h02)) u_qe (
     .clk_i(clk_i), .rst_i(sys_soft_rst)          // ndmreset 也复位 QE -> qe_done_w 回 0
    ,.qe_active_o(qe_active_w), .qe_done_o(qe_done_w)
    ,.sck_o(qe_clk_w), .cs_o(qe_cs_w), .mosi_o(qe_mosi_w), .miso_i(qspi_miso_w)
);
// boot 在 QE 设好前保持复位(不与 qe_init 争 flash);qe_done 后才开始引导。
//   含 sys_soft_rst:ndmreset 直接复位引导器;且 QE 一复位 qe_done_w=0 也连带保持。
wire boot_rst_w = sys_soft_rst | ~qe_done_w;
// CPU 总复位:软复位(外部 rst|ndmreset)| QE 未完 | boot 拷贝期间。
wire cpu_rst_all_w = cpu_rst_w | ~qe_done_w | sys_soft_rst;

qspi_boot #(
     .BOOT_DST(QSPI_BOOT_DST)     // 拷到 reset_vector 处(FPGA=0x8F00_0000 boot BRAM,默认 0x8000_0000)
    ,.BOOT_SRC(24'h00_0000)        // flash 偏移 0
    ,.BOOT_LEN(QSPI_BOOT_LEN)      // 默认 4KB;FPGA flash 引导 stub 传 8KB
    ,.SCK_DIV(8'd4)
) u_boot (
     .clk_i(clk_i), .rst_i(boot_rst_w), .boot_mode_i(boot_mode_i)
    ,.spi_miso_i(qspi_miso_w)
    ,.spi_clk_o(boot_clk_w), .spi_mosi_o(boot_mosi_w), .spi_cs_o(boot_cs_w)
    ,.mem_awvalid_o(boot_awvalid_w), .mem_awaddr_o(boot_awaddr_w), .mem_awid_o(boot_awid_w)
    ,.mem_awlen_o(boot_awlen_w), .mem_awburst_o(boot_awburst_w), .mem_awready_i(cpumem_awready_w)
    ,.mem_wvalid_o(boot_wvalid_w), .mem_wdata_o(boot_wdata_w), .mem_wstrb_o(boot_wstrb_w)
    ,.mem_wlast_o(boot_wlast_w), .mem_wready_i(cpumem_wready_w)
    ,.mem_bvalid_i(cpumem_bvalid_w), .mem_bresp_i(cpumem_bresp_w), .mem_bready_o(boot_bready_w)
    ,.boot_active_o(boot_active_w), .cpu_rst_o(cpu_rst_w), .boot_done_o(boot_done_o)
);

// DRAM 写通道 mux:引导期间归 u_boot,否则归 u_soc。读通道始终归 u_soc。
//   汇成 32-bit CPU/boot 合并流 cpumem_*;再由下方 generate 桥接到 DRAM_DW 宽 mem_* 口。
assign cpumem_awvalid_w = boot_active_w ? boot_awvalid_w : soc_mem_awvalid_w;
assign cpumem_awaddr_w  = boot_active_w ? boot_awaddr_w  : soc_mem_awaddr_w;
assign cpumem_awid_w    = boot_active_w ? boot_awid_w    : soc_mem_awid_w;
assign cpumem_awlen_w   = boot_active_w ? boot_awlen_w   : soc_mem_awlen_w;
assign cpumem_awburst_w = boot_active_w ? boot_awburst_w : soc_mem_awburst_w;
assign cpumem_wvalid_w  = boot_active_w ? boot_wvalid_w  : soc_mem_wvalid_w;
assign cpumem_wdata_w   = boot_active_w ? boot_wdata_w   : soc_mem_wdata_w;
assign cpumem_wstrb_w   = boot_active_w ? boot_wstrb_w   : soc_mem_wstrb_w;
assign cpumem_wlast_w   = boot_active_w ? boot_wlast_w   : soc_mem_wlast_w;
assign cpumem_bready_w  = boot_active_w ? boot_bready_w  : soc_mem_bready_w;

//=================================================================
// DRAM 位宽适配(方案②):
//   cpumem_*(32)经升宽器到 DRAM_DW;加速器宽口 accw_* 与之在 axi_arb_wide 合流 → mem_*。
//=================================================================
generate
begin : g_dramwide
    // ---- 统一宽路:CPU 路升宽(32→DRAM_DW)+ 宽 arb 2→1 ----
    //   不管 DRAM_DW 多少:CPU 流过 u_cpu_upsizer(DRAM_DW=32 时 32→32 直通)→ axi_arb_wide 2→1
    //   合加速器宽流 → mem_*(DRAM_DW)。DRAM_DW=32 时全链等宽(POOL/MNIST bit-exact)。
    wire [3:0] up_awid_w; wire [31:0] up_awaddr_w; wire [7:0] up_awlen_w; wire [1:0] up_awburst_w; wire [2:0] up_awsize_nc;
    wire up_awvalid_w, up_awready_w;
    wire [DRAM_DW-1:0] up_wdata_w; wire [DRAM_DW/8-1:0] up_wstrb_w; wire up_wlast_w, up_wvalid_w, up_wready_w;
    wire [3:0] up_bid_w; wire [1:0] up_bresp_w; wire up_bvalid_w, up_bready_w;
    wire [3:0] up_arid_w; wire [31:0] up_araddr_w; wire [7:0] up_arlen_w; wire [1:0] up_arburst_w; wire [2:0] up_arsize_nc;
    wire up_arvalid_w, up_arready_w;
    wire [3:0] up_rid_w; wire [DRAM_DW-1:0] up_rdata_w; wire [1:0] up_rresp_w; wire up_rlast_w, up_rvalid_w, up_rready_w;

    axi_width_resizer #(.ID_WIDTH(4), .S_DW(32), .M_DW(DRAM_DW)) u_cpu_upsizer (
         .clk_i(clk_i), .rst_i(rst_i)
        ,.s_awid_i(cpumem_awid_w), .s_awaddr_i(cpumem_awaddr_w), .s_awlen_i(cpumem_awlen_w)
        ,.s_awsize_i(3'd2), .s_awburst_i(cpumem_awburst_w), .s_awvalid_i(cpumem_awvalid_w), .s_awready_o(cpumem_awready_w)
        ,.s_wdata_i(cpumem_wdata_w), .s_wstrb_i(cpumem_wstrb_w), .s_wlast_i(cpumem_wlast_w), .s_wvalid_i(cpumem_wvalid_w), .s_wready_o(cpumem_wready_w)
        ,.s_bid_o(cpumem_bid_w), .s_bresp_o(cpumem_bresp_w), .s_bvalid_o(cpumem_bvalid_w), .s_bready_i(cpumem_bready_w)
        ,.s_arid_i(cpumem_arid_w), .s_araddr_i(cpumem_araddr_w), .s_arlen_i(cpumem_arlen_w)
        ,.s_arsize_i(3'd2), .s_arburst_i(cpumem_arburst_w), .s_arvalid_i(cpumem_arvalid_w), .s_arready_o(cpumem_arready_w)
        ,.s_rid_o(cpumem_rid_w), .s_rdata_o(cpumem_rdata_w), .s_rresp_o(cpumem_rresp_w), .s_rlast_o(cpumem_rlast_w), .s_rvalid_o(cpumem_rvalid_w), .s_rready_i(cpumem_rready_w)
        ,.m_awid_o(up_awid_w), .m_awaddr_o(up_awaddr_w), .m_awlen_o(up_awlen_w), .m_awsize_o(up_awsize_nc), .m_awburst_o(up_awburst_w), .m_awvalid_o(up_awvalid_w), .m_awready_i(up_awready_w)
        ,.m_wdata_o(up_wdata_w), .m_wstrb_o(up_wstrb_w), .m_wlast_o(up_wlast_w), .m_wvalid_o(up_wvalid_w), .m_wready_i(up_wready_w)
        ,.m_bid_i(up_bid_w), .m_bresp_i(up_bresp_w), .m_bvalid_i(up_bvalid_w), .m_bready_o(up_bready_w)
        ,.m_arid_o(up_arid_w), .m_araddr_o(up_araddr_w), .m_arlen_o(up_arlen_w), .m_arsize_o(up_arsize_nc), .m_arburst_o(up_arburst_w), .m_arvalid_o(up_arvalid_w), .m_arready_i(up_arready_w)
        ,.m_rid_i(up_rid_w), .m_rdata_i(up_rdata_w), .m_rresp_i(up_rresp_w), .m_rlast_i(up_rlast_w), .m_rvalid_i(up_rvalid_w), .m_rready_o(up_rready_w)
    );

    // ---- 加速器读口 4KB 边界拆分(accr_* 原始 → accw_* 合规;见 axi_rd_4kb_split.v 头注)----
    axi_rd_4kb_split #(.DW(DRAM_DW), .IDW(4)) u_acc_rd_split (
         .clk_i(clk_i), .rst_i(rst_i)
        ,.s_arid_i(accr_arid_w), .s_araddr_i(accr_araddr_w), .s_arlen_i(accr_arlen_w)
        ,.s_arburst_i(accr_arburst_w), .s_arvalid_i(accr_arvalid_w), .s_arready_o(accr_arready_w)
        ,.s_rid_o(accr_rid_w), .s_rdata_o(accr_rdata_w), .s_rresp_o(accr_rresp_w)
        ,.s_rlast_o(accr_rlast_w), .s_rvalid_o(accr_rvalid_w), .s_rready_i(accr_rready_w)
        ,.m_arid_o(accw_arid_w), .m_araddr_o(accw_araddr_w), .m_arlen_o(accw_arlen_w)
        ,.m_arburst_o(accw_arburst_w), .m_arvalid_o(accw_arvalid_w), .m_arready_i(accw_arready_w)
        ,.m_rid_i(accw_rid_w), .m_rdata_i(accw_rdata_w), .m_rresp_i(accw_rresp_w)
        ,.m_rlast_i(accw_rlast_w), .m_rvalid_i(accw_rvalid_w), .m_rready_o(accw_rready_w)
    );

`ifdef ACC_WT_HP3
    // ---- 加速器第二个读口(权重,multi-hp 研究)的 4 KB 边界拆分,和上面 u_acc_rd_split 同一个模块、同一套宏 ----
    axi_rd_4kb_split #(.DW(DRAM_DW), .IDW(4)) u_accwt_rd_split (
         .clk_i(clk_i), .rst_i(rst_i)
        ,.s_arid_i(accwt_arid_w), .s_araddr_i(accwt_araddr_w), .s_arlen_i(accwt_arlen_w)
        ,.s_arburst_i(2'b01), .s_arvalid_i(accwt_arvalid_w), .s_arready_o(accwt_arready_w)
        ,.s_rid_o(), .s_rdata_o(accwt_rdata_w), .s_rresp_o(accwt_rresp_w)
        ,.s_rlast_o(), .s_rvalid_o(accwt_rvalid_w), .s_rready_i(accwt_rready_w)
        ,.m_arid_o(memw_arid_o), .m_araddr_o(memw_araddr_o), .m_arlen_o(memw_arlen_o)
        ,.m_arburst_o(memw_arburst_o), .m_arvalid_o(memw_arvalid_o), .m_arready_i(memw_arready_i)
        ,.m_rid_i(memw_rid_i), .m_rdata_i(memw_rdata_i), .m_rresp_i(memw_rresp_i)
        ,.m_rlast_i(memw_rlast_i), .m_rvalid_i(memw_rvalid_i), .m_rready_o(memw_rready_o)
    );
`endif

    // ---- 加速器写口 4KB 边界拆分(accu_* 原始 → accw_* 合规;见 axi_wr_4kb_split.v 头注)----
    //   加速器写突发会跨 4KB(S23,formal 协议检查),必须在这里拆。
    //   一次只放一笔(等 B 回来),和下面的 axi_arb_wide 每笔写等 B 的做法一致,不额外降吞吐。
    //   单独的测试台:formal/cosim/tb_wsplit_lean.v(随机跨页的突发,下游不跨页、内存逐字节相同、BRESP 是各段的或)。
    axi_wr_4kb_split #(.DW(DRAM_DW), .IDW(4)) u_acc_wr_split (
         .clk_i(clk_i), .rst_i(rst_i)
        ,.s_awid_i(accu_awid_w), .s_awaddr_i(accu_awaddr_w), .s_awlen_i(accu_awlen_w), .s_awburst_i(accu_awburst_w)
        ,.s_awvalid_i(accu_awvalid_w), .s_awready_o(accu_awready_w)
        ,.s_wdata_i(accu_wdata_w), .s_wstrb_i(accu_wstrb_w), .s_wlast_i(accu_wlast_w), .s_wvalid_i(accu_wvalid_w), .s_wready_o(accu_wready_w)
        ,.s_bid_o(accu_bid_w), .s_bresp_o(accu_bresp_w), .s_bvalid_o(accu_bvalid_w), .s_bready_i(accu_bready_w)
        ,.m_awid_o(accw_awid_w), .m_awaddr_o(accw_awaddr_w), .m_awlen_o(accw_awlen_w), .m_awburst_o(accw_awburst_w)
        ,.m_awvalid_o(accw_awvalid_w), .m_awready_i(accw_awready_w)
        ,.m_wdata_o(accw_wdata_w), .m_wstrb_o(accw_wstrb_w), .m_wlast_o(accw_wlast_w), .m_wvalid_o(accw_wvalid_w), .m_wready_i(accw_wready_w)
        ,.m_bid_i(accw_bid_w), .m_bresp_i(accw_bresp_w), .m_bvalid_i(accw_bvalid_w), .m_bready_o(accw_bready_w)
    );

    // ---- 宽 2-way 合流:in0=升宽后 CPU 路,in1=加速器宽口 → mem_*(DRAM_DW)----
    axi_arb_wide #(.ID_WIDTH(4), .DATA_WIDTH(DRAM_DW)) u_dram_arb (
         .clk_i(clk_i), .rst_i(rst_i)
        ,.in0_awvalid_i(up_awvalid_w), .in0_awaddr_i(up_awaddr_w), .in0_awid_i(up_awid_w), .in0_awlen_i(up_awlen_w), .in0_awburst_i(up_awburst_w), .in0_awready_o(up_awready_w)
        ,.in0_wvalid_i(up_wvalid_w), .in0_wdata_i(up_wdata_w), .in0_wstrb_i(up_wstrb_w), .in0_wlast_i(up_wlast_w), .in0_wready_o(up_wready_w)
        ,.in0_bvalid_o(up_bvalid_w), .in0_bresp_o(up_bresp_w), .in0_bid_o(up_bid_w), .in0_bready_i(up_bready_w)
        ,.in0_arvalid_i(up_arvalid_w), .in0_araddr_i(up_araddr_w), .in0_arid_i(up_arid_w), .in0_arlen_i(up_arlen_w), .in0_arburst_i(up_arburst_w), .in0_arready_o(up_arready_w)
        ,.in0_rvalid_o(up_rvalid_w), .in0_rdata_o(up_rdata_w), .in0_rresp_o(up_rresp_w), .in0_rid_o(up_rid_w), .in0_rlast_o(up_rlast_w), .in0_rready_i(up_rready_w)
        ,.in1_awvalid_i(accw_awvalid_w), .in1_awaddr_i(accw_awaddr_w), .in1_awid_i(accw_awid_w), .in1_awlen_i(accw_awlen_w), .in1_awburst_i(accw_awburst_w), .in1_awready_o(accw_awready_w)
        ,.in1_wvalid_i(accw_wvalid_w), .in1_wdata_i(accw_wdata_w), .in1_wstrb_i(accw_wstrb_w), .in1_wlast_i(accw_wlast_w), .in1_wready_o(accw_wready_w)
        ,.in1_bvalid_o(accw_bvalid_w), .in1_bresp_o(accw_bresp_w), .in1_bid_o(accw_bid_w), .in1_bready_i(accw_bready_w)
        ,.in1_arvalid_i(accw_arvalid_w), .in1_araddr_i(accw_araddr_w), .in1_arid_i(accw_arid_w), .in1_arlen_i(accw_arlen_w), .in1_arburst_i(accw_arburst_w), .in1_arready_o(accw_arready_w)
        ,.in1_rvalid_o(accw_rvalid_w), .in1_rdata_o(accw_rdata_w), .in1_rresp_o(accw_rresp_w), .in1_rid_o(accw_rid_w), .in1_rlast_o(accw_rlast_w), .in1_rready_i(accw_rready_w)
        ,.out_awvalid_o(mem_awvalid_o), .out_awaddr_o(mem_awaddr_o), .out_awid_o(mem_awid_o), .out_awlen_o(mem_awlen_o), .out_awburst_o(mem_awburst_o), .out_awready_i(mem_awready_i)
        ,.out_wvalid_o(mem_wvalid_o), .out_wdata_o(mem_wdata_o), .out_wstrb_o(mem_wstrb_o), .out_wlast_o(mem_wlast_o), .out_wready_i(mem_wready_i)
        ,.out_bvalid_i(mem_bvalid_i), .out_bresp_i(mem_bresp_i), .out_bid_i(mem_bid_i), .out_bready_o(mem_bready_o)
        ,.out_arvalid_o(mem_arvalid_o), .out_araddr_o(mem_araddr_o), .out_arid_o(mem_arid_o), .out_arlen_o(mem_arlen_o), .out_arburst_o(mem_arburst_o), .out_arready_i(mem_arready_i)
        ,.out_rvalid_i(mem_rvalid_i), .out_rdata_i(mem_rdata_i), .out_rresp_i(mem_rresp_i), .out_rid_i(mem_rid_i), .out_rlast_i(mem_rlast_i), .out_rready_o(mem_rready_o)
    );

    // dbg2:arb/DDR 边界探针 —— 区分多出来的拍来自 MIG 还是 fabric,并看卡死突发的地址。
    //   ifdef 门控(默认关):① 交付 bit 不带 mark_debug(它强制保留网线 + keep_hierarchy,压制优化);
    //   ② 部分探针引用切分器内部信号(u_acc_rd_split.st/left_q),与具体实现耦合 —— 换一个切分器实现就编译不过。
    //   要抓 ILA 时加 +define+SOC_DBG_PROBES。
`ifdef SOC_DBG_PROBES
    (* mark_debug="true" *) wire [31:0] dbg2_mem_araddr  = mem_araddr_o;   // 最终到 DDR(MIG)的读地址
    (* mark_debug="true" *) wire [7:0]  dbg2_mem_arlen   = mem_arlen_o;
    (* mark_debug="true" *) wire [3:0]  dbg2_mem_arid    = mem_arid_o;
    (* mark_debug="true" *) wire        dbg2_mem_arvalid = mem_arvalid_o;
    (* mark_debug="true" *) wire        dbg2_mem_arready = mem_arready_i;
    (* mark_debug="true" *) wire        dbg2_mem_rvalid  = mem_rvalid_i;    // MIG 回的读数据(是否比请求多喂?)
    (* mark_debug="true" *) wire        dbg2_mem_rready  = mem_rready_o;
    (* mark_debug="true" *) wire [3:0]  dbg2_mem_rid     = mem_rid_i;
    (* mark_debug="true" *) wire        dbg2_mem_rlast   = mem_rlast_i;
    (* mark_debug="true" *) wire [31:0] dbg2_accr_araddr = accr_araddr_w;   // acc 读进 splitter 的原始地址+长度
    (* mark_debug="true" *) wire [7:0]  dbg2_accr_arlen  = accr_arlen_w;
    (* mark_debug="true" *) wire        dbg2_accr_arvalid= accr_arvalid_w;
    (* mark_debug="true" *) wire        dbg2_accr_arready= accr_arready_w;
    (* mark_debug="true" *) wire        dbg2_accr_rvalid = accr_rvalid_w;
    (* mark_debug="true" *) wire        dbg2_accr_rready = accr_rready_w;
    (* mark_debug="true" *) wire        dbg2_accr_rlast  = accr_rlast_w;
    (* mark_debug="true" *) wire [7:0]  dbg2_accw_arlen  = accw_arlen_w;    // splitter 拆后的子突发长度
    (* mark_debug="true" *) wire        dbg2_accw_arvalid= accw_arvalid_w;
    (* mark_debug="true" *) wire        dbg2_accw_arready= accw_arready_w;
    (* mark_debug="true" *) wire        dbg2_accw_rvalid = accw_rvalid_w;
    (* mark_debug="true" *) wire        dbg2_accw_rready = accw_rready_w;
    (* mark_debug="true" *) wire        dbg2_accw_rlast  = accw_rlast_w;
    (* mark_debug="true" *) wire [3:0]  dbg2_accw_rid    = accw_rid_w;
    (* mark_debug="true" *) wire [1:0]  dbg2_split_st    = u_acc_rd_split.st;    // splitter 状态机(卡在哪)
    (* mark_debug="true" *) wire [8:0]  dbg2_split_left  = u_acc_rd_split.left_q; // 剩余拍数
    (* mark_debug="true" *) wire        dbg2_arb_rowner  = u_dram_arb.r_owner;    // arb R 通道 owner(0=CPU 1=acc)
    (* mark_debug="true" *) wire        dbg2_cpu_arvalid = up_arvalid_w;         // CPU 是否在争用 DDR
    (* mark_debug="true" *) wire        dbg2_cpu_rvalid  = up_rvalid_w;
    (* mark_debug="true" *) wire        dbg2_cpu_rready  = up_rready_w;
`endif // SOC_DBG_PROBES
end
endgenerate

//-----------------------------------------------------------------
// XIP 读路由:CPU I 口(ci_*)与 D 口(cd_*)的【读通道】按地址分流——
//   araddr ∈ XIP 区(0xA000_0000,mask 0xF000_0000)-> qspi_xip(共享,带 2 主仲裁)
//   其余 -> u_soc(si_*/sd_* 中间线)。写通道始终归 u_soc(XIP 只读)。
//   仲裁:I 口取指优先;一旦某口的 XIP 读在途(*_busy),独占 XIP 到其 rlast。
//-----------------------------------------------------------------
localparam [31:0] XIP_BASE = 32'hA000_0000;
localparam [31:0] XIP_MASK = 32'hF000_0000;

// u_soc 的 cpu_i / cpu_d 读通道中间线(非 XIP 部分走这里)
wire        si_arvalid, si_arready, si_rvalid, si_rlast, si_rready;
wire [31:0] si_rdata; wire [3:0] si_rid; wire [1:0] si_rresp;
wire        sd_arvalid, sd_arready, sd_rvalid, sd_rlast, sd_rready;
wire [31:0] sd_rdata; wire [3:0] sd_rid; wire [1:0] sd_rresp;
// qspi_xip 共享读口
wire        x_arvalid, x_arready, x_rvalid, x_rlast, x_rready;
wire [31:0] x_araddr, x_rdata; wire [3:0] x_arid, x_rid; wire [7:0] x_arlen;
wire [1:0]  x_arburst, x_rresp;

wire i_xip_sel_w = ((ci_araddr & XIP_MASK) == XIP_BASE);
wire d_xip_sel_w = ((cd_araddr & XIP_MASK) == XIP_BASE);

// 在途独占标记:i_busy/d_busy。AR 握手置位,rlast 清。
reg i_busy_q, d_busy_q;
wire x_ar_fire = x_arvalid && x_arready;
wire x_r_last  = x_rvalid && x_rready && x_rlast;
// 仲裁授权:无人在途时,I 口优先;否则保持当前在途者。
wire grant_i_w = i_busy_q || (!d_busy_q && i_xip_sel_w && ci_arvalid);
wire grant_d_w = d_busy_q || (!i_busy_q && !grant_i_w && d_xip_sel_w && cd_arvalid);

always @(posedge clk_i or posedge rst_i)
if (rst_i) begin i_busy_q<=1'b0; d_busy_q<=1'b0; end
else begin
    if (grant_i_w && x_ar_fire) i_busy_q <= 1'b1;
    else if (i_busy_q && x_r_last) i_busy_q <= 1'b0;
    if (grant_d_w && x_ar_fire) d_busy_q <= 1'b1;
    else if (d_busy_q && x_r_last) d_busy_q <= 1'b0;
end

// 共享 XIP AR:按授权选 I 或 D
assign x_arvalid = (grant_i_w && i_xip_sel_w && ci_arvalid) ||
                   (grant_d_w && d_xip_sel_w && cd_arvalid);
assign x_araddr  = grant_i_w ? ci_araddr : cd_araddr;
assign x_arid    = grant_i_w ? ci_arid   : cd_arid;
assign x_arlen   = grant_i_w ? ci_arlen  : cd_arlen;
assign x_arburst = grant_i_w ? ci_arburst: cd_arburst;

// ---- I 口 AR/R 分流 ----
assign si_arvalid = ci_arvalid & ~i_xip_sel_w;
assign ci_arready = i_xip_sel_w ? (grant_i_w & x_arready) : si_arready;
assign ci_rvalid  = i_busy_q ? x_rvalid : si_rvalid;
assign ci_rdata   = i_busy_q ? x_rdata  : si_rdata;
assign ci_rresp   = i_busy_q ? x_rresp  : si_rresp;
assign ci_rlast   = i_busy_q ? x_rlast  : si_rlast;
assign ci_rid     = i_busy_q ? x_rid    : si_rid;
assign si_rready  = ci_rready & ~i_busy_q;

// ---- D 口 AR/R 分流 ----
assign sd_arvalid = cd_arvalid & ~d_xip_sel_w;
assign cd_arready = d_xip_sel_w ? (grant_d_w & x_arready) : sd_arready;
assign cd_rvalid  = d_busy_q ? x_rvalid : sd_rvalid;
assign cd_rdata   = d_busy_q ? x_rdata  : sd_rdata;
assign cd_rresp   = d_busy_q ? x_rresp  : sd_rresp;
assign cd_rlast   = d_busy_q ? x_rlast  : sd_rlast;
assign cd_rid     = d_busy_q ? x_rid    : sd_rid;
assign sd_rready  = cd_rready & ~d_busy_q;

// 共享 R ready:谁在途谁收
assign x_rready = (i_busy_q & ci_rready) | (d_busy_q & cd_rready);

qspi_xip #(.XIP_BASE(XIP_BASE), .SCK_DIV(8'd4), .DUMMY(4'd6)) u_xip (
     .clk_i(clk_i), .rst_i(rst_i)
    ,.arvalid_i(x_arvalid), .araddr_i(x_araddr), .arid_i(x_arid), .arlen_i(x_arlen)
    ,.arburst_i(x_arburst), .arready_o(x_arready)
    ,.rvalid_o(x_rvalid), .rdata_o(x_rdata), .rresp_o(x_rresp), .rlast_o(x_rlast)
    ,.rid_o(x_rid), .rready_i(x_rready)
    ,.awvalid_i(1'b0), .awid_i(4'b0), .awready_o(), .wvalid_i(1'b0), .wlast_i(1'b0)
    ,.wready_o(), .bvalid_o(), .bresp_o(), .bid_o(), .bready_i(1'b1)
    ,.xip_active_o(xip_active_w), .sck_o(xip_clk_w), .cs_o(xip_cs_w)
    ,.io_o(xip_io_o_w), .io_oe_o(xip_io_oe_w), .io_i(qspi_io_i)
);

endmodule
