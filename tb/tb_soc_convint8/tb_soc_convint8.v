//-----------------------------------------------------------------
// tb_soc_convint8.v —— biRISC-V + riscv_soc(全 RTL 外设)的测试平台。
//
//  DUT = biriscv_soc(核 + arb/tap + uart_lite/timer/gpio/spi/irq_ctrl)。
//  外部只接:axi4_ram(DRAM)+ 一个 UART 串行接收器(把真实串行线 uart_tx
//  按 8N1/BIT_DIV(与 uart_lite.v 同值,见下)反序列化成字节打印)。UART 是真 RTL(不是 C++/行为模型),
//  在 uart_tx 线上一位一位移出来,这里像示波器一样解出来。
//
//  plusargs:+IMAGE= +MAX_CYCLES= +TRACE +VCD= +PROGRESS=
//-----------------------------------------------------------------
`timescale 1ns/1ps

module tb_soc_convint8;

// 与 src/soc/uart_lite.v 取同一个宏、同一个默认值:两边分频不一致时,
// 仿真里固件打的串口输出全是乱码。
`ifdef UART_BIT_DIV
localparam BIT_DIV = `UART_BIT_DIV;
`else
localparam BIT_DIV = 99;
`endif

//----------------- 时钟 / 复位 -----------------
reg clk = 1'b0;
always #5 clk = ~clk;        // 100 MHz
reg [31:0] reset_vector = 32'h80000000;
`ifdef IRQ_PROBE
// 中断链探针的"上一拍"寄存器(检测变化)
reg        irq_acc_intr_d, irq_ctrl_o_d, irq_core_i_d, wrap_intr_d;
reg [4:0]  irq_en_d, irq_pend_d, wrap_pend_d, wrap_en_d, wrap_done_d;
`endif

//----------------- JTAG 烧 flash -> 软复位重启(+JTAGFLASHBOOT)-----------------
// 验证真机 flow:OpenOCD 经 JTAG 把程序烧进 flash,再"重启"从 flash 引导。
// 仿真里没法真断电重启,改用【门铃】:OpenOCD 烧完 flash 后,经 SBA 往保留地址
// DOORBELL 写 magic;tb 监测到这个 DRAM 写,就再拉一次 rst —— 引导器(qspi_boot/
// qe_init)随 rst 重跑,从【刚被 OpenOCD 烧过的】flash 重新拷到 RAM,CPU 跑真程序。
localparam [31:0] DOORBELL = 32'h80FF_FFF0;   // 保留门铃地址(DRAM 内但程序不用)
localparam [31:0] DOORBELL_MAGIC = 32'hB007_B007;
reg jtagflashboot = 1'b0;
initial jtagflashboot = $test$plusargs("JTAGFLASHBOOT");

// rst 由单一 always 驱动:上电复位(前 20 拍)+ 门铃软复位(再拉一次)。
reg        rst = 1'b1;
reg [7:0]  por_cnt = 8'd0;     // 上电复位计数
reg        doorbell_seen = 1'b0;
reg [7:0]  doorbell_cnt = 8'd0;
reg        db_aw_q = 1'b0, db_w_q = 1'b0;
always @(posedge clk) begin
    // 上电复位:前 20 拍保持,然后释放
    if (por_cnt < 8'd20) begin
        por_cnt <= por_cnt + 1;
        rst <= 1'b1;
    end else if (!doorbell_seen) begin
        rst <= 1'b0;
        // 监测 OpenOCD(经 SoC mem 写口)对门铃地址写 magic。
        // AXI 的 aw 和 w 可能不同拍握手,分别锁存:看到门铃地址 aw + magic w 即触发。
        if (jtagflashboot && m_awvalid && m_awready && (m_awaddr == DOORBELL))
            db_aw_q <= 1'b1;
        if (jtagflashboot && m_wvalid && m_wready && (m_wdata[31:0] == DOORBELL_MAGIC))
            db_w_q <= 1'b1;
        if (jtagflashboot && (db_aw_q || (m_awvalid && m_awready && (m_awaddr == DOORBELL)))
                          && (db_w_q  || (m_wvalid  && m_wready  && (m_wdata[31:0] == DOORBELL_MAGIC)))) begin
            doorbell_seen <= 1'b1;
            rst <= 1'b1;       // 软复位 -> 引导器重跑,从刚烧的 flash 引导
            $display("[tb_soc] 门铃:OpenOCD 已烧完 flash,触发软复位,从 flash 重新引导…");
        end
    end else begin
        // 软复位:保持 100 拍再释放(够同步链 + 引导器看到复位);计数饱和,不回绕。
        if (doorbell_cnt < 8'd200) doorbell_cnt <= doorbell_cnt + 1;
        rst <= (doorbell_cnt < 8'd100) ? 1'b1 : 1'b0;
    end
end

//----------------- QSPI 启动模式 -----------------
// 三种启动:
//   默认(无 plusarg):boot_mode=1 + reset_vector=0x80000000 -> 从 tb 预载 DRAM 启动。
//                      现有所有测试(Linux/裸机/JTAG/QSPI 自测)走这条,行为不变。
//   +QSPIBOOT :boot_mode=0,硬件引导器从 flash 拷 4KB 到 0x80000000 再放行 CPU(copy-to-RAM)。
//   +XIPBOOT  :boot_mode=1 + reset_vector=0xA0000000 -> CPU 直接从 flash XIP 窗口
//               四线(0xEB)取指原地执行。
wire boot_active, boot_done;
// +JTAGFLASHBOOT 软复位后,引导器从(刚烧的)flash 重新拷贝完成 -> 放行 CPU
reg boot_active_d = 1'b0, boot_done_d = 1'b0;
always @(posedge clk) begin
    boot_active_d <= boot_active; boot_done_d <= boot_done;
    if (jtagflashboot && doorbell_seen) begin
        if (boot_active && !boot_active_d) $display("[tb_soc] 软复位后引导器开始从 flash 拷贝(拷 4KB,较慢)…");
        if (boot_done && !boot_done_d)     $display("[tb_soc] 引导拷贝完成,放行 CPU 从 0x80000000 启动");
    end
end
reg  boot_mode = 1'b1;
initial begin
    if ($test$plusargs("QSPIBOOT"))      boot_mode = 1'b0;
    if ($test$plusargs("JTAGFLASHBOOT")) boot_mode = 1'b0;  // 拷贝启动:烧完 flash 软复位后从 flash 引导
    if ($test$plusargs("XIPBOOT"))       reset_vector = 32'hA000_0000;   // XIP 取指入口
    // +XIPRESUME:真机 flow —— CPU 复位停在 DRAM 自旋(干净 M 态,不跑 flash 垃圾),
    //   等 OpenOCD 烧 flash + 设 dpc=0xA0000000 + resume,从 XIP 区原地起跑。
    //   reset_vector 留默认 0x80000000(DRAM 自旋点,见下方 DRAM 预置)。
end

//----------------- DUT <-> DRAM 的 AXI4 线 -----------------
// DRAM 数据位宽:可 +define+DRAM_DW=64/128/256 覆盖(默认 32)。tb 的 golden 走 u_dram.mem[] 背门
//   (恒 32-bit 字数组),与 DRAM_DW 无关 → golden 逻辑零改动。
`ifndef DRAM_DW
`define DRAM_DW 32
`endif
localparam integer DRAM_DW = `DRAM_DW;
wire        m_awvalid, m_wvalid, m_bready, m_arvalid, m_rready, m_wlast;
wire [31:0] m_awaddr,  m_araddr;
wire [DRAM_DW-1:0]   m_wdata;
wire [DRAM_DW/8-1:0] m_wstrb;
wire [3:0]  m_awid,    m_arid;
wire [7:0]  m_awlen,   m_arlen;
wire [1:0]  m_awburst, m_arburst;
wire        m_awready, m_wready, m_bvalid, m_arready, m_rvalid, m_rlast;
wire [DRAM_DW-1:0]   m_rdata;
wire [3:0]  m_bid,     m_rid;
wire [1:0]  m_bresp,   m_rresp;

//----------------- 串行 UART 线 + 其它外设 -----------------
wire uart_tx;                 // SoC 发出(真实串行)
wire spi_clk, spi_mosi, spi_cs;
wire [31:0] gpio_out, gpio_oe;
wire intr;

//----------------- QSPI flash(W25Q128 行为模型,4 线 IO 总线)-----------------
wire qspi_clk, qspi_cs;                 // SoC 输出 SCK / CS
wire [3:0] qspi_io_o, qspi_io_oe;       // SoC 驱动 IO[3:0] + 每位输出使能
wire [3:0] qspi_io;                     // 双向 IO 总线(SoC <-> flash)
// 三态:SoC 的 io_oe 位为 1 时由 SoC 驱动该位,否则放手(让 flash 驱动)。
assign qspi_io[0] = qspi_io_oe[0] ? qspi_io_o[0] : 1'bz;
assign qspi_io[1] = qspi_io_oe[1] ? qspi_io_o[1] : 1'bz;
assign qspi_io[2] = qspi_io_oe[2] ? qspi_io_o[2] : 1'bz;
assign qspi_io[3] = qspi_io_oe[3] ? qspi_io_o[3] : 1'bz;
wire [3:0] qspi_io_i = qspi_io;         // SoC 采样 IO[3:0]

//----------------- JTAG(remote_bitbang 桥驱动)-----------------
reg  jtag_tck = 1'b0, jtag_tms = 1'b1, jtag_tdi = 1'b0;
wire jtag_tdo;
//----------------- 测试 DMI 注入(快速自测,绕过慢 JTAG;仅 SIM_SELFTEST)-----------------
// build.sh 编仿真时定义 SIM_SELFTEST,这些信号在;综合不传该宏 -> SoC 无此口。
`ifdef SIM_SELFTEST
reg         tdmi_en = 1'b0, tdmi_req = 1'b0;
reg  [6:0]  tdmi_addr = 7'b0;
reg  [31:0] tdmi_wdata = 32'b0;
reg  [1:0]  tdmi_op = 2'b0;
wire [31:0] tdmi_rdata;
wire [1:0]  tdmi_resp;
`endif

//----------------- 平台 512 位读口 memx_* 的行为级从机(只在 +define+ACC_RD512 时有内容)-----------------
`include "acc_rd512_slave.vh"

