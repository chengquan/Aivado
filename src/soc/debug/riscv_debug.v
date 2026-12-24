//-----------------------------------------------------------------
// riscv_debug.v —— OpenOCD 兼容的 JTAG 调试子系统(SBA-only)封装
//
//   jtag_dtm(JTAG TAP/DTM) ── DMI ── dm_sba(Debug Module) ── dm_axi_master ── AXI4
//
//   对外暴露:JTAG 4 线(tck/tms/tdi/tdo)+ 一个 AXI4 主口(接 soc 空闲 inport)。
//   能力:OpenOCD 经 JTAG 读写系统总线上的 DRAM 与所有外设寄存器(不暂停 CPU)。
//-----------------------------------------------------------------
module riscv_debug
#(
     parameter [31:0] IDCODE_VALUE = 32'hDEB10001
)
(
     input            clk_i                                                    // 时钟
    ,input            rst_i                                                    // 复位,高有效
    // JTAG
    ,input            jtag_tck_i                                               // JTAG 时钟
    ,input            jtag_tms_i                                               // JTAG 模式选择
    ,input            jtag_tdi_i                                               // JTAG 数据入
    ,output           jtag_tdo_o                                               // JTAG 数据出
    ,output           ndmreset_o                                               // 系统软复位请求(dmcontrol.ndmreset),高有效
    // jtagspi 旁路(OpenOCD jtagspi flash driver):透传到 SoC 顶层做 flash 引脚 mux
    ,output           jtagspi_active_o
    ,output           jtagspi_clk_o                                            // -> flash SCK(jtagspi 模式下)
    ,output           jtagspi_mosi_o                                           // -> flash MOSI
    ,output           jtagspi_cs_o                                             // -> flash CS#,低有效
    ,input            jtagspi_miso_i                                           // <- flash MISO
    // 核 halt + 寄存器读写接口
    ,output           dbg_halt_o
    ,input  [31:0]    dbg_pc_i                                                 // 核下一条指令的 PC(halt 时当 dpc)
    ,input            dbg_fetch_ready_i   // 核 -> DM:重定向后取指已对齐 dpc
    ,output [4:0]     dbg_reg_idx_o       // 抽象命令访问的通用寄存器号
    ,input  [31:0]    dbg_reg_rdata_i                                          // 调试模块读 CPU 寄存器得到的数据
    ,output           dbg_reg_we_o                                             // 一拍脉冲:写 dbg_reg_idx_o 号寄存器
    ,output [31:0]    dbg_reg_wdata_o                                          // 调试模块写 CPU 寄存器的数据
    ,output           dbg_step_o                                               // 单步:放行一条指令后再停
    ,input            dbg_issued_i                                             // 核在单步模式下发出了一条指令
    ,output           dbg_ebreakm_o                                            // dcsr.ebreakm:为 1 时 ebreak 进调试态而不是陷入
    ,input            dbg_ebreak_i                                             // 核因 ebreak 停下
    ,input  [31:0]    dbg_ebreak_pc_i                                          // 那条 ebreak 的 PC
    ,output           dbg_redirect_o                                           // 一拍脉冲:恢复运行时从 dbg_redirect_pc_o 取指
    ,output [31:0]    dbg_redirect_pc_o                                        // 恢复运行的目标 PC
    // AXI4 主口 -> soc.inport
    ,output           awvalid_o                                                // 写地址通道:有效
    ,output [31:0]    awaddr_o                                                 // 写地址通道:首拍地址
    ,output [3:0]     awid_o                                                   // 写地址通道:事务 ID
    ,output [7:0]     awlen_o                                                  // 写地址通道:突发拍数 - 1
    ,output [1:0]     awburst_o                                                // 写地址通道:突发类型
    ,input            awready_i                                                // 写地址通道:就绪
    ,output           wvalid_o                                                 // 写数据通道:有效
    ,output [31:0]    wdata_o                                                  // 写数据通道:数据
    ,output [3:0]     wstrb_o                                                  // 写数据通道:字节选通
    ,output           wlast_o                                                  // 写数据通道:突发的最后一拍
    ,input            wready_i                                                 // 写数据通道:就绪
    ,input            bvalid_i                                                 // 写响应通道:有效
    ,input  [1:0]     bresp_i                                                  // 写响应通道:响应码
    ,output           bready_o                                                 // 写响应通道:就绪
    ,output           arvalid_o                                                // 读地址通道:有效
    ,output [31:0]    araddr_o                                                 // 读地址通道:首拍地址
    ,output [3:0]     arid_o                                                   // 读地址通道:事务 ID
    ,output [7:0]     arlen_o                                                  // 读地址通道:突发拍数 - 1
    ,output [1:0]     arburst_o                                                // 读地址通道:突发类型
    ,input            arready_i                                                // 读地址通道:就绪
    ,input            rvalid_i                                                 // 读数据通道:有效
    ,input  [31:0]    rdata_i                                                  // 读数据通道:数据
    ,input  [1:0]     rresp_i                                                  // 读数据通道:响应码
    ,input            rlast_i                                                  // 读数据通道:突发的最后一拍
    ,output           rready_o                                                 // 读数据通道:就绪
`ifdef SIM_SELFTEST
    // 测试用 DMI 注入口(仅 +DBGTEST/+QSPITEST 快速自测:绕过慢 JTAG 直驱 DMI)。
    //   只在仿真编译(build.sh 加 +define+SIM_SELFTEST)时存在;综合时整片消失,
    //   芯片上无此口——避免留旁路后门。正常仿真运行 tdmi_en_i=0,也不参与逻辑。
    ,input            tdmi_en_i
    ,input            tdmi_req_i    // 测试注入:一拍脉冲发起一次 DMI 访问
    ,input  [6:0]     tdmi_addr_i   // 测试注入:DMI 寄存器地址
    ,input  [31:0]    tdmi_wdata_i  // DMI(调试模块接口)的写数据
    ,input  [1:0]     tdmi_op_i     // 测试注入:1=读 2=写
    ,output [31:0]    tdmi_rdata_o  // DMI(调试模块接口)的读数据
    ,output [1:0]     tdmi_resp_o   // 测试注入:0=ok 2=fail 3=busy
`endif
);

