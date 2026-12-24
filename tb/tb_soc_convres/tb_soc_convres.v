//-----------------------------------------------------------------
// tb_soc_convres.v —— biRISC-V + riscv_soc(全 RTL 外设)的测试平台。
//
//  DUT = biriscv_soc(核 + arb/tap + uart_lite/timer/gpio/spi/irq_ctrl)。
//  外部只接:axi4_ram(DRAM)+ 一个 UART 串行接收器(把真实串行线 uart_tx
//  按 8N1/BIT_DIV(与 uart_lite.v 同值,见下)反序列化成字节打印)。UART 是真 RTL(不是 C++/行为模型),
//  在 uart_tx 线上一位一位移出来,这里像示波器一样解出来。
//
//  plusargs:+IMAGE= +MAX_CYCLES= +TRACE +VCD= +PROGRESS=
//-----------------------------------------------------------------
`timescale 1ns/1ps

module tb_soc_convres;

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
// [Conv 单算子验证] 本台不例化 Matrix,以下 Matrix 调试探针 tie 成常量(仅调试观测,不影响 PASS 判定)
wire        acc_chpool_start_tb = 1'b0;
wire        mreg_req_vld_tb = 1'b0;
wire        mreg_wr_tb      = 1'b0;
wire [8:0]  mreg_addr_tb    = 9'b0;
wire [31:0] mreg_wdata_tb   = 32'b0;
reg sax_aw_seen=0;
wire        sax_awvalid_tb = u_dut.u_soc.u_operator.u_ctrl_xbar.S_AWVALID;
wire        sax_awready_tb = u_dut.u_soc.u_operator.u_ctrl_xbar.S_AWREADY;
wire [31:0] sax_awaddr_tb  = u_dut.u_soc.u_operator.u_ctrl_xbar.S_AWADDR;
// conv 死锁定位探针(tb-only,只在 +PROBE 下打印/计数)
//   这套探针就是查出「ops/conv burst 64 vs mcif_wr_1w 128 错一位」+「xbar M_AWVALID/S_AWREADY 漏
//   wr_any」两个根因的工具(踩坑总账 §9.26)。留着不是装饰:查这类回压死锁的正确姿势是
//   **沿流水线逐级数 vld&&rdy 的成交数、一次把整条链打出来**,而不是盯某一对信号猜。
//   层级引用较深(u_conv.u_top / u_ACTIVATION_TOP / u_data_xbar),改层次名时要跟着改。
reg cr_p1=0, cr_p2=0, cr_p3=0, cr_p4=0, cr_p5=0, cr_p6=0;
reg [31:0] cr_beat=0;
`define CT u_dut.u_soc.u_operator.u_conv.u_top
reg [31:0] c_wtbufwr=0, c_rdwtv=0, c_rdwtr=0, c_rdwths=0;
reg [31:0] c_featv=0, c_featr=0, c_feaths=0, c_b2m=0, c_cacc=0, c_hsf=0;
`define AT `CT.u_activation_top
reg [31:0] c_bnv=0, c_bnr=0, c_rav=0, c_rar=0, c_wdv=0, c_wdr=0, c_wrv=0, c_wrr=0;
`define AC u_dut.u_soc.u_operator
reg [31:0] c_wrhs=0, c_opawv=0, c_opawhs=0, c_bawv=0, c_bawhs=0, c_sawv=0, c_sawhs=0, c_rsp=0;
reg [31:0] c_bwv=0, c_bwhs=0, c_swv=0, c_swhs=0, c_busy=0, c_mwr=0;
reg [31:0] c_opwv=0, c_opwhs=0;
wire cr_wt_start_tb  = u_dut.u_soc.u_operator.u_conv.u_top.fsm_wt_start;
wire cr_wt_done_tb   = u_dut.u_soc.u_operator.u_conv.u_top.fsm_wt_done;
wire cr_dat_start_tb = u_dut.u_soc.u_operator.u_conv.u_top.fsm_dat_start;
wire cr_dat_done_tb  = u_dut.u_soc.u_operator.u_conv.u_top.fsm_dat_done;
wire cr_wt_rq_tb     = u_dut.u_soc.u_operator.u_conv.u_top.dma2mcif_wt_rd_req_vld;
wire cr_dat_rq_tb    = u_dut.u_soc.u_operator.u_conv.u_top.dma2mcif_dat_rd_req_vld;
reg wcsr_aw_seen=0; reg [31:0] wcsr_aw_cnt=0;
wire        wcsr_awvalid_tb = u_dut.u_soc.u_operator.csr_awvalid_i;
wire        wcsr_awready_tb = u_dut.u_soc.u_operator.csr_awready_o;

wire [31:0] wcsr_awaddr_tb  = u_dut.u_soc.u_operator.csr_awaddr_i;
wire        acc_dma_arvalid_tb = u_dut.u_soc.acc_dma_arvalid_w;
wire        acc_dma_arready_tb = u_dut.u_soc.acc_dma_arready_w;
wire [31:0] acc_dma_araddr_tb  = u_dut.u_soc.acc_dma_araddr_w;
wire        acc_dma_rvalid_tb  = u_dut.u_soc.acc_dma_rvalid_w;
wire        acc_dma_rready_tb  = u_dut.u_soc.acc_dma_rready_w;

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
    // conv 死锁定位探针(tb-only):wt/dat 两个 FSM 各自的 start/done + 两条读流的请求
    if (cr_wt_start_tb  && !cr_p1) begin $display("[cr] fsm_wt_start  @cyc %0d", cyc); cr_p1 <= 1'b1; end
    if (cr_wt_done_tb   && !cr_p2) begin $display("[cr] fsm_wt_done   @cyc %0d", cyc); cr_p2 <= 1'b1; end
    if (cr_dat_start_tb && !cr_p3) begin $display("[cr] fsm_dat_start @cyc %0d", cyc); cr_p3 <= 1'b1; end
    if (cr_dat_done_tb  && !cr_p4) begin $display("[cr] fsm_dat_done  @cyc %0d", cyc); cr_p4 <= 1'b1; end
    if (cr_wt_rq_tb     && !cr_p5) begin $display("[cr] wt  rd_req_vld @cyc %0d", cyc); cr_p5 <= 1'b1; end
    if (cr_dat_rq_tb    && !cr_p6) begin $display("[cr] dat rd_req_vld @cyc %0d", cyc); cr_p6 <= 1'b1; end
    // 内部数据通路计数(真计数,不是 seen 标志)
    if (`CT.wr_wt_addr_updt)                          c_wtbufwr <= c_wtbufwr + 1;   // DMA 写权重 BUF
    if (`CT.rd_wt_addr_vld)                           c_rdwtv   <= c_rdwtv   + 1;   // FSM 请求读权重
    if (`CT.rd_wt_addr_rdy)                           c_rdwtr   <= c_rdwtr   + 1;   // BUF 允许
    if (`CT.rd_wt_addr_vld && `CT.rd_wt_addr_rdy)     c_rdwths  <= c_rdwths  + 1;   // 成交
    if (`CT.rd_feature_data_vld)                      c_featv   <= c_featv   + 1;
    if (`CT.rd_feature_data_rdy)                      c_featr   <= c_featr   + 1;
    if (`CT.rd_feature_data_vld && `CT.rd_feature_data_rdy) c_feaths <= c_feaths + 1;
    if (`CT.BUF2MAC_dat_vld)                          c_b2m     <= c_b2m     + 1;   // BUF->MAC
    if (`CT.CACC_dat_out_vld)                         c_cacc    <= c_cacc    + 1;   // MAC 出结果
    if (`CT.hs_fifo_cacc_out_data_out_vld)            c_hsf     <= c_hsf     + 1;   // 写回 FIFO 出
    // 写回链路逐段:找第一个 vld=1 / rdy=0 的边界
    if (`AT.Activation_BN_out_vld)      c_bnv <= c_bnv + 1;
    if (`AT.Activation_BN_out_rdy)      c_bnr <= c_bnr + 1;
    if (`AT.Activation_ResAdd_out_vld)  c_rav <= c_rav + 1;
    if (`AT.Activation_ResAdd_out_rdy)  c_rar <= c_rar + 1;
    if (`AT.pack2wdma_vld)              c_wdv <= c_wdv + 1;
    if (`AT.pack2wdma_rdy)              c_wdr <= c_wdr + 1;
    if (`CT.Activation2mcif_wr_req_vld) c_wrv <= c_wrv + 1;
    if (`CT.Activation2mcif_wr_req_rdy) c_wrr <= c_wrr + 1;
    if (`CT.Activation2mcif_wr_req_vld && `CT.Activation2mcif_wr_req_rdy) c_wrhs <= c_wrhs + 1;
    if (`CT.Activation2mcif_wr_rsp_complete) c_rsp <= c_rsp + 1;
    // AW 通道逐级:算子口 d_*[0] -> resizer 后 b_*[0] -> SoC acc_dma_*
    if (`AC.d_awvalid[0])                        c_opawv  <= c_opawv  + 1;
    if (`AC.d_awvalid[0] && `AC.d_awready[0])    c_opawhs <= c_opawhs + 1;
    if (`AC.d_wvalid[0])                         c_opwv   <= c_opwv   + 1;
    if (`AC.d_wvalid[0] && `AC.d_wready[0])      c_opwhs  <= c_opwhs  + 1;
    if (`AC.b_awvalid[0])                        c_bawv   <= c_bawv   + 1;
    if (`AC.b_awvalid[0] && `AC.b_awready[0])    c_bawhs  <= c_bawhs  + 1;
    if (`AC.b_wvalid[0])                         c_bwv    <= c_bwv    + 1;
    if (`AC.b_wvalid[0] && `AC.b_wready[0])      c_bwhs   <= c_bwhs   + 1;
    if (u_dut.u_soc.acc_dma_wvalid_w)                                  c_swv  <= c_swv  + 1;
    if (u_dut.u_soc.acc_dma_wvalid_w && u_dut.u_soc.acc_dma_wready_w)  c_swhs <= c_swhs + 1;
    if (`AC.u_data_xbar.wr_busy)                 c_busy   <= c_busy   + 1;
    if (`AC.u_data_xbar.M_WREADY)                c_mwr    <= c_mwr    + 1;
    if (u_dut.u_soc.acc_dma_awvalid_w)                                     c_sawv  <= c_sawv  + 1;
    if (u_dut.u_soc.acc_dma_awvalid_w && u_dut.u_soc.acc_dma_awready_w)    c_sawhs <= c_sawhs + 1;
    // 每个 AR 打 addr/len/id;每个 RLAST 打回来的拍数 -> 分清"整笔完成"还是"中途停"
    if (u_dut.u_soc.acc_dma_arvalid_w && u_dut.u_soc.acc_dma_arready_w)
        $display("[cr] AR id=%0d addr=0x%08x len=%0d (=%0d beats) @cyc %0d",
                 u_dut.u_soc.acc_dma_arid_w, u_dut.u_soc.acc_dma_araddr_w,
                 u_dut.u_soc.acc_dma_arlen_w, u_dut.u_soc.acc_dma_arlen_w+1, cyc);
    if (u_dut.u_soc.acc_dma_rvalid_w && u_dut.u_soc.acc_dma_rready_w && u_dut.u_soc.acc_dma_rlast_w)
        $display("[cr] RLAST id=%0d after %0d beats @cyc %0d", u_dut.u_soc.acc_dma_rid_w, cr_beat+1, cyc);
    if (u_dut.u_soc.acc_dma_rvalid_w && u_dut.u_soc.acc_dma_rready_w)
        cr_beat <= u_dut.u_soc.acc_dma_rlast_w ? 32'd0 : cr_beat + 32'd1;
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
        $fwrite(32'h80000002, "[probe] cyc=%0dK intr_edges=%0d intr_hi=%0d  intc_pend=%b intc_en=%b rxrdy=%b uart_intr_o=%b\n",
                cyc>>10, intr_edge_cnt, intr_hi_cnt,
                u_dut.u_soc.u_intc.irq_pending_q, u_dut.u_soc.u_intc.irq_enable_q,
                u_dut.u_soc.u_uart.rx_ready_q, u_dut.u_soc.u_uart.intr_q);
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
        $dumpvars(1, tb_soc_convres);    // 只顶层(配合 --trace-depth);要全层次改 0 并重编 trace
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
            $display("[cr] wtbuf_wr=%0d | rd_wt v=%0d r=%0d hs=%0d | feat v=%0d r=%0d hs=%0d | BUF2MAC=%0d CACC_out=%0d wb_fifo=%0d",
                     c_wtbufwr, c_rdwtv, c_rdwtr, c_rdwths, c_featv, c_featr, c_feaths, c_b2m, c_cacc, c_hsf);
            $display("[cr] WB: BNout v=%0d r=%0d | ResAdd_out v=%0d r=%0d | 2wdma v=%0d r=%0d | wr_req v=%0d r=%0d",
                     c_bnv, c_bnr, c_rav, c_rar, c_wdv, c_wdr, c_wrv, c_wrr);
            $display("[cr] AWchain: wr_req hs=%0d rsp=%0d | op AW v=%0d hs=%0d  W v=%0d hs=%0d | rsz_out AW v=%0d hs=%0d | soc AW v=%0d hs=%0d",
                     c_wrhs, c_rsp, c_opawv, c_opawhs, c_opwv, c_opwhs, c_bawv, c_bawhs, c_sawv, c_sawhs);
            $display("[cr] Wchain: rsz_out W v=%0d hs=%0d | soc W v=%0d hs=%0d | xbar busy_cyc=%0d M_WREADY_cyc=%0d wr_cur=%0d",
                     c_bwv, c_bwhs, c_swv, c_swhs, c_busy, c_mwr, `AC.u_data_xbar.wr_cur);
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
// conv_res co-simulation: FP16 feature * INT4 weight conv, + residual.
//   out[ho][wo][co] = Σ_ky Σ_kx Σ_ci feat[hi][wi][ci]*(signed)Wq[co][ci][ky][kx] + res[ho][wo][co]
// tb fills feature + INT4 weights(6-D packed) + res + golden; driver runs HW.
// 1:1 sim_MVM_conv_res. Small tile: CHin16 CHout8 Win/Hin4 K2 S1 P0 -> Wout/Hout3.
//==================================================================
// 混合档(per-op Tout):conv 核被生成器单独例化为 TOUT=16(.CONV_TOUT(16))、全局宏仍留 8 时,
//   用 +define+CONV_OP_T16 让本 tb 的打包/golden 按 16 来(配 driver -DTOUT=16)。优先级:
//   CONV_OP_T16 > 全局 TOUT_T*。与 tb_soc_conv 同一约定。golden/lane 打包/CSR 全从 CR_TOUT 派生。
`ifdef CONV_OP_T16
localparam CR_TOUT  = 16;
`elsif TOUT_T4
localparam CR_TOUT  = 4;
`elsif TOUT_T16
localparam CR_TOUT  = 16;
`else
localparam CR_TOUT  = 8;
`endif
// CR_TIN 跟随 base_Tin 宏(原写死 16;现镜像 CR_TOUT 随 TOUT_T* 的做法),
//   使 tb 的权重排布+golden 与 RTL 编译档(+define+TIN_T8/16/32)一致。
`ifdef TIN_T8
localparam CR_TIN   = 8;
`elsif TIN_T32
localparam CR_TIN   = 32;
`else
localparam CR_TIN   = 16;
`endif
localparam CR_TIN_DT= ((CR_TIN+CR_TOUT-1)/CR_TOUT);   // base_Tin/Tout 比例(攒笔)
localparam CR_CHIN  = 16;
localparam CR_CHOUT = CR_TOUT;  // CHout 取一整组(=Tout),与驱动一致:Tout=8→8, Tout=16→16
localparam CR_WIN   = 4;
localparam CR_HIN   = 4;
localparam CR_KX = 2, CR_KY = 2, CR_SX = 1, CR_SY = 1, CR_PX = 0, CR_PY = 0;
localparam CR_WOUT = (CR_WIN-CR_KX)/CR_SX+1;          // 3
localparam CR_HOUT = (CR_HIN-CR_KY)/CR_SY+1;          // 3
localparam CR_CHIN_DT  = ((CR_CHIN+CR_TOUT-1)/CR_TOUT);    // 2
localparam CR_CHOUT_DT = ((CR_CHOUT+CR_TOUT-1)/CR_TOUT);   // 1
localparam CR_WT_CHIN_DT_TIN = ((CR_CHIN+CR_TIN-1)/CR_TIN);// 1
localparam CR_WT_DW = 4;
localparam CR_WT_WORDS = ((CR_WT_DW*CR_TOUT + 31)/32);  // 每逻辑权重字占几个 32bit:Tout=8→1, Tout=16→2

localparam [31:0] CR_DRAM_BASE = 32'h8000_0000;
localparam [31:0] CR_DAT_IN  = 32'h8010_0000;
localparam [31:0] CR_WT_IN   = 32'h8030_0000;
localparam [31:0] CR_RES_IN  = 32'h8040_0000;
localparam [31:0] CR_DAT_OUT = 32'h8050_0000;
localparam [31:0] CR_INPUT_READY = 32'h80FF_FF00;
localparam [31:0] CR_DONE_FLAG   = 32'h80FF_FF04;
localparam [31:0] CR_MAGIC        = 32'hCAFE_F00D;

task automatic cr_put16(input [31:0] a, input [15:0] v);
    int unsigned wi; int lo;
    begin wi=(a-CR_DRAM_BASE)>>2; lo=(a&32'h2)?16:0; u_dram.mem[wi][lo +: 16]=v; end
endtask
function automatic [15:0] cr_get16(input [31:0] a);
    int unsigned wi; int lo;
    begin wi=(a-CR_DRAM_BASE)>>2; lo=(a&32'h2)?16:0; cr_get16=u_dram.mem[wi][lo +: 16]; end
endfunction
task automatic cr_put32(input [31:0] a, input [31:0] v);
    begin u_dram.mem[(a-CR_DRAM_BASE)>>2]=v; end
endtask
// feature/res/out: mem[(ch/Tout)*H*W + h*W + w], lane ch%Tout
function automatic [31:0] cr_feat_addr(input int hi, input int wi_, input int ci);
    cr_feat_addr = CR_DAT_IN + ((ci/CR_TOUT)*CR_HIN*CR_WIN + hi*CR_WIN + wi_)*(CR_TOUT*2) + (ci%CR_TOUT)*2;
endfunction
function automatic [31:0] cr_res_addr(input int ho, input int wo, input int co);
    cr_res_addr = CR_RES_IN + ((co/CR_TOUT)*CR_HOUT*CR_WOUT + ho*CR_WOUT + wo)*(CR_TOUT*2) + (co%CR_TOUT)*2;
endfunction
function automatic [31:0] cr_out_addr(input int ho, input int wo, input int co);
    cr_out_addr = CR_DAT_OUT + ((co/CR_TOUT)*CR_HOUT*CR_WOUT + ho*CR_WOUT + wo)*(CR_TOUT*2) + (co%CR_TOUT)*2;
endfunction

// signed INT4 weight, stored in 2D array indexed [chout][chin][ky][kx]
integer cr_Wq[CR_CHOUT][CR_CHIN][CR_KY][CR_KX];
real    cr_feat[CR_HIN][CR_WIN][CR_CHIN];
integer cr_flag = 1;
real    cr_hw, cr_sw, cr_diff, cr_rel, cr_acc;

initial begin : CONVRES_COSIM
    if ($test$plusargs("CONVRES")) begin
        wait (rst == 1'b0);
        repeat (50) @(posedge clk);
        $display("[cr-tb] generating conv feature + INT4 weights + res...");

        // 1a) INT4 weights Wq[co][ci][ky][kx] = ((co+ci*2+ky*3+kx*5)%9)-4  in [-4,4]
        for(int co=0;co<CR_CHOUT;co++)
          for(int ci=0;ci<CR_CHIN;ci++)
            for(int ky=0;ky<CR_KY;ky++)
              for(int kx=0;kx<CR_KX;kx++)
                cr_Wq[co][ci][ky][kx] = ((co+ci*2+ky*3+kx*5)%9)-4;

        // 1b) pack weights (6-D Map_Weight_Tout) -> CR_WT_IN
        //   每逻辑权重字 = CR_WT_DW*CR_TOUT 位:Tout=8→32(一个 32bit 字),Tout=16→64(两个字)。
        //     必须写 CR_WT_WORDS 个连续 32bit 字,否则 lane 8..15 被截(原 bug:都塞进一个 32bit 字 → conv@16 全错)。
        begin
            int unsigned addr; addr=0;
            for(int cog=0;cog<CR_CHOUT_DT;cog++)
             for(int cig=0;cig<CR_WT_CHIN_DT_TIN;cig++)
              for(int ky=0;ky<CR_KY;ky++)
               for(int kx=0;kx<CR_KX;kx++)
                for(int tout=0;tout<CR_TOUT;tout++)
                 for(int tio=0;tio<CR_TIN_DT;tio++) begin
                    bit [31:0] wword [CR_WT_WORDS];
                    for(int i=0;i<CR_WT_WORDS;i++) wword[i]=0;
                    for(int lane=0;lane<CR_TOUT;lane++) begin
                        int tin, chout, chin, w, bitp;
                        tin = tio*CR_TOUT + lane;
                        chout = cog*CR_TOUT + tout;
                        chin  = cig*CR_TIN  + tin;
                        w = (chout<CR_CHOUT && chin<CR_CHIN) ? cr_Wq[chout][chin][ky][kx] : 0;
                        bitp = lane*CR_WT_DW;                       // lane 在逻辑字内起始 bit
                        wword[bitp>>5] |= (w & 32'hF) << (bitp & 5'd31);  // 跨 32bit 字正确落位
                    end
                    for(int i=0;i<CR_WT_WORDS;i++) begin
                        cr_put32(CR_WT_IN + addr*4, wword[i]); addr=addr+1;
                    end
                 end
        end

        // 1c) feature FP16 = ((hi*5+wi*3+ci*7)%16)/32  in [0,0.5)
        for(int hi=0;hi<CR_HIN;hi++)
          for(int wi_=0;wi_<CR_WIN;wi_++)
            for(int ci=0;ci<CR_CHIN;ci++) begin
                real x; bit [15:0] h;
                x = real'(((hi*5+wi_*3+ci*7)%16))/32.0;
                h = sm_real_to_fp16(x);
                cr_put16(cr_feat_addr(hi,wi_,ci), h);
                cr_feat[hi][wi_][ci] = sm_fp16_to_real(h);
            end

        // 1d) residual FP16 = ((ho*3+wo*7+co*5)%16)/16 - 0.4
        for(int ho=0;ho<CR_HOUT;ho++)
          for(int wo=0;wo<CR_WOUT;wo++)
            for(int co=0;co<CR_CHOUT;co++) begin
                real x; bit [15:0] h;
                x = real'(((ho*3+wo*7+co*5)%16))/16.0 - 0.4;
                cr_put16(cr_res_addr(ho,wo,co), sm_real_to_fp16(x));
            end
        // zero output
        for(int ho=0;ho<CR_HOUT;ho++) for(int wo=0;wo<CR_WOUT;wo++) for(int co=0;co<CR_CHOUT;co++)
            cr_put16(cr_out_addr(ho,wo,co), 16'h0000);

        u_dram.mem[(CR_INPUT_READY - CR_DRAM_BASE)>>2] = CR_MAGIC;
        $display("[cr-tb] input ready, waiting for driver...");
        while (u_dram.mem[(CR_DONE_FLAG - CR_DRAM_BASE)>>2] !== CR_MAGIC)
            repeat (1000) @(posedge clk);
        $display("[cr-tb] driver reports DONE. computing golden + comparing...");

        // 2) golden conv + res
        for(int ho=0;ho<CR_HOUT;ho++)
          for(int wo=0;wo<CR_WOUT;wo++)
            for(int co=0;co<CR_CHOUT;co++) begin
                cr_acc = 0;
                for(int ky=0;ky<CR_KY;ky++)
                  for(int kx=0;kx<CR_KX;kx++)
                    for(int ci=0;ci<CR_CHIN;ci++) begin
                        int hi, wi_;
                        hi = CR_SY*ho + ky - CR_PY;
                        wi_= CR_SX*wo + kx - CR_PX;
                        if(hi>=0 && hi<CR_HIN && wi_>=0 && wi_<CR_WIN)
                            cr_acc = cr_acc + cr_feat[hi][wi_][ci]*real'(cr_Wq[co][ci][ky][kx]);
                    end
                cr_acc = cr_acc + sm_fp16_to_real(cr_get16(cr_res_addr(ho,wo,co)));   // + residual
                cr_sw = sm_fp16_to_real(sm_real_to_fp16(cr_acc));
                cr_hw = sm_fp16_to_real(cr_get16(cr_out_addr(ho,wo,co)));
                cr_diff = cr_hw - cr_sw;
                cr_rel  = cr_diff/(cr_sw+0.000001);
                if(((cr_rel>0.03)||(cr_rel<-0.03)) && ((cr_diff>0.03)||(cr_diff<-0.03))) begin
                    cr_flag = 0;
                    $display("large error! dat_out_hardware[H %0d][W %0d][CH %0d]=%10f, \t dat_out_software=%10f, \t relative_error=%10f",
                             ho,wo,co,cr_hw,cr_sw,cr_rel);
                end
                else
                    $display("small error! dat_out_hardware[H %0d][W %0d][CH %0d]=%10f, \t dat_out_software=%10f, \t relative_error=%10f",
                             ho,wo,co,cr_hw,cr_sw,cr_rel);
            end

        if(cr_flag==1)
            $display("\n=============================\n\t  result small error\n=============================");
        else
            $display("\n=============================\n\t  result mismatch   \n=============================");
        $finish;
    end
end

endmodule