//----------------- DUT -----------------
biriscv_soc #(.DRAM_DW(DRAM_DW)) u_dut
(
     .clk_i(clk)
    ,.rst_i(rst)
    ,.reset_vector_i(reset_vector)
    ,.boot_mode_i(boot_mode)      // +QSPIBOOT 时=0(从 flash 拷到 RAM);否则=1(直接放行,走 tb 预载 DRAM)
    ,.boot_active_o(boot_active) ,.boot_done_o(boot_done)
    ,.jtag_tck_i(jtag_tck) ,.jtag_tms_i(jtag_tms) ,.jtag_tdi_i(jtag_tdi) ,.jtag_tdo_o(jtag_tdo)
`ifdef SIM_SELFTEST
    ,.tdmi_en_i(tdmi_en) ,.tdmi_req_i(tdmi_req) ,.tdmi_addr_i(tdmi_addr)
    ,.tdmi_wdata_i(tdmi_wdata) ,.tdmi_op_i(tdmi_op)
    ,.tdmi_rdata_o(tdmi_rdata) ,.tdmi_resp_o(tdmi_resp)
`endif

    ,.mem_awready_i(m_awready) ,.mem_wready_i(m_wready)
    ,.mem_bvalid_i(m_bvalid) ,.mem_bresp_i(m_bresp) ,.mem_bid_i(m_bid)
    ,.mem_arready_i(m_arready) ,.mem_rvalid_i(m_rvalid) ,.mem_rdata_i(m_rdata)
    ,.mem_rresp_i(m_rresp) ,.mem_rid_i(m_rid) ,.mem_rlast_i(m_rlast)
    ,.mem_awvalid_o(m_awvalid) ,.mem_awaddr_o(m_awaddr) ,.mem_awid_o(m_awid)
    ,.mem_awlen_o(m_awlen) ,.mem_awburst_o(m_awburst)
    ,.mem_wvalid_o(m_wvalid) ,.mem_wdata_o(m_wdata) ,.mem_wstrb_o(m_wstrb) ,.mem_wlast_o(m_wlast)
    ,.mem_bready_o(m_bready)
    ,.mem_arvalid_o(m_arvalid) ,.mem_araddr_o(m_araddr) ,.mem_arid_o(m_arid)
    ,.mem_arlen_o(m_arlen) ,.mem_arburst_o(m_arburst) ,.mem_rready_o(m_rready)

    ,.uart_rx_i(uart_rx_line)      // 由 tb 串行发送器驱动(见下)
    ,.uart_tx_o(uart_tx)
    ,.spi_miso_i(1'b1)
    ,.spi_clk_o(spi_clk) ,.spi_mosi_o(spi_mosi) ,.spi_cs_o(spi_cs)
    ,.qspi_io_i(qspi_io_i) ,.qspi_io_o(qspi_io_o) ,.qspi_io_oe_o(qspi_io_oe)
    ,.qspi_clk_o(qspi_clk) ,.qspi_cs_o(qspi_cs)
    ,.gpio_input_i(32'b0)
    ,.gpio_output_o(gpio_out) ,.gpio_output_enable_o(gpio_oe)
    ,.intr_o(intr)
    `TB_ACC_RD512_PORTS            // 平台 512 位读口 memx_*(没开 ACC_RD512 时是空的,见 acc_rd512_slave.vh)
);

//----------------- W25Q128 flash 行为模型(4 线 IO,JEDEC EF 40 18)-----------------
// CSn=qspi_cs, CLK=qspi_clk, IO[3:0]=双向四线总线(单线命令用 IO0/IO1)。
W25Q128JV u_flash
(
     .CSn(qspi_cs)
    ,.CLK(qspi_clk)
    ,.IO(qspi_io)
);

//----------------- QSPIBOOT:把程序预载进 flash 模型(测"从 flash 启动")----
// +QSPIBOOT 时,从 +FLASHIMG=(word 寻址 hex,base 0x80000000)读进临时数组,
// 再小端解包写进 u_flash.mem 偏移 0。硬件引导器(boot_mode=0)就从这里拷到 DRAM。
localparam integer FLASH_PRELOAD_WORDS = 4096;   // 预载上限 16KB
reg [31:0] flash_words [0:FLASH_PRELOAD_WORDS-1];
reg [1023:0] flashimg_path;
integer fpi;
initial begin
    if ($test$plusargs("QSPIBOOT") || $test$plusargs("XIPBOOT")) begin
        for (fpi=0; fpi<FLASH_PRELOAD_WORDS; fpi=fpi+1) flash_words[fpi] = 32'hFFFFFFFF;
        if (!$value$plusargs("FLASHIMG=%s", flashimg_path))
            flashimg_path = "bm_hello_uart.hex";
        $readmemh(flashimg_path, flash_words);
        repeat (3) @(posedge clk);   // 等 flash 模型自身 initial(填 0xFF)跑完再覆盖
        for (fpi=0; fpi<FLASH_PRELOAD_WORDS; fpi=fpi+1) begin
            u_flash.mem[fpi*4+0] = flash_words[fpi][7:0];
            u_flash.mem[fpi*4+1] = flash_words[fpi][15:8];
            u_flash.mem[fpi*4+2] = flash_words[fpi][23:16];
            u_flash.mem[fpi*4+3] = flash_words[fpi][31:24];
        end
        if ($test$plusargs("XIPBOOT"))
            $display("[tb_soc] XIPBOOT:已把 %0s 预载进 flash 偏移 0,reset=0xA0000000,CPU 将四线(0xEB)原地取指", flashimg_path);
        else
            $display("[tb_soc] QSPIBOOT:已把 %0s 预载进 flash 偏移 0,boot_mode=0 硬件引导器将从 flash 拷到 DRAM", flashimg_path);
    end
end

//----------------- +XIPRESUME:DRAM 复位点放自旋(j .),CPU 干净 halt 等 OpenOCD resume -----
// CPU 复位从 0x80000000 取到 `j .`(0x0000006f)无限自旋(保持 M 态、不碰 priv),
// OpenOCD 连上 halt -> 烧 flash -> 设 dpc=0xA0000000 -> resume,从 XIP 区起跑。等价真机
// 'reset halt'(核停在干净复位态)。flash 初始空(用 +FLASHIMG=不存在的文件)。
initial begin
    if ($test$plusargs("XIPRESUME")) begin
        repeat (3) @(posedge clk);
        u_dram.mem[0] = 32'h0000006f;   // 0x80000000: j . (自旋)
        $display("[tb_soc] XIPRESUME:DRAM 0x80000000 放自旋(j .),CPU 复位自旋等 OpenOCD halt+烧flash+resume 0xA0000000");
    end
end

//----------------- JSTRACE:监视 flash 实际收到/发出的 SPI 字节(调 jtagspi)----
// +JSTRACE 时,把 qspi_clk 上升沿采到的 MOSI 凑成字节打印(flash 视角),
// 同时把 qspi_clk 下降沿后的 MISO(DO)也凑成字节,核对回读。纯调试,不影响功能。
reg [7:0] js_rx_sh; reg [3:0] js_rx_cnt; reg js_clk_d2;
reg [7:0] js_tx_sh; reg [3:0] js_tx_cnt;
reg jstrace_en;
initial jstrace_en = $test$plusargs("JSTRACE");
always @(posedge clk) begin
    if (rst) begin js_clk_d2<=1'b0; js_rx_cnt<=0; js_rx_sh<=0; js_tx_cnt<=0; js_tx_sh<=0; end
    else begin
        js_clk_d2 <= qspi_clk;
        if (jstrace_en && !qspi_cs && qspi_clk && !js_clk_d2) begin   // SCK 上升沿
            js_rx_sh <= {js_rx_sh[6:0], qspi_io[0]};      // 单线 MOSI = IO0
            js_tx_sh <= {js_tx_sh[6:0], qspi_io[1]};      // 单线 MISO = IO1
            if (js_rx_cnt == 4'd7) begin
                $display("[JSTRACE] flash RX byte = 0x%02x   (MISO this byte=0x%02x)",
                         {js_rx_sh[6:0], qspi_io[0]}, {js_tx_sh[6:0], qspi_io[1]});
                js_rx_cnt <= 0;
            end else js_rx_cnt <= js_rx_cnt + 1;
        end
    end
end

//----------------- DRAM -----------------
axi4_ram_wide #(.DATA_WIDTH(DRAM_DW)) u_dram
(
     .clk_i(clk) ,.rst_i(rst)
    ,.awvalid_i(m_awvalid) ,.awaddr_i(m_awaddr) ,.awid_i(m_awid)
    ,.awlen_i(m_awlen) ,.awburst_i(m_awburst)
    ,.wvalid_i(m_wvalid) ,.wdata_i(m_wdata) ,.wstrb_i(m_wstrb) ,.wlast_i(m_wlast)
    ,.bready_i(m_bready)
    ,.arvalid_i(m_arvalid) ,.araddr_i(m_araddr) ,.arid_i(m_arid)
    ,.arlen_i(m_arlen) ,.arburst_i(m_arburst) ,.rready_i(m_rready)
    ,.awready_o(m_awready) ,.wready_o(m_wready)
    ,.bvalid_o(m_bvalid) ,.bresp_o(m_bresp) ,.bid_o(m_bid)
    ,.arready_o(m_arready) ,.rvalid_o(m_rvalid) ,.rdata_o(m_rdata)
    ,.rresp_o(m_rresp) ,.rid_o(m_rid) ,.rlast_o(m_rlast)
);

//----------------- UART 串行接收器(8N1, BIT_DIV)-----------------
// 像示波器一样把 uart_tx 线一位一位采出来,组回字节并打印。
localparam U_IDLE = 2'd0, U_RECV = 2'd1, U_DONE = 2'd2;
reg [1:0]  u_state = U_IDLE;
reg [31:0] u_cnt;
reg [3:0]  u_bit;
reg [7:0]  u_data;
reg        u_tx_d1 = 1'b1;

always @(posedge clk) begin
    if (rst) begin u_state <= U_IDLE; u_tx_d1 <= 1'b1; end
    else begin
        u_tx_d1 <= uart_tx;
        case (u_state)
            U_IDLE: if (u_tx_d1 == 1'b1 && uart_tx == 1'b0) begin   // 起始位下降沿
                u_state <= U_RECV;
                u_cnt   <= BIT_DIV + (BIT_DIV/2) - 1;               // 对到 bit0 中心
                u_bit   <= 4'd0;
            end
            U_RECV: if (u_cnt == 0) begin
                if (u_bit < 4'd8) begin
                    u_data <= {uart_tx, u_data[7:1]};               // 采数据位 0..7,LSB 先
                    u_bit  <= u_bit + 4'd1;
                    u_cnt  <= BIT_DIV - 1;                          // 下一位(bit8=停止位)
                end else begin                                     // 停止位中心:打印并立刻就绪
                    $write("%c", u_data); $fflush;
                    u_state <= U_IDLE;                             // 距下一起始位约 0.5 bit,IDLE 来得及抓
                end
            end else u_cnt <= u_cnt - 1;
        endcase
    end
end

//----------------- UART 串行发送器(交互输入)-----------------
// 把 +INPUT 文件里的字符按 8N1/BIT_DIV 一位位移进 uart_rx 线 → 真 uart_lite 接收。
// 字符源用「缓冲空就重开文件+fseek 到上次位置」:不阻塞,且能读到运行中追加的内容,
// 所以可在另一个终端  echo 'ls' >> input.txt  实时把命令送进运行中的 Linux。
reg          sending = 1'b0;
reg [3:0]    tx_idx;                     // 0=起始, 1..8=数据(LSB先), 9=停止
reg [31:0]   tx_cnt;
reg [7:0]    tx_byte;
reg          tx_pending = 1'b0;
reg          in_en = 1'b0;
integer      in_pos = 0;
integer      input_delay = 0;            // +INPUT_DELAY:此周期前不送(给 boot 留时间)
reg [1023:0] input_path;
integer      rfd, rc, rdummy;
reg          awaiting_recv = 1'b0;       // 已发一帧,等 uart 收下并被内核读走

// 流控信号:真 uart_lite 的 RX-pending(收满字节=1,内核读 RX 寄存器后=0)
wire uart_rx_ready = u_dut.u_soc.u_uart.rx_ready_q;

// 串行线电平(组合)
wire uart_rx_line = (!sending)      ? 1'b1 :
                    (tx_idx == 4'd0) ? 1'b0 :          // 起始位
                    (tx_idx == 4'd9) ? 1'b1 :          // 停止位
                    tx_byte[tx_idx - 1];               // 数据位 LSB 先

always @(posedge clk) begin
    if (rst) begin
        sending <= 1'b0; tx_pending <= 1'b0; tx_cnt <= 0; tx_idx <= 0; in_pos <= 0;
        awaiting_recv <= 1'b0;
    end else begin
        // 上一帧被 uart 收下(rx_ready 0->1)→ 解除等待,接着等内核把它读走(->0)
        if (awaiting_recv && uart_rx_ready) awaiting_recv <= 1'b0;

        // 取下一个字节。流控:必须 uart RX 缓冲已空(!uart_rx_ready)且不在等上一帧收妥,
        // 才发下一个 —— 这样无论内核 hvc0 多久轮询一次(空闲时可达数秒)都不会覆盖丢字。
        if (!sending && !tx_pending && !awaiting_recv && !uart_rx_ready
            && in_en && cyc >= input_delay && cyc[7:0] == 8'h00) begin
            rfd = $fopen(input_path, "r");
            if (rfd != 0) begin
                rdummy = $fseek(rfd, in_pos, 0);
                rc     = $fgetc(rfd);
                if (rc >= 0) begin tx_byte <= rc[7:0]; tx_pending <= 1'b1; in_pos <= in_pos + 1; end
                $fclose(rfd);
            end
        end
        // 启动一帧 / 逐位推进
        if (!sending && tx_pending) begin
            sending <= 1'b1; tx_idx <= 4'd0; tx_cnt <= BIT_DIV - 1; tx_pending <= 1'b0;
        end else if (sending) begin
            if (tx_cnt == 0) begin
                if (tx_idx == 4'd9) begin sending <= 1'b0; awaiting_recv <= 1'b1; end // 帧毕→等收妥
                else begin tx_idx <= tx_idx + 4'd1; tx_cnt <= BIT_DIV - 1; end
            end else tx_cnt <= tx_cnt - 1;
        end
    end
end

//----------------- 诊断探针(+PROBE 开启;调 AXI 互联用)-----------------
reg        probe_en = 1'b0;
reg        seen_ar = 1'b0, seen_aw = 1'b0;
reg [31:0] ar_cnt = 0, aw_cnt = 0;
reg [31:0] ci_ar_cnt = 0, cd_ar_cnt = 0;
reg [31:0] mem_r_cnt = 0, mem_rlast_cnt = 0, ci_r_cnt = 0;
// accelerator DMA probes
//   acc_ar_cnt / acc_aw_cnt 是加速器宽口上【真实的成交计数】。不挂 g_dma32.u_dma_downsizer:
//     那条通路在 DRAM_WIDE(恒开)下不存在,挂在它上面的标志恒 0,会把人往「加速器没发过读」的错方向带。
reg dma_seen_nar=0, dma_seen_cps=0; reg [31:0] dma_nr_cnt=0;
reg [31:0] acc_ar_cnt=0, acc_aw_cnt=0;
// acc DMA 宽侧 AR/AW/R 计数(看算子 DMA 是否还在推进 vs 卡死)
reg [31:0] acc_war_cnt=0, acc_waw_cnt=0, acc_wr_cnt=0, acc_ww_cnt=0;
// [Conv 单算子验证] 本台不例化 Matrix,以下 Matrix 调试探针 tie 成常量(仅调试观测,不影响 PASS 判定)
wire        acc_chpool_start_tb = 1'b0;
wire        mreg_req_vld_tb = 1'b0;
wire        mreg_wr_tb      = 1'b0;
wire [8:0]  mreg_addr_tb    = 9'b0;
wire [31:0] mreg_wdata_tb   = 32'b0;
reg sax_aw_seen=0;
// 平铺后:CSR 直接进 u_ctrl_xbar(原 acc_top 的 S_AXI 那层已消)。探针改指 xbar 的 S 侧。
wire        sax_awvalid_tb = u_dut.u_soc.u_operator.u_ctrl_xbar.S_AWVALID;
wire        sax_awready_tb = u_dut.u_soc.u_operator.u_ctrl_xbar.S_AWREADY;
wire [31:0] sax_awaddr_tb  = u_dut.u_soc.u_operator.u_ctrl_xbar.S_AWADDR;
reg wcsr_aw_seen=0; reg [31:0] wcsr_aw_cnt=0;
wire        wcsr_awvalid_tb = u_dut.u_soc.u_operator.csr_awvalid_i;
wire        wcsr_awready_tb = u_dut.u_soc.u_operator.csr_awready_o;

wire [31:0] wcsr_awaddr_tb  = u_dut.u_soc.u_operator.csr_awaddr_i;
wire        acc_dma_arvalid_tb = u_dut.u_soc.acc_dma_arvalid_w;
wire        acc_dma_arready_tb = u_dut.u_soc.acc_dma_arready_w;
wire [31:0] acc_dma_araddr_tb  = u_dut.u_soc.acc_dma_araddr_w;
wire        acc_dma_rvalid_tb  = u_dut.u_soc.acc_dma_rvalid_w;
wire        acc_dma_rready_tb  = u_dut.u_soc.acc_dma_rready_w;
// ConvInt8 内部启动/完成探针(窗口1 = u_convint8.u_top)
wire ci8_dma_dat_start = u_dut.u_soc.u_operator.u_convint8.u_top.dma_DAT_start;
wire ci8_dma_wt_start  = u_dut.u_soc.u_operator.u_convint8.u_top.dma_WT_start;
wire ci8_wdma_done     = u_dut.u_soc.u_operator.u_convint8.u_top.Activation_AXI_wdma_done;
reg ci8_seen_dat=0, ci8_seen_wt=0, ci8_seen_wdma=0;
reg [31:0] ci8_core_ar_cnt=0, ci8_core_r_cnt=0, ci8_core_rlast_cnt=0;
reg [31:0] rsz1_ar_cnt=0, rsz1_r_cnt=0, rsz1_rlast_cnt=0;
reg [31:0] dwc_ar_cnt=0, dwc_r_cnt=0, dwc_rlast_cnt=0;

// ===================== [dbg] SOFTMAX datapath root-cause probes =====================
// Converter wide-side R beats (should == Feature_Head*CHin_div_Tout*w_in = 4*32*250 = 32000)
`define PK u_dut.u_soc.u_operator.u_convint8.u_top.u_activation_top.g_pack.u_i8_out_pack
`define WD u_dut.u_soc.u_operator.u_convint8.u_top.u_activation_top.u_activation_wdma
`define CT u_dut.u_soc.u_operator.u_convint8.u_top
`define CI8 u_dut.u_soc.u_operator.u_convint8
`define RSZ1 u_dut.u_soc.u_operator.u_rsz_1
`define DWC  u_dut.u_soc.u_operator.u_rsz_out
reg [31:0] intr_hi_cnt=0, intr_edge_cnt=0, uart_tx_chars=0, uart_intr_cnt=0, uart_txwr_cnt=0;
    reg intr_d1=0, seen_intr=0, uart_txbusy_d1=0, uart_intr_d1=0, uart_txwr_d1=0;
    integer evlog_start=0;
always @(posedge clk) if (!rst && probe_en) begin
    if (u_dut.ci_arvalid && u_dut.ci_arready) ci_ar_cnt <= ci_ar_cnt + 1; // 核取指请求
    if (u_dut.cd_arvalid && u_dut.cd_arready) cd_ar_cnt <= cd_ar_cnt + 1; // 核访存读请求
    if (m_arvalid && m_arready) begin
        ar_cnt <= ar_cnt + 1;
        if (!seen_ar) begin $display("[probe] 首个 mem 读 @0x%08x len=%0d", m_araddr, m_arlen); seen_ar <= 1'b1; end
    end
    if (m_awvalid && m_awready) begin
        aw_cnt <= aw_cnt + 1;
        if (!seen_aw) begin $display("[probe] 首个 mem 写 @0x%08x", m_awaddr); seen_aw <= 1'b1; end
    end
    if (m_rvalid && m_rready) mem_r_cnt <= mem_r_cnt + 1;
    if (m_rvalid && m_rready && m_rlast) mem_rlast_cnt <= mem_rlast_cnt + 1;
    // --- accelerator DMA probes (wide 128b side + narrow 32b converter side) ---
    //   宽口上的真实成交计数
    if (u_dut.u_soc.acc_dma_arvalid_w && u_dut.u_soc.acc_dma_arready_w) acc_ar_cnt <= acc_ar_cnt + 1;
    if (u_dut.u_soc.acc_dma_awvalid_w && u_dut.u_soc.acc_dma_awready_w) acc_aw_cnt <= acc_aw_cnt + 1;
    if (acc_dma_arvalid_tb && acc_dma_arready_tb && !dma_seen_nar) begin
        $display("[acc-dma] narrow AR accepted @0x%08x", acc_dma_araddr_tb); dma_seen_nar <= 1'b1; end
    if (acc_dma_rvalid_tb && acc_dma_rready_tb) dma_nr_cnt <= dma_nr_cnt + 1;
    if (acc_chpool_start_tb && !dma_seen_cps) begin
        $display("[acc-dma] CHpool_start asserted @cyc %0d", cyc); dma_seen_cps <= 1'b1; end

    // ---- ConvInt8 内部探针:算子是否启动 + 各 DMA/写回完成 ----
    if (ci8_dma_dat_start && !ci8_seen_dat) begin
        $display("[ci8] dma_DAT_start @cyc %0d", cyc); ci8_seen_dat <= 1'b1; end
    if (ci8_dma_wt_start && !ci8_seen_wt) begin
        $display("[ci8] dma_WT_start @cyc %0d", cyc); ci8_seen_wt <= 1'b1; end
    if (ci8_wdma_done && !ci8_seen_wdma) begin
        $display("[ci8] wdma_done(算子写回完成) @cyc %0d", cyc); ci8_seen_wdma <= 1'b1; end

    // Probe matrix_reg incoming write requests (req_addr / wdata)
    if (mreg_req_vld_tb && mreg_wr_tb) begin
        $display("[mreg] write req_addr=%0d wdata=0x%08x @cyc %0d", mreg_addr_tb, mreg_wdata_tb, cyc);
    end
    // Probe the accelerator's S_AXI write arrival
    if (sax_awvalid_tb && sax_awready_tb) begin
        $display("[sax] AW accepted addr=0x%08x @cyc %0d", sax_awaddr_tb, cyc);
    end
    if (sax_awvalid_tb && !sax_aw_seen) begin
        $display("[sax] AWVALID seen addr=0x%08x awready=%b @cyc %0d", sax_awaddr_tb, sax_awready_tb, cyc);
        sax_aw_seen <= 1'b1; end
    // Probe wrapper CSR-face entry (PERIPH6 write reaching the wrapper)
    if (wcsr_awvalid_tb && !wcsr_aw_seen) begin
        $display("[wcsr] csr_awvalid addr=0x%08x @cyc %0d", wcsr_awaddr_tb, cyc); wcsr_aw_seen <= 1'b1; end
    if (wcsr_awvalid_tb && wcsr_awready_tb) wcsr_aw_cnt <= wcsr_aw_cnt + 1;
    if (u_dut.ci_rvalid && u_dut.ci_rready) ci_r_cnt <= ci_r_cnt + 1;     // icache 收到的 R 拍
    if (intr) intr_hi_cnt <= intr_hi_cnt + 1;                            // intc->核 中断高电平周期数
    if (intr && !intr_d1) intr_edge_cnt <= intr_edge_cnt + 1;
    intr_d1 <= intr;
    // uart 内部:每发一个字符(tx_busy 上升沿)+ uart 自身中断次数
    if (u_dut.u_soc.u_uart.tx_busy_q && !uart_txbusy_d1) uart_tx_chars <= uart_tx_chars + 1;
    uart_txbusy_d1 <= u_dut.u_soc.u_uart.tx_busy_q;
    if (u_dut.u_soc.u_uart.intr_q && !uart_intr_d1) uart_intr_cnt <= uart_intr_cnt + 1;
    uart_intr_d1 <= u_dut.u_soc.u_uart.intr_q;
    // 驱动写 TX 寄存器的次数(=推了多少字符;若 > uart_tx_chars 则 uart 丢字)
    if (u_dut.u_soc.u_uart.ulite_tx_wr_q && !uart_txwr_d1) uart_txwr_cnt <= uart_txwr_cnt + 1;
    uart_txwr_d1 <= u_dut.u_soc.u_uart.ulite_tx_wr_q;

    // 事件日志:挂死点附近逐事件记录(+EVLOG=起始周期开启),看中断链怎么断的
    if (evlog_start != 0 && cyc >= evlog_start) begin
        if (u_dut.u_soc.u_uart.ulite_tx_wr_q && !uart_txwr_d1)
            $fwrite(32'h80000002, "[ev %0d] TXW '%c'\n", cyc, u_dut.u_soc.u_uart.ulite_tx_data_out_w);
        if (|u_dut.u_soc.u_intc.irq_iar_ack_q)
            $fwrite(32'h80000002, "[ev %0d] IAR=%b\n", cyc, u_dut.u_soc.u_intc.irq_iar_ack_q);
        if (intr && !intr_d1) $fwrite(32'h80000002, "[ev %0d] INTR^ (uart_intr_o=%b)\n", cyc, u_dut.u_soc.u_uart.intr_q);
        if (!intr && intr_d1) $fwrite(32'h80000002, "[ev %0d] INTRv\n", cyc);
    end
    if (cyc[15:0] == 16'h0 && cyc != 0)
        $fwrite(32'h80000002, "[probe] cyc=%0dK accDMA AR=%0d AW=%0d R=%0d W=%0d | ci8(dat%0b wt%0b wdma%0b) | pack(inV%0b inR%0b outV%0b outR%0b ph%0b idx%0d pb%0d) | wdma(cmd%0b dat%0b blc%0d datV%0b datR%0b)\n",
                cyc>>10, acc_war_cnt, acc_waw_cnt, acc_wr_cnt, acc_ww_cnt,
                ci8_seen_dat, ci8_seen_wt, ci8_seen_wdma,
                `PK.in_vld, `PK.in_rdy, `PK.out_vld, `PK.out_rdy, `PK.phase, `PK.idx, `PK.pix_base,
                // B5 起写回是公共的 common_dma_wr:命令 / 数据两态在 u_frame 里;拍计数不引出(接 0)。
                `WD.u_frame.cmd_en, `WD.u_frame.dat_en, 0, `WD.dat_in_vld, `WD.dat_in_rdy);
    if (cyc[15:0] == 16'h0 && cyc != 0)
        $fwrite(32'h80000002, "         wdma: nonposted=%0b cmdlen=%0d | wrReq(v%0b r%0b) | done=%0b\n",
                `WD.u_frame.cmd_last, `WD.u_frame.cmd_len,
                `WD.wr_req_vld, `WD.wr_req_rdy, `WD.done);
    if (cyc[15:0] == 16'h0 && cyc != 0)
        $fwrite(32'h80000002, "         conv: BUF2MAC(datV%0b wtV%0b) rd_rdy(dat%0b wt%0b) caccOutV%0b | cacc_fifo(outV%0b outR%0b) credit%0b | c2a(V%0b R%0b)\n",
                `CT.BUF2MAC_dat_vld, `CT.BUF2MAC_wt_vld, `CT.rd_feature_data_rdy, `CT.rd_wt_addr_rdy,
                `CT.CACC_dat_out_vld, `CT.hs_fifo_cacc_out_data_out_vld, `CT.hs_fifo_cacc_out_data_out_rdy,
                `CT.credit_vld,
                `CT.u_activation_top.Conv2Activation_dat_vld, `CT.u_activation_top.Conv2Activation_dat_rdy);
    // 【读侧】可见性:「特征/权重读请求有没有被 MCIF 收下、响应有没有被 DMA 取走」。
    //   只看写 DMA(wdma)和 MAC 侧握手时,读侧卡住只能看到 rd_rdy=0,分不出卡在请求端还是响应端。
    if (cyc[15:0] == 16'h0 && cyc != 0)
        $fwrite(32'h80000002, "         rd: dat(reqV%0b reqR%0b respV%0b respR%0b pop%0b) wt(reqV%0b reqR%0b respV%0b respR%0b pop%0b) | coreAR=%0d coreR=%0d(last=%0d) | coreAR(V%0b R%0b len=%0d size=%0d)\n",
                `CT.dma2mcif_dat_rd_req_vld, `CT.dma2mcif_dat_rd_req_rdy,
                `CT.mcif2dma_dat_rd_resp_vld, `CT.mcif2dma_dat_rd_resp_rdy, `CT.dma2mcif_dat_rd_fifo_pop,
                `CT.dma2mcif_wt_rd_req_vld, `CT.dma2mcif_wt_rd_req_rdy,
                `CT.mcif2dma_wt_rd_resp_vld, `CT.mcif2dma_wt_rd_resp_rdy, `CT.dma2mcif_wt_rd_fifo_pop,
                ci8_core_ar_cnt, ci8_core_r_cnt, ci8_core_rlast_cnt,
                `CI8.M_AXI_ARVALID, `CI8.M_AXI_ARREADY, `CI8.M_AXI_ARLEN, `CI8.M_AXI_ARSIZE);
end

// 读侧成交计数 + 每笔 AR 逐条打印(算子核自己的 M_AXI,resizer 之前)。
//   只在 +PROBE 下累加 —— 与上面那组一样,不传 +PROBE 时打出来的 0 是初值。
always @(posedge clk) if (!rst && probe_en) begin
    if (`CI8.M_AXI_ARVALID && `CI8.M_AXI_ARREADY) begin
        ci8_core_ar_cnt <= ci8_core_ar_cnt + 1;
        if (ci8_core_ar_cnt < 8)
            $fwrite(32'h80000002, "[ci8-AR#%0d] @0x%08x len=%0d(=%0d拍) size=%0d(=%0dB/拍) @cyc %0d\n",
                    ci8_core_ar_cnt, `CI8.M_AXI_ARADDR, `CI8.M_AXI_ARLEN, `CI8.M_AXI_ARLEN+1,
                    `CI8.M_AXI_ARSIZE, (1<<`CI8.M_AXI_ARSIZE), cyc);
    end
    if (`CI8.M_AXI_RVALID && `CI8.M_AXI_RREADY) begin
        ci8_core_r_cnt <= ci8_core_r_cnt + 1;
        if (`CI8.M_AXI_RLAST) ci8_core_rlast_cnt <= ci8_core_rlast_cnt + 1;
    end
    // 逐级钉位宽转换:核(8*Tout)→u_rsz_1→xbar(ACC_DW=16*Tout)→u_rsz_out→128。
    if (`RSZ1.m_arvalid_o && `RSZ1.m_arready_i) begin
        rsz1_ar_cnt <= rsz1_ar_cnt + 1;
        if (rsz1_ar_cnt < 4) $fwrite(32'h80000002,
            "[rsz1-AR#%0d] @0x%08x len=%0d(=%0d拍) size=%0d @cyc %0d\n",
            rsz1_ar_cnt, `RSZ1.m_araddr_o, `RSZ1.m_arlen_o, `RSZ1.m_arlen_o+1, `RSZ1.m_arsize_o, cyc);
    end
    if (`RSZ1.m_rvalid_i && `RSZ1.m_rready_o) begin
        rsz1_r_cnt <= rsz1_r_cnt + 1;
        if (`RSZ1.m_rlast_i) rsz1_rlast_cnt <= rsz1_rlast_cnt + 1;
    end
    if (`DWC.m_arvalid_o && `DWC.m_arready_i) begin
        dwc_ar_cnt <= dwc_ar_cnt + 1;
        if (dwc_ar_cnt < 4) $fwrite(32'h80000002,
            "[dwc-AR#%0d] @0x%08x len=%0d(=%0d拍) size=%0d @cyc %0d\n",
            dwc_ar_cnt, `DWC.m_araddr_o, `DWC.m_arlen_o, `DWC.m_arlen_o+1, `DWC.m_arsize_o, cyc);
    end
    if (`DWC.m_rvalid_i && `DWC.m_rready_o) begin
        dwc_r_cnt <= dwc_r_cnt + 1;
        if (`DWC.m_rlast_i) dwc_rlast_cnt <= dwc_rlast_cnt + 1;
    end
    if (cyc[15:0] == 16'h0 && cyc != 0)
        $fwrite(32'h80000002, "         rsz: core(AR=%0d R=%0d L=%0d) rsz1m(AR=%0d R=%0d L=%0d) dwcm(AR=%0d R=%0d L=%0d)\n",
                ci8_core_ar_cnt, ci8_core_r_cnt, ci8_core_rlast_cnt,
                rsz1_ar_cnt, rsz1_r_cnt, rsz1_rlast_cnt, dwc_ar_cnt, dwc_r_cnt, dwc_rlast_cnt);
end

// 32-bit 期望值表,便于自动判错

//----------------- JTAG remote_bitbang DPI 桥 -----------------
import "DPI-C" context function int jtag_rbb_init(input int port);
import "DPI-C" context function int jtag_rbb_tick(input byte tdo,
            output byte tck, output byte tms, output byte tdi);
integer jtag_port; reg jtag_en = 1'b0; reg jtag_want = 1'b0; reg jtag_inited = 1'b0;
byte    rbb_tck, rbb_tms, rbb_tdi;
initial begin
    // 只在 initial 里解析 plusarg(不在 initial 里调 DPI —— --timing 下会出问题)
    if (!$test$plusargs("JTAGTEST") && $value$plusargs("JTAG=%d", jtag_port))
        jtag_want = 1'b1;
end
// DPI 调用放到 always(时钟)域:首拍初始化 socket,之后每拍 tick
integer jtag_rc;
// DPI 调用放到时钟域(避免 --timing 下在 initial 块里调 DPI):
//   首拍初始化 remote_bitbang socket,之后每拍 tick 一次。
always @(posedge clk) if (jtag_want) begin
    if (!jtag_inited) begin
        jtag_inited <= 1'b1;
        jtag_rc = jtag_rbb_init(jtag_port);
        if (jtag_rc == 0) jtag_en <= 1'b1;
        $display("[tb_soc] JTAG 调试:OpenOCD 用 remote_bitbang 连 localhost:%0d", jtag_port);
    end else if (jtag_en) begin
        if (jtag_rbb_tick(jtag_tdo ? 8'd1 : 8'd0, rbb_tck, rbb_tms, rbb_tdi) == 0)
            $finish;
        jtag_tck <= rbb_tck[0]; jtag_tms <= rbb_tms[0]; jtag_tdi <= rbb_tdi[0];
    end
end

//----------------- 跑控制 / 波形 / 心跳 -----------------
integer    max_cycles, progress;
reg [1023:0] vcd_path;
reg [63:0] cyc;
`include "acc_window.vh"   // 加速器访存窗口的拍数(读通路宽度对比用)

initial begin
    if (!$value$plusargs("MAX_CYCLES=%d", max_cycles)) max_cycles = 0;
    if (!$value$plusargs("PROGRESS=%d",   progress))   progress   = 0;
    probe_en = $test$plusargs("PROBE");
    if (!$value$plusargs("EVLOG=%d", evlog_start)) evlog_start=0;

    if ($value$plusargs("INPUT=%s", input_path)) begin
        in_en  = 1'b1;
        in_pos = 0;
        $display("[tb_soc] 串口输入 <- %0s (可在另一个终端 echo cmd >> 此文件)", input_path);
    end
    if (!$value$plusargs("INPUT_DELAY=%d", input_delay)) input_delay = 0;
    if ($test$plusargs("TRACE")) begin
        if (!$value$plusargs("VCD=%s", vcd_path)) vcd_path = "tb_soc.vcd";
        $dumpfile(vcd_path);
        $dumpvars(1, tb_soc_convint8);    // 只顶层(配合 --trace-depth);要全层次改 0 并重编 trace
        $display("[tb_soc] VCD -> %0s", vcd_path);
    end
    $display("[tb_soc] biRISC-V + riscv_soc(全RTL外设),reset_vector=0x%08x", reset_vector);
    $display("[tb_soc] UART = 真 RTL uart_lite @0x92000000,串行线反序列化打印如下:");
    $display("------------------------------------------------------------------");
end

always @(posedge clk) begin
    if (rst) cyc <= 0;
    else begin
        cyc <= cyc + 1;
        if (progress != 0 && (cyc % progress == 0))
            $fwrite(32'h80000002, "[tb_soc] cycle %0d\n", cyc);
        // low-freq liveness + PC probe: every 50M cycles print cyc + retire PC.
        // ~8 lines over a full boot (NOT spammy), but shows whether the CPU is
        // advancing and WHERE it is stuck (kernel 0x804xxxxx vs a bad address).
        if (cyc != 0 && (cyc % 50000000 == 0))
            $display("[live] cyc=%0dM  pc=0x%08x", cyc/1000000, u_dut.dbg_pc);
`ifdef IRQ_PROBE
        // 中断链探针:任一级变化就打印,定位 wfi 没醒卡在哪级。
        irq_acc_intr_d  <= u_dut.u_soc.acc_intr_w;
        irq_ctrl_o_d    <= u_dut.u_soc.u_intc.intr_o;
        irq_core_i_d    <= u_dut.u_core.intr_i;
        irq_en_d        <= u_dut.u_soc.u_intc.irq_enable_q;
        irq_pend_d      <= u_dut.u_soc.u_intc.irq_pending_q;
        wrap_intr_d     <= u_dut.u_soc.u_operator.intr_o;
        wrap_pend_d     <= u_dut.u_soc.u_operator.irq_pend_q;
        wrap_en_d       <= u_dut.u_soc.u_operator.irq_en_q;
        wrap_done_d     <= u_dut.u_soc.u_operator.acc_op_done;
        if (u_dut.u_soc.u_operator.acc_op_done !== wrap_done_d)
            $display("[irq@%0d] acc_op_done %b->%b", cyc, wrap_done_d, u_dut.u_soc.u_operator.acc_op_done);
        if (u_dut.u_soc.u_operator.irq_en_q !== wrap_en_d)
            $display("[irq@%0d] wrap irq_en_q %b->%b (driver 写 IRQ_EN?)", cyc, wrap_en_d, u_dut.u_soc.u_operator.irq_en_q);
        if (u_dut.u_soc.u_operator.irq_pend_q !== wrap_pend_d)
            $display("[irq@%0d] wrap irq_pend_q %b->%b", cyc, wrap_pend_d, u_dut.u_soc.u_operator.irq_pend_q);
        if (u_dut.u_soc.u_operator.intr_o !== wrap_intr_d)
            $display("[irq@%0d] wrapper.intr_o %b->%b", cyc, wrap_intr_d, u_dut.u_soc.u_operator.intr_o);
        if (u_dut.u_soc.acc_intr_w !== irq_acc_intr_d)
            $display("[irq@%0d] soc.acc_intr_w %b->%b", cyc, irq_acc_intr_d, u_dut.u_soc.acc_intr_w);
        if (u_dut.u_soc.u_intc.irq_enable_q !== irq_en_d)
            $display("[irq@%0d] irq_ctrl enable_q %b->%b (driver 写 IER?)", cyc, irq_en_d, u_dut.u_soc.u_intc.irq_enable_q);
        if (u_dut.u_soc.u_intc.irq_pending_q !== irq_pend_d)
            $display("[irq@%0d] irq_ctrl pending_q %b->%b", cyc, irq_pend_d, u_dut.u_soc.u_intc.irq_pending_q);
        if (u_dut.u_soc.u_intc.intr_o !== irq_ctrl_o_d)
            $display("[irq@%0d] irq_ctrl.intr_o %b->%b", cyc, irq_ctrl_o_d, u_dut.u_soc.u_intc.intr_o);
        if (u_dut.u_core.intr_i !== irq_core_i_d)
            $display("[irq@%0d] core.intr_i %b->%b", cyc, irq_core_i_d, u_dut.u_core.intr_i);
`endif
        if (max_cycles != 0 && cyc >= max_cycles) begin
            $display("\n[tb_soc] 到达 MAX_CYCLES=%0d,结束。", max_cycles);
            $display("[acc-dma] CHpool_start_seen=%0d 加速器AXI: AR成交=%0d AW成交=%0d R拍数=%0d (首笔AR见过=%0d)",
                     // CHpool_start_seen / 首笔AR见过 是【一次性 seen 标志】(见过至少一笔即为 1),
                     //   不是计数;要看真实笔数请带 +PROBE 看逐笔 [cr] AR / RLAST 行。
                     dma_seen_cps, acc_ar_cnt, acc_aw_cnt, dma_nr_cnt, dma_seen_nar); $display("[wcsr] aw_cnt=%0d", wcsr_aw_cnt);
            //   上面这些计数器所在的 always 块是 `if (!rst && probe_en)` ——
            //     **不传 +PROBE 时它们一个都不加**，打出来的 0 是初值，不是「没发生」。
            //     不带 +PROBE 时下面这行把这一点打出来，免得照着 0 误诊(踩坑总账 §9.43)。
            if (!probe_en) $display("[tb_soc] ⚠ 上面那几个计数器只在 +PROBE 下累加 —— 现在的 0 是初值，**不代表真的没发生**。带 +PROBE 重跑才是真笔数。");
            $finish;
        end
    end
end

// 不依赖 OpenOCD 的 JTAG/SBA 自测(+JTAGTEST 开启)
`include "jtag_selftest.vh"
// 快速调试自测(+DBGTEST,直驱 DMI,几千周期)
`include "dbg_fast_test.vh"
// QSPI flash 控制器自测(+QSPITEST,经 SBA 驱控制器读 flash ID/读写)
`include "qspi_test.vh"

//==================================================================

// ---- FP16 helpers ----
function automatic [15:0] sm_real_to_fp16(input real in);
    bit [63:0] d; bit ds; bit [10:0] de; bit [51:0] df;
    bit [31:0] fp32; bit [15:0] tp;
    bit [7:0]  e8;                            // fp32 exponent, EXPLICIT 8-bit width
    begin
        d  = $realtobits(in);                 // IEEE double: 1-11-52
        ds = d[63];
        de = d[62:52];
        df = d[51:0];
        // double -> fp32 bits (1-8-23): exp rebias 1023->127, mantissa top 23 bits.
        // NOTE: the exponent MUST be a sized 8-bit value here. The old code put the
        // unsized expression (de-1023+127) directly inside the concat; the sim widened
        // that field and pushed the sign bit ds out of range -> fp32[31] dropped ->
        // negative inputs were encoded as positive fp16 (root cause of hw=-golden).
        e8 = (de - 1023 + 127);
        if(de==0)            fp32 = {ds, 8'd0, 23'd0};               // zero/denorm-ish -> 0
        else if(de >= 1023+128) fp32 = {ds, 8'hFF, 23'd0};          // overflow -> inf-ish
        else                 fp32 = {ds, e8, df[51:29]};            // normal (1+8+23=32)
        // ---- v2's exact fp32->fp16 bit ops ----
        tp = ((fp32&32'h007f_ffff)>>13) | ((fp32&32'h8000_0000)>>16) |
             $signed($signed((fp32&32'h7f80_0000)>>13)-$signed(112<<10));
        if((fp32&32'h1000)!=0 && (tp[9:0]!=10'b11_1111_1111)) tp[9:0]=tp[9:0]+1;
        // ---- v2's saturation / flush-to-zero ----
        if(in>65504.0)                          sm_real_to_fp16=16'b0_11110_1111111111;
        else if(in<-65504.0)                    sm_real_to_fp16=16'b1_11110_1111111111;
        else if((in<0.000061)&&(in>-0.000061))  sm_real_to_fp16=16'b0_00000_0000000000;
        else                                    sm_real_to_fp16=tp;
    end
endfunction
function automatic real sm_fp16_to_real(input [15:0] d);
    sm_fp16_to_real = (d[14:10]==5'b00000)
        ? (((-1)**(d[15])) * (2.0**(-14)) * (real'(d[9:0])/1024))
        : (((-1)**(d[15])) * (2.0**(signed'(d[14:10]-15))) * (1+real'(d[9:0])/1024));
endfunction

//==================================================================
// convint8 co-simulation: INT8 feature * INT8 weight conv -> INT32 accum ->
//   requantize(算术右移 REQ_SHIFT + 饱和到 INT8, ReLU 由 relu 控制) -> INT8 输出。
// tb backdoor 装 INT8 激活(每像素槽16字节,低8字节放Tout个INT8)+ INT8 权重(6维打包,
// 每lane 1字节)+ 算 golden;driver 配 CSR 跑 HW;tb 读回紧密 16-INT8 输出比对(位级)。
// 完整配置:CHin16 CHout16 Win/Hin4 K2 S1 P0 -> Wout/Hout3,16通道紧密打包。
//==================================================================
// 阵列并行度 CI_TOUT 随档位标志跟随(配 driver -DTOUT=16):默认 8 零回归,+define+TOUT_T16 → 16。
//   与全局 `Tout 宏(TOP_defines.vh 的 TOUT_T16)一致 —— 整个 SoC 在 16 档时 RTL 也是 Tout=16。
//   T4 / T16 / T32 每一档都要列出:漏掉的档落到 `else`→8,RTL/driver 是 32 而 tb 拿 8 造数据和 golden,
//   必然错配 —— 这种「档位表只列了一半」是静默的:不报错,只是判据在比错的东西。
`ifdef TOUT_T4
localparam CI_TOUT  = 4;
`elsif TOUT_T16
localparam CI_TOUT  = 16;
`elsif TOUT_T32
localparam CI_TOUT  = 32;
`else
localparam CI_TOUT  = 8;
`endif
// CI_TIN 跟随 base_Tin 宏(同 CI_TOUT 随 TOUT_T*),
//   使 tb 权重排布+golden 与 RTL 编译档(+define+TIN_T8/16/32)一致。
`ifdef TIN_T8
localparam CI_TIN   = 8;
`elsif TIN_T32
localparam CI_TIN   = 32;
`elsif TIN_T64
localparam CI_TIN   = 64;   // RTL 有 TIN_T64(仅 Tout=32 时合法)
`else
localparam CI_TIN   = 16;
`endif
localparam CI_TIN_DT= ((CI_TIN+CI_TOUT-1)/CI_TOUT);   // base_Tin/Tout 比例(攒笔)
localparam CI_CHIN  = 16;
localparam CI_CHOUT = 2*CI_TOUT;   // 测试输出通道数(覆盖多个 Tout 组):Tout8→16, Tout16→32
// 像素槽字节数 = CI_TOUT(紧密,每槽 Tout 个 INT8 全有效;对外 AXI 是 8*Tout 位,没有半载空位)。
//   与自包含 tb_convint8 PIXEL_IN=TOUT 一致。
localparam CI_PIX   = CI_TOUT;     // Tout8→8, Tout16→16
localparam CI_WIN   = 4;
localparam CI_HIN   = 4;
localparam CI_KX = 2, CI_KY = 2, CI_SX = 1, CI_SY = 1, CI_PX = 0, CI_PY = 0;
localparam CI_WOUT = (CI_WIN-CI_KX)/CI_SX+1;          // 3
localparam CI_HOUT = (CI_HIN-CI_KY)/CI_SY+1;          // 3
localparam CI_CHIN_DT  = ((CI_CHIN+CI_TOUT-1)/CI_TOUT);    // 2
localparam CI_CHOUT_DT = ((CI_CHOUT+CI_TOUT-1)/CI_TOUT);   // 2
localparam CI_WT_CHIN_DT_TIN = ((CI_CHIN+CI_TIN-1)/CI_TIN);// 1
localparam CI_REQ_SHIFT = 8;   // = I8_REQ_SHIFT
localparam CI_RELU = 0;

localparam [31:0] CI_DRAM_BASE = 32'h8000_0000;
localparam [31:0] CI_DAT_IN  = 32'h8010_0000;
localparam [31:0] CI_WT_IN   = 32'h8030_0000;
localparam [31:0] CI_RES_IN  = 32'h8040_0000;   // 残差输入(+CONVINT8_RES)
localparam [31:0] CI_DAT_OUT = 32'h8050_0000;
localparam        CI_RES_RELU = 0;
// 残差地址:复用输出 stride,半载(每通道组 Tout 个 INT8 在低字节),与残差读命令 u_resadd_rdma 读法一致
//   addr = RES_IN + (co/Tout)*outSurface + ho*outLine + wo*CI_PIX + (co%Tout)
function automatic [31:0] ci_res_addr(input int ho, input int wo, input int co);
    ci_res_addr = CI_RES_IN + ((co/CI_TOUT)*CI_HOUT*CI_WOUT + ho*CI_WOUT + wo)*CI_PIX + (co%CI_TOUT);
endfunction
localparam [31:0] CI_INPUT_READY = 32'h80FF_FF00;
localparam [31:0] CI_DONE_FLAG   = 32'h80FF_FF04;
localparam [31:0] CI_MAGIC        = 32'hCAFE_F00D;

// 字节级 backdoor 读写(axi4_ram 是 32bit 字数组 u_dram.mem)
// ---------------------------------------------------------------------------
// 写出一个 TIN 组的权重。
//   普通模式  : 每权重 1 字节 INT8,原样写(与加保护前完全一致)。
//   WT_RAD_ON : 压成每权重 5 bit + 汉明 + 总奇偶,组成码字后按字节写。
//               硬件 wt_ecc*_dec 解码后应还原出同样的权重。
// 布局须与 tools/wt_ecc/gen_rtl.py 生成的解码器严格一致:
//   dat[i*5 +: 5] = 第 i 个权重的低 5 位;汉明位跳过 2 的幂位置;最后一位为总奇偶。
// ---------------------------------------------------------------------------
task automatic ci_put_wt_group(input [31:0] base, input int wg [0:CI_TIN-1]);
    localparam int NB   = CI_TOUT*CI_TIN_DT;      // 该组占用的字节数
`ifdef WT_RAD_ON
    localparam int DBITS = CI_TIN*5;
    localparam int RBITS = (DBITS<=57) ? 6 : ((DBITS<=120) ? 7 : 8);
    logic [1023:0] word;
    logic [DBITS-1:0] dat;
    logic [RBITS-1:0] chk;
    int    pos [0:DBITS-1];
    int    p, cnt;
    logic  par;
    begin
        // 数据位:每权重低 5 位
        for(int i=0;i<CI_TIN;i++)
            for(int k=0;k<5;k++)
                dat[i*5+k] = wg[i][k];
        // 数据位在汉明码字里的位置(跳过 2 的幂)
        p=1; cnt=0;
        while(cnt<DBITS) begin
            if(p & (p-1)) begin pos[cnt]=p; cnt=cnt+1; end
            p=p+1;
        end
        // 汉明校验位
        chk = '0;
        for(int i=0;i<DBITS;i++)
            for(int j=0;j<RBITS;j++)
                if((pos[i]>>j) & 1) chk[j] = chk[j] ^ dat[i];
        // 总奇偶
        par = ^dat ^ ^chk;
        word = '0;
        word[DBITS-1:0]            = dat;
        word[DBITS+RBITS-1:DBITS]  = chk;
        word[DBITS+RBITS]          = par;
        for(int b=0;b<NB;b++) ci_put8(base+b, word[b*8 +: 8]);
    end
`else
    begin
        // 明文:tin 顺序 = tio*CI_TOUT + lane,与 DMA 读出顺序一致
        for(int tio=0;tio<CI_TIN_DT;tio++)
            for(int lane=0;lane<CI_TOUT;lane++)
                ci_put8(base + tio*CI_TOUT + lane, wg[tio*CI_TOUT+lane][7:0]);
    end
`endif
endtask

task automatic ci_put8(input [31:0] a, input [7:0] v);
    int unsigned wi; int byo;
    begin wi=(a-CI_DRAM_BASE)>>2; byo=(a&32'h3)*8; u_dram.mem[wi][byo +: 8]=v; end
endtask
function automatic [7:0] ci_get8(input [31:0] a);
    int unsigned wi; int byo;
    begin wi=(a-CI_DRAM_BASE)>>2; byo=(a&32'h3)*8; ci_get8=u_dram.mem[wi][byo +: 8]; end
endfunction
// 激活:DAT_IN + mem*CI_PIX + (chin%Tout)*1, mem=(chin/Tout)*Hin*Win+hin*Win+win
//   输入像素槽 = CI_PIX(=2*Tout)字节,低 Tout 字节放 Tout 个 INT8(DMA 一拍跨度=2*Tout)。
function automatic [31:0] ci_feat_addr(input int hi, input int wi_, input int ci);
    ci_feat_addr = CI_DAT_IN + ((ci/CI_TOUT)*CI_HIN*CI_WIN + hi*CI_WIN + wi_)*CI_PIX + (ci%CI_TOUT);
endfunction
// 输出:DAT_OUT + mem*CI_PIX + (chout%CI_PIX)*1, mem=(chout/CI_PIX)*Hout*Wout+ho*Wout+wo
//   紧密 CI_PIX(=2*Tout)个 INT8/槽(conv_post_pack 两通道组配对打包成一拍)。
function automatic [31:0] ci_out_addr(input int ho, input int wo, input int co);
    ci_out_addr = CI_DAT_OUT + ((co/CI_PIX)*CI_HOUT*CI_WOUT + ho*CI_WOUT + wo)*CI_PIX + (co%CI_PIX);
endfunction

// requantize golden(和 common_core_requant.v 的 pc_mode = 0 支路 / tb_convint8.v 位级一致)
function automatic integer ci_requant(input integer acc);
    integer bias, sh, relued;
    begin
        bias = (CI_REQ_SHIFT==0)?0:(1<<(CI_REQ_SHIFT-1));
        sh = (acc+bias) >>> CI_REQ_SHIFT;       // 算术右移
        relued = (CI_RELU && sh<0)?0:sh;
        if(relued>127)  ci_requant=127;
        else if(relued<-128) ci_requant=-128;
        else ci_requant=relued;
    end
endfunction
// INT8 有符号截断(模拟 wrap),给随机数用
function automatic integer ci_s8(input integer v); integer t;
    begin t=v&32'hFF; if(t>=128) t=t-256; ci_s8=t; end
endfunction
// ResAdd 后饱和回 INT8
function automatic integer ci_sat8(input integer v);
    begin
        if(CI_RES_RELU && v<0) ci_sat8=0;
        else if(v>127) ci_sat8=127;
        else if(v<-128) ci_sat8=-128;
        else ci_sat8=v;
    end
endfunction

integer ci_act [CI_CHIN][CI_HIN][CI_WIN];          // INT8 激活
integer ci_Wq  [CI_CHOUT][CI_CHIN][CI_KY][CI_KX];  // INT8 权重
integer ci_res [CI_CHOUT][CI_HOUT][CI_WOUT];       // INT8 残差(+CONVINT8_RES)
integer ci_flag = 1;
integer ci_hw, ci_sw, ci_acc;
reg ci_res_mode = 0;

initial begin : CONVINT8_COSIM
    if ($test$plusargs("CONVINT8")) begin
        ci_res_mode = $test$plusargs("CONVINT8_RES");   // 残差档(driver 需 -DCI8_RES_MODE=1)
        wait (rst == 1'b0);
        repeat (50) @(posedge clk);
        $display(ci_res_mode ? "[ci-tb] generating INT8 feature + weights + residual..."
                             : "[ci-tb] generating INT8 feature + INT8 weights...");

        // 1a) 随机 INT8 激活
        for(int ci=0;ci<CI_CHIN;ci++)
          for(int hi=0;hi<CI_HIN;hi++)
            for(int wi_=0;wi_<CI_WIN;wi_++)
                ci_act[ci][hi][wi_] = ci_s8($random);
        // 1b) 随机 INT8 权重(小一点 -8..7,避免累加爆 + 移位后非零)
        for(int co=0;co<CI_CHOUT;co++)
          for(int ci=0;ci<CI_CHIN;ci++)
            for(int ky=0;ky<CI_KY;ky++)
              for(int kx=0;kx<CI_KX;kx++)
                ci_Wq[co][ci][ky][kx] = ci_s8($random)>>>4;

        // 1c) 激活写 DRAM(每 lane 1 字节)
        for(int ci=0;ci<CI_CHIN;ci++)
          for(int hi=0;hi<CI_HIN;hi++)
            for(int wi_=0;wi_<CI_WIN;wi_++)
                ci_put8(ci_feat_addr(hi,wi_,ci), ci_act[ci][hi][wi_][7:0]);

        // 1d) 权重 6 维打包写 DRAM:[cog][cig][ky][kx][tout][tio],每组 Tout 字节(各1字节INT8)
        //  WT_RAD_ON 时改写成内嵌 SECDED 码字:一个 TIN 组的权重压成 5bit/个,
        //    校验位放进腾出的高位。硬件解码后应还原出完全相同的权重(位精确)。
        begin
            int unsigned addr; addr=CI_WT_IN;
            for(int cog=0;cog<CI_CHOUT_DT;cog++)
             for(int cig=0;cig<CI_WT_CHIN_DT_TIN;cig++)
              for(int ky=0;ky<CI_KY;ky++)
               for(int kx=0;kx<CI_KX;kx++)
                for(int tout=0;tout<CI_TOUT;tout++) begin
                 // 先收齐一个 TIN 组(跨 CI_TIN_DT 次 tio),再决定明文还是编码写出
                 automatic int wgrp [0:CI_TIN-1];
                 for(int tio=0;tio<CI_TIN_DT;tio++)
                    for(int lane=0;lane<CI_TOUT;lane++) begin
                        int tin, chout, chin;
                        tin = tio*CI_TOUT + lane;
                        chout = cog*CI_TOUT + tout;
                        chin  = cig*CI_TIN  + tin;
                        wgrp[tin] = (chout<CI_CHOUT && chin<CI_CHIN)
                                    ? ci_Wq[chout][chin][ky][kx] : 0;
                    end
                 ci_put_wt_group(addr, wgrp);
                 addr = addr + CI_TOUT*CI_TIN_DT;
                end
        end

        // 1e) 残差(+CONVINT8_RES):随机 INT8,半载写 DRAM(每通道组 8 个 INT8 在低字节)
        if(ci_res_mode) begin
            for(int co=0;co<CI_CHOUT;co++)
              for(int ho=0;ho<CI_HOUT;ho++)
                for(int wo=0;wo<CI_WOUT;wo++) begin
                    ci_res[co][ho][wo] = ci_s8($random);
                    ci_put8(ci_res_addr(ho,wo,co), ci_res[co][ho][wo][7:0]);
                end
        end

        u_dram.mem[(CI_INPUT_READY - CI_DRAM_BASE)>>2] = CI_MAGIC;
        $display("[ci-tb] input ready, waiting for driver...");
        while (u_dram.mem[(CI_DONE_FLAG - CI_DRAM_BASE)>>2] !== CI_MAGIC)
            repeat (1000) @(posedge clk);
        $display("[ci-tb] driver reports DONE. computing golden + comparing...");
        acc_window_report;

        // 2) golden:INT8 卷积 -> INT32 -> requantize
        for(int co=0;co<CI_CHOUT;co++)
          for(int ho=0;ho<CI_HOUT;ho++)
            for(int wo=0;wo<CI_WOUT;wo++) begin
                ci_acc = 0;
                for(int ky=0;ky<CI_KY;ky++)
                  for(int kx=0;kx<CI_KX;kx++)
                    for(int ci=0;ci<CI_CHIN;ci++) begin
                        int hi, wi_;
                        hi = CI_SY*ho + ky - CI_PY;
                        wi_= CI_SX*wo + kx - CI_PX;
                        if(hi>=0 && hi<CI_HIN && wi_>=0 && wi_<CI_WIN)
                            ci_acc = ci_acc + ci_act[ci][hi][wi_]*ci_Wq[co][ci][ky][kx];
                    end
                ci_sw = ci_requant(ci_acc);
                if(ci_res_mode) ci_sw = ci_sat8(ci_sw + ci_res[co][ho][wo]);   // + INT8 残差,饱和
                ci_hw = $signed(ci_get8(ci_out_addr(ho,wo,co)));   // 读回紧密 INT8
                if(ci_hw !== ci_sw) begin
                    ci_flag = 0;
                    $display("MISMATCH! out[co=%0d h=%0d w=%0d] hw=%0d gold=%0d", co,ho,wo,ci_hw,ci_sw);
                end
                else
                    $display("ok out[co=%0d h=%0d w=%0d] = %0d", co,ho,wo,ci_hw);
            end

        if(ci_flag==1)
            $display("\n=============================\n\t  INT8 CONV PASS (bit-exact)\n=============================");
        else
            $display("\n=============================\n\t  INT8 CONV MISMATCH\n=============================");
        $finish;
    end
end

endmodule