localparam ABITS = 7;

// DTM <-> DM
wire             dmi_req;
wire [ABITS-1:0] dmi_addr;
wire [31:0]      dmi_wdata;
wire [1:0]       dmi_op;
wire [31:0]      dmi_rdata;
wire [1:0]       dmi_resp;

// DM <-> AXI master
wire        bus_req, bus_we;
wire [31:0] bus_addr, bus_wdata;
wire [2:0]  bus_size;
wire        bus_done, bus_err;
wire [31:0] bus_rdata;

`ifdef FPGA_BSCAN_JTAG
// FPGA:经 BSCANE2 借道板上 USB-JTAG(J17)调试 RISC-V —— 无需外接调试器。
//   原理:BSCANE2 输出配置 TAP 的原始 TCK/TMS/TDI,内部 DTM(过采样伪 JTAG)与配置
//   TAP 锁步走状态机;DTM 的 IR 编码对齐 USER3/USER4/USER1(0x22/0x23/0x02),
//   配置 TAP 选中 USERn 的同一次 IR 移位恰好选中 DTM 对应寄存器,TDO 经 BSCANE2
//   在 USERn 生效时上链。OpenOCD 侧:riscv set_ir dtmcs 0x22 / dmi 0x23。
//   安全门:DMI 请求用 USER4 的 SEL 信号把关(Vivado HW Server 的例行扫链不会误触)。
wire bs_tck, bs_tms, bs_tdi, bs_tdo;
wire bs_sel_u4, bs_sel_u3, bs_sel_u1;
BSCANE2 #(.JTAG_CHAIN(3)) u_bscan_u3 (
    .TCK     (bs_tck),
    .TMS     (bs_tms),
    .TDI     (bs_tdi),
    .TDO     (bs_tdo),
    .SEL     (bs_sel_u3),
    .CAPTURE (),
    .DRCK    (),
    .RESET   (),
    .RUNTEST (),
    .SHIFT   (),
    .UPDATE  ());
BSCANE2 #(.JTAG_CHAIN(4)) u_bscan_u4 (
    .TCK     (),
    .TMS     (),
    .TDI     (),
    .TDO     (bs_tdo),
    .SEL     (bs_sel_u4),
    .CAPTURE (),
    .DRCK    (),
    .RESET   (),
    .RUNTEST (),
    .SHIFT   (),
    .UPDATE  ());
BSCANE2 #(.JTAG_CHAIN(1)) u_bscan_u1 (
    .TCK     (),
    .TMS     (),
    .TDI     (),
    .TDO     (bs_tdo),
    .SEL     (bs_sel_u1),
    .CAPTURE (),
    .DRCK    (),
    .RESET   (),
    .RUNTEST (),
    .SHIFT   (),
    .UPDATE  ());
wire dtm_tck_w = bs_tck, dtm_tms_w = bs_tms, dtm_tdi_w = bs_tdi;
wire dtm_tdo_w;
assign bs_tdo = dtm_tdo_w;
assign jtag_tdo_o = 1'b0;      // 外部 JTAG 引脚在 BSCAN 模式不用
// USER4 SEL 同步到 clk 域,作为 DMI 放行门
reg [1:0] sel_u4_sync_q;
always @(posedge clk_i or posedge rst_i)
    if (rst_i) sel_u4_sync_q <= 2'b0;
    else       sel_u4_sync_q <= {sel_u4_sync_q[0], bs_sel_u4};
wire dmi_gate_w = sel_u4_sync_q[1];
wire dmi_req_raw;
assign dmi_req = dmi_req_raw & dmi_gate_w;
`else
wire dtm_tck_w = jtag_tck_i, dtm_tms_w = jtag_tms_i, dtm_tdi_w = jtag_tdi_i;
wire dtm_tdo_w;
assign jtag_tdo_o = dtm_tdo_w;
wire dmi_req_raw;
assign dmi_req = dmi_req_raw;
`endif

jtag_dtm #(.IDCODE_VALUE(IDCODE_VALUE), .ABITS(ABITS)
`ifdef FPGA_BSCAN_JTAG
    ,.IR_BITS     (6)
    ,.IRC_DTMCS   (8'h22)
    ,.IRC_DMI     (8'h23)
    ,.IRC_JTAGSPI (8'h02)
`endif
) u_dtm (
     .clk_i            (clk_i),
     .rst_i            (rst_i)
    ,.tck_i            (dtm_tck_w)
    ,.tms_i            (dtm_tms_w)
    ,.tdi_i            (dtm_tdi_w)
    ,.tdo_o            (dtm_tdo_w)
    ,.dmi_req_o        (dmi_req_raw)
    ,.dmi_addr_o       (dmi_addr)
    ,.dmi_wdata_o      (dmi_wdata)
    ,.dmi_op_o         (dmi_op)
    ,.dmi_rdata_i      (dmi_rdata)
    ,.dmi_resp_i       (dmi_resp)
    ,.jtagspi_active_o (jtagspi_active_o)
    ,.jtagspi_clk_o    (jtagspi_clk_o)
    ,.jtagspi_mosi_o   (jtagspi_mosi_o)
    ,.jtagspi_cs_o     (jtagspi_cs_o)
    ,.jtagspi_miso_i   (jtagspi_miso_i)
);

// DMI 来源:综合时只有 JTAG DTM;仿真自测(SIM_SELFTEST)时多一条 tb 注入旁路(tdmi_en 选)。
wire [31:0] dm_rdata; wire [1:0] dm_resp;
`ifdef SIM_SELFTEST
// tdmi_en=1 用 tb 注入(快速自测),=0 用 JTAG DTM(正常)。
wire             dm_req   = tdmi_en_i ? tdmi_req_i   : dmi_req;
wire [ABITS-1:0] dm_addr  = tdmi_en_i ? tdmi_addr_i  : dmi_addr;
wire [31:0]      dm_wdata = tdmi_en_i ? tdmi_wdata_i : dmi_wdata;
wire [1:0]       dm_op    = tdmi_en_i ? tdmi_op_i    : dmi_op;
assign tdmi_rdata_o = dm_rdata;   // 给 tb 回读
assign tdmi_resp_o  = dm_resp;
`else
// 综合:DMI 只来自 JTAG DTM,无任何旁路。
wire             dm_req   = dmi_req;
wire [ABITS-1:0] dm_addr  = dmi_addr;
wire [31:0]      dm_wdata = dmi_wdata;
wire [1:0]       dm_op    = dmi_op;
`endif
assign dmi_rdata    = dm_rdata;   // 给 DTM 回读
assign dmi_resp     = dm_resp;

dm_sba #(.ABITS(ABITS)) u_dm (
     .clk_i             (clk_i),
     .rst_i             (rst_i)
    ,.dmi_req_i         (dm_req)
    ,.dmi_addr_i        (dm_addr)
    ,.dmi_wdata_i       (dm_wdata)
    ,.dmi_op_i          (dm_op)
    ,.dmi_rdata_o       (dm_rdata)
    ,.dmi_resp_o        (dm_resp)
    ,.bus_req_o         (bus_req)
    ,.bus_we_o          (bus_we)
    ,.bus_addr_o        (bus_addr)
    ,.bus_wdata_o       (bus_wdata)
    ,.bus_size_o        (bus_size)
    ,.bus_done_i        (bus_done)
    ,.bus_rdata_i       (bus_rdata)
    ,.bus_err_i         (bus_err)
    ,.ndmreset_o        (ndmreset_o)
    ,.dbg_halt_o        (dbg_halt_o)
    ,.dbg_pc_i          (dbg_pc_i)
    ,.dbg_fetch_ready_i (dbg_fetch_ready_i)
    ,.dbg_reg_idx_o     (dbg_reg_idx_o)
    ,.dbg_reg_rdata_i   (dbg_reg_rdata_i)
    ,.dbg_reg_we_o      (dbg_reg_we_o)
    ,.dbg_reg_wdata_o   (dbg_reg_wdata_o)
    ,.dbg_step_o        (dbg_step_o)
    ,.dbg_issued_i      (dbg_issued_i)
    ,.dbg_ebreakm_o     (dbg_ebreakm_o)
    ,.dbg_ebreak_i      (dbg_ebreak_i)
    ,.dbg_ebreak_pc_i   (dbg_ebreak_pc_i)
    ,.dbg_redirect_o    (dbg_redirect_o)
    ,.dbg_redirect_pc_o (dbg_redirect_pc_o)
);

dm_axi_master u_axi (
     .clk_i       (clk_i),
     .rst_i       (rst_i)
    ,.bus_req_i   (bus_req)
    ,.bus_we_i    (bus_we)
    ,.bus_addr_i  (bus_addr)
    ,.bus_wdata_i (bus_wdata)
    ,.bus_size_i  (bus_size)
    ,.bus_done_o  (bus_done)
    ,.bus_rdata_o (bus_rdata)
    ,.bus_err_o   (bus_err)
    ,.awvalid_o   (awvalid_o)
    ,.awaddr_o    (awaddr_o)
    ,.awid_o      (awid_o)
    ,.awlen_o     (awlen_o)
    ,.awburst_o   (awburst_o)
    ,.awready_i   (awready_i)
    ,.wvalid_o    (wvalid_o)
    ,.wdata_o     (wdata_o)
    ,.wstrb_o     (wstrb_o)
    ,.wlast_o     (wlast_o)
    ,.wready_i    (wready_i)
    ,.bvalid_i    (bvalid_i)
    ,.bresp_i     (bresp_i)
    ,.bready_o    (bready_o)
    ,.arvalid_o   (arvalid_o)
    ,.araddr_o    (araddr_o)
    ,.arid_o      (arid_o)
    ,.arlen_o     (arlen_o)
    ,.arburst_o   (arburst_o)
    ,.arready_i   (arready_i)
    ,.rvalid_i    (rvalid_i)
    ,.rdata_i     (rdata_i)
    ,.rresp_i     (rresp_i)
    ,.rlast_i     (rlast_i)
    ,.rready_o    (rready_o)
);

endmodule
