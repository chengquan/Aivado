`timescale 1ns/1ps
//=================================================================
// tb_pool_lean —— 池化算子(ops/pool)的整算子对拍:壳 pool_shell(AXI-Lite 寄存器口 + AXI4 master)+ 行为级 DRAM。
//   寄存器值、DRAM 里的输入特征图、期望的输出都来自 Lean(i8ref pool-vectors 写的 pool_ops.txt)。
//   期望值是 formal/AivadoFormal/Pool.lean 的 plPix:按硬件的切块(宽度 tile / 高度 tile)、读地址、两级归约、
//   avg 的乘和取位算出来的每一个输出字节。
//
//   +ops 给的文件(十六进制,空白分隔;Lean 写的是旧编号的「寄存器号 值」对,run_pool.sh / run_dw.sh 先用 csr_legacy.py 翻成下面的格式):
//       <op 个数>
//       每个 op:  <写的个数>  然后每项 <字节偏移> <值>  然后 <CTRL 字>   (按给的次序写,再写 CTRL 起跑,轮询 STATUS.done;
//                                                                     布局见 docs/csr/pool_csr.md / dw_csr.md)
//                 <写 DRAM 的字节数>  然后每项 <字节偏移> <值>   (偏移 = 地址 − 0x80000000)
//                 <期望输出的字节数>  然后每项 <字节偏移> <值>
//   op 一个接一个跑,不复位;某个 op 超时之后复位一次再跑下一个(免得后面的 op 全被它带坏)。
//
//   每拍并行通道数 TOUT 由编译宏 POOL_T8 / POOL_T16 / POOL_T32 选(和 RTL 的 `POOL_Tout 是同一个宏),DRAM 数据口宽 8·TOUT。
//
//   行为级 DRAM(本文件第 2 节)和 tb/common/axi4_ram_wide.v 不一样的地方 —— 为了能走到「读数据紧跟着上一个 burst」:
//     · AR 可以排队(最多 16 条),不用等上一个 burst 的数据发完;
//     · +rgap=<n>  两个读 burst 之间至少空 n 拍(默认 1,和 axi4_ram_wide 最快的情形一样;0 = 可以一拍不空地接上);
//     · +rlat=<n>  AR 握手到第一拍读数据至少 n 拍(默认 1);
//     · +stallr=<0..127> / +stallw=<0..127>  读数据 / 写数据通道每拍停顿的概率(/128);+stall=<n> 同时设两个;+seed=<n>。
//     · +wsl=<len> +wsp=<period>  写数据通道每 period 拍里连着停 len 拍(量「要停多久才出事」用);
//     · +arstall=<0..127> / +awstall=<0..127>  ARREADY / AWREADY 每拍为 0 的概率(/128);+blat=<n>  写完一个 burst 之后至少 n 拍才给 BVALID。
//     · +blatf=<文件> / +rlatf=<文件>:每笔写的响应延迟 / 每笔读的延迟不再是固定值,而是从文件里的 256 个数(十六进制,
//       每行一个,单位同 +blat / +rlat)里随机取一个 —— 用来把板上量到的延迟分布放回仿真(文件由 formal/cosim/lat_table.py 从计数器的直方图生成)。
//       +seed=<n> 换随机序列。给了文件时 +blat / +rlat 不起作用。
//     · +serial=1:读和写在 DRAM 里排一条队(板上的 DDR 控制器前面是一个一次只放一笔的跨时钟 FIFO,读写互相等):
//       一笔写的数据收齐之后算「就绪」,一笔读在 AR 握手时算「就绪」,先就绪的先做 —— 读 burst 在途时后就绪的写不回 B,
//       写还没回 B 时后就绪的读不开始。+blat / +rlat 是没有别人挡着时的延迟。这是照板上量到的现象做的近似,不是 DDR 控制器的模型。
//   编译宏 POOL_ARB:在被测设计和 DRAM 之间夹上 src/soc/axi_arb_wide.v(见第 1 节)。
//   其它运行参数:+ops=<文件> +maxpolls=<n> +maxshow=<n> +gap=<n>。
//   编译宏 LEAN_POOL_MON 例化监视器 lean_pool_monitor.v。跑法:formal/cosim/run_pool.sh。
//   编译宏 LEAN_DUT_DW:同一个台拿来跑深度可分卷积的壳 dw_shell(见第 1 节),监视器是 lean_dw_monitor.v(LEAN_DW_MON),跑法 formal/cosim/run_dw.sh;
//   判据行里的名字用 +name=<名字> 换(默认 pool)。
//=================================================================
module tb_pool_lean;
`ifdef POOL_T32
    localparam integer T = 32;
`elsif POOL_T8
    localparam integer T = 8;
`else
    localparam integer T = 16;
`endif
    localparam integer DW = 8 * T;
    localparam [31:0]  MEM_BASE = 32'h8000_0000;
    localparam integer MEM_BYTES = 8 * 1024 * 1024;

    reg clk = 0, rst_n = 0;
    always #5 clk = ~clk;

    //=== 1. 被测设计 ==============================================
    reg         s_awvalid = 0; reg [31:0] s_awaddr = 0; reg s_wvalid = 0; reg [31:0] s_wdata = 0;
    reg         s_arvalid = 0; reg [31:0] s_araddr = 0;
    wire        s_awready, s_wready, s_bvalid, s_arready, s_rvalid;
    wire [31:0] s_rdata;

    wire [3:0]      m_awid, m_arid;  wire [31:0] m_awaddr, m_araddr;  wire [7:0] m_awlen, m_arlen;
    wire            m_awvalid, m_wvalid, m_wlast, m_bready, m_arvalid, m_rready;
    wire [DW-1:0]   m_wdata;
    wire [DW/8-1:0] m_wstrb;
    reg             m_awready = 0, m_wready = 0, m_bvalid = 0, m_arready = 0, m_rvalid = 0;
    reg  [DW-1:0]   m_rdata = 0;
    reg  [3:0]      m_rid = 0;
    reg             m_rlast = 0;

    // 被测设计一侧的总线(d_*);不夹仲裁器时与 DRAM 一侧(m_*)直连
    wire [3:0]      d_awid, d_arid, d_rid;  wire [31:0] d_awaddr, d_araddr;  wire [7:0] d_awlen, d_arlen;
    wire            d_awvalid, d_awready, d_wvalid, d_wready, d_wlast, d_bvalid, d_bready;
    wire            d_arvalid, d_arready, d_rvalid, d_rready, d_rlast;
    wire [DW-1:0]   d_wdata, d_rdata;
    wire [1:0]      d_bresp, d_rresp, m_bresp, m_rresp;   // 读 / 写响应码(DRAM 模型注入出错时非 0)
    wire [DW/8-1:0] d_wstrb;

    // 编译宏 LEAN_DUT_DW:被测设计换成深度可分卷积的壳 dw_shell(ops/dw;端口形状与 pool_shell 相同,寄存器口的时序不同,
    //   本台的读写任务两种都能用)。这时每拍通道数 T 仍由 POOL_T* 选,向量由 i8ref dw-vectors 生成(dw_ops.txt,格式相同)。
`ifdef LEAN_DUT_DW
    dw_shell #(.M_AXI_ID_WIDTH(4), .M_AXI_DATA_WIDTH(DW)) dut (
`else
    pool_shell #(.M_AXI_ID_WIDTH(4), .POOL_TOUT(T), .M_AXI_DATA_WIDTH(DW)) dut (
`endif
        .clk(clk), .rst_n(rst_n),
        .S_AXI_AWVALID(s_awvalid), .S_AXI_AWREADY(s_awready), .S_AXI_AWADDR(s_awaddr),
        .S_AXI_WDATA(s_wdata), .S_AXI_WVALID(s_wvalid), .S_AXI_WREADY(s_wready), .S_AXI_WSTRB(4'hF),
        .S_AXI_BRESP(), .S_AXI_BVALID(s_bvalid), .S_AXI_BREADY(1'b1),
        .S_AXI_ARVALID(s_arvalid), .S_AXI_ARREADY(s_arready), .S_AXI_ARADDR(s_araddr),
        .S_AXI_RDATA(s_rdata), .S_AXI_RRESP(), .S_AXI_RVALID(s_rvalid), .S_AXI_RREADY(1'b1),
        .M_AXI_AWID(d_awid), .M_AXI_AWADDR(d_awaddr), .M_AXI_AWLEN(d_awlen), .M_AXI_AWSIZE(), .M_AXI_AWBURST(),
        .M_AXI_AWLOCK(), .M_AXI_AWCACHE(), .M_AXI_AWPROT(), .M_AXI_AWQOS(),
        .M_AXI_AWVALID(d_awvalid), .M_AXI_AWREADY(d_awready),
        .M_AXI_WDATA(d_wdata), .M_AXI_WSTRB(d_wstrb), .M_AXI_WLAST(d_wlast), .M_AXI_WVALID(d_wvalid), .M_AXI_WREADY(d_wready),
        .M_AXI_BID(4'd1), .M_AXI_BRESP(d_bresp), .M_AXI_BVALID(d_bvalid), .M_AXI_BREADY(d_bready),
        .M_AXI_ARID(d_arid), .M_AXI_ARADDR(d_araddr), .M_AXI_ARLEN(d_arlen), .M_AXI_ARSIZE(), .M_AXI_ARBURST(),
        .M_AXI_ARLOCK(), .M_AXI_ARCACHE(), .M_AXI_ARPROT(), .M_AXI_ARQOS(),
        .M_AXI_ARVALID(d_arvalid), .M_AXI_ARREADY(d_arready),
        .M_AXI_RID(d_rid), .M_AXI_RDATA(d_rdata), .M_AXI_RRESP(d_rresp), .M_AXI_RLAST(d_rlast),
        .M_AXI_RVALID(d_rvalid), .M_AXI_RREADY(d_rready),
        .done_o()
    );

`ifdef POOL_ARB
    // 可选:在被测设计和 DRAM 之间夹上 SoC 里的宽位仲裁器 src/soc/axi_arb_wide.v(加速器接 inport1,CPU 那一口空着)。
    //   不定义 ARB_MULTI_OUTSTANDING 时它一次只放一笔读(CNN 的 bit 用的档);定义了就允许两笔读同时在途(LLM 的 bit 用的档)。
    axi_arb_wide #(.ID_WIDTH(4), .DATA_WIDTH(DW)) u_arb (
        .clk_i(clk), .rst_i(~rst_n),
        .in0_awvalid_i(1'b0), .in0_awaddr_i(32'b0), .in0_awid_i(4'b0), .in0_awlen_i(8'b0), .in0_awburst_i(2'b01), .in0_awready_o(),
        .in0_wvalid_i(1'b0), .in0_wdata_i({DW{1'b0}}), .in0_wstrb_i({(DW/8){1'b0}}), .in0_wlast_i(1'b0), .in0_wready_o(),
        .in0_bvalid_o(), .in0_bresp_o(), .in0_bid_o(), .in0_bready_i(1'b1),
        .in0_arvalid_i(1'b0), .in0_araddr_i(32'b0), .in0_arid_i(4'b0), .in0_arlen_i(8'b0), .in0_arburst_i(2'b01), .in0_arready_o(),
        .in0_rvalid_o(), .in0_rdata_o(), .in0_rresp_o(), .in0_rid_o(), .in0_rlast_o(), .in0_rready_i(1'b1),
        .in1_awvalid_i(d_awvalid), .in1_awaddr_i(d_awaddr), .in1_awid_i(d_awid), .in1_awlen_i(d_awlen), .in1_awburst_i(2'b01), .in1_awready_o(d_awready),
        .in1_wvalid_i(d_wvalid), .in1_wdata_i(d_wdata), .in1_wstrb_i(d_wstrb), .in1_wlast_i(d_wlast), .in1_wready_o(d_wready),
        .in1_bvalid_o(d_bvalid), .in1_bresp_o(d_bresp), .in1_bid_o(), .in1_bready_i(d_bready),
        .in1_arvalid_i(d_arvalid), .in1_araddr_i(d_araddr), .in1_arid_i(d_arid), .in1_arlen_i(d_arlen), .in1_arburst_i(2'b01), .in1_arready_o(d_arready),
        .in1_rvalid_o(d_rvalid), .in1_rdata_o(d_rdata), .in1_rresp_o(d_rresp), .in1_rid_o(d_rid), .in1_rlast_o(d_rlast), .in1_rready_i(d_rready),
        .out_awvalid_o(m_awvalid), .out_awaddr_o(m_awaddr), .out_awid_o(m_awid), .out_awlen_o(m_awlen), .out_awburst_o(), .out_awready_i(m_awready),
        .out_wvalid_o(m_wvalid), .out_wdata_o(m_wdata), .out_wstrb_o(m_wstrb), .out_wlast_o(m_wlast), .out_wready_i(m_wready),
        .out_bvalid_i(m_bvalid), .out_bresp_i(m_bresp), .out_bid_i(4'd1), .out_bready_o(m_bready),
        .out_arvalid_o(m_arvalid), .out_araddr_o(m_araddr), .out_arid_o(m_arid), .out_arlen_o(m_arlen), .out_arburst_o(), .out_arready_i(m_arready),
        .out_rvalid_i(m_rvalid), .out_rdata_i(m_rdata), .out_rresp_i(m_rresp), .out_rid_i(m_rid), .out_rlast_i(m_rlast), .out_rready_o(m_rready)
    );
`else
    assign m_awid = d_awid; assign m_awaddr = d_awaddr; assign m_awlen = d_awlen; assign m_awvalid = d_awvalid; assign d_awready = m_awready;
    assign m_wdata = d_wdata; assign m_wstrb = d_wstrb; assign m_wlast = d_wlast; assign m_wvalid = d_wvalid; assign d_wready = m_wready;
    assign d_bvalid = m_bvalid; assign m_bready = d_bready; assign d_bresp = m_bresp; assign d_rresp = m_rresp;
    assign m_arid = d_arid; assign m_araddr = d_araddr; assign m_arlen = d_arlen; assign m_arvalid = d_arvalid; assign d_arready = m_arready;
    assign d_rid = m_rid; assign d_rdata = m_rdata; assign d_rlast = m_rlast; assign d_rvalid = m_rvalid; assign m_rready = d_rready;
`endif


    // 响应出错注入(STATUS.berr 的对拍用;缺省 0 = 不注入):+rerr_beat=N 第 N 次读数据握手(从 1 数)回 SLVERR,
    //   +berr_resp=N 第 N 次写响应握手回 SLVERR。数据本身照常,只是响应码。
    integer inj_rerr_beat, inj_berr_resp, inj_r_n, inj_b_n;
    initial begin
        if (!$value$plusargs("rerr_beat=%d", inj_rerr_beat)) inj_rerr_beat = 0;
        if (!$value$plusargs("berr_resp=%d", inj_berr_resp)) inj_berr_resp = 0;
        inj_r_n = 0; inj_b_n = 0;
    end
    always @(posedge clk) begin
        if (m_rvalid && m_rready) inj_r_n = inj_r_n + 1;
        if (m_bvalid && m_bready) inj_b_n = inj_b_n + 1;
    end
    assign m_rresp = (inj_rerr_beat != 0 && inj_r_n + 1 == inj_rerr_beat) ? 2'b10 : 2'b00;
    assign m_bresp = (inj_berr_resp != 0 && inj_b_n + 1 == inj_berr_resp) ? 2'b10 : 2'b00;

    //=== 2. 行为级 DRAM ===========================================
    //   所有给被测设计的信号都是寄存器,在时钟下降沿更新(被测设计在上升沿采样,不抢先后)。
    //   握手在上升沿那一刻记下来(ev_*:这时被测设计的输出还是沿之前的值),紧接着的下降沿再结算。
    reg [7:0] mem [0:MEM_BYTES-1];

    integer rgap, rlat, stall_r_lvl, stall_w_lvl, stall_seed, wsl, wsp, arstall, awstall, blat; integer awlock = 0;
    reg [31:0] lfsr2;
    integer b_t [0:63]; integer b_wp = 0, b_rp = 0;
    // 按分布取延迟(+blatf / +rlatf):每笔写 / 每笔读各自的延迟,进队时定下来
    reg [15:0] blat_tab [0:255]; reg [15:0] rlat_tab [0:255]; integer use_btab = 0, use_rtab = 0; integer serial = 0;
    integer b_l [0:63];
    reg [31:0] lfsr3; integer k3_;
    reg [8*400-1:0] latfile;
    function [7:0] rnd8; input dummy; begin
        for (k3_ = 0; k3_ < 11; k3_ = k3_ + 1) lfsr3 = {lfsr3[30:0], lfsr3[31] ^ lfsr3[21] ^ lfsr3[1] ^ lfsr3[0]};
        rnd8 = lfsr3[9:2];
    end endfunction
    reg [31:0] lfsr;
    integer k_;
    task lfsr_step; begin
        for (k_ = 0; k_ < 14; k_ = k_ + 1) lfsr = {lfsr[30:0], lfsr[31] ^ lfsr[21] ^ lfsr[1] ^ lfsr[0]};
    end endtask

    // 读:AR 队列
    localparam integer QN = 16;
    reg [31:0] arq_addr [0:QN-1]; reg [7:0] arq_len [0:QN-1]; reg [3:0] arq_id [0:QN-1]; integer arq_t [0:QN-1]; integer arq_l [0:QN-1];
    integer arq_wp = 0, arq_rp = 0, arq_n = 0;
    integer cyc = 0;

    // +axitrace=<文件>(B5c 加):被测设计 AXI 主口(d_*)每一次握手按周期写一行(AR / R / AW / W / B,带周期号、地址、拍数、数据,
    //   不带 ID),重构前后各跑一遍、逐字节比文件 = 对 DRAM 的行为逐拍相同(ID 的变化不在比的范围里)。
    integer axitrace_fd = 0, axitrace_cyc = 0;
    reg [1023:0] axitrace_name;
    initial if ($value$plusargs("axitrace=%s", axitrace_name)) axitrace_fd = $fopen(axitrace_name, "w");
    always @(posedge clk) if (axitrace_fd != 0) begin
        axitrace_cyc <= axitrace_cyc + 1;
        if (d_arvalid && d_arready) $fwrite(axitrace_fd, "%0d AR %h %0d\n", axitrace_cyc, d_araddr, d_arlen);
        if (d_rvalid  && d_rready)  $fwrite(axitrace_fd, "%0d R %0d %h\n",  axitrace_cyc, d_rlast, d_rdata);
        if (d_awvalid && d_awready) $fwrite(axitrace_fd, "%0d AW %h %0d\n", axitrace_cyc, d_awaddr, d_awlen);
        if (d_wvalid  && d_wready)  $fwrite(axitrace_fd, "%0d W %0d %h %h\n", axitrace_cyc, d_wlast, d_wstrb, d_wdata);
        if (d_bvalid  && d_bready)  $fwrite(axitrace_fd, "%0d B\n", axitrace_cyc);
    end
    reg        r_act = 0;            // 正在发一个读 burst
    reg [31:0] r_addr = 0; reg [7:0] r_left = 0; reg [3:0] r_id = 0;
    integer    r_idle = 1000;        // 上一个 burst 的最后一拍之后已经空了几拍
    integer    nb2b = 0;             // 第一拍紧跟着上一个 burst 最后一拍的次数
    reg        last_was_rlast = 0;

    // 写:AW 队列
    reg [31:0] awq_addr [0:QN-1]; reg [7:0] awq_len [0:QN-1];
    integer awq_wp = 0, awq_rp = 0, awq_n = 0;
    reg [31:0] w_addr = 0; reg w_act = 0;
    integer    b_pend = 0;
    integer    bi_;

    reg ev_ar = 0, ev_r = 0, ev_aw = 0, ev_w = 0, ev_wlast = 0, ev_b = 0;
    reg [31:0] ev_araddr = 0, ev_awaddr = 0; reg [7:0] ev_arlen = 0, ev_awlen = 0; reg [3:0] ev_arid = 0;
    reg [DW-1:0] ev_wdata = 0; reg [DW/8-1:0] ev_wstrb = 0;
    always @(posedge clk) begin
        ev_ar = m_arvalid && m_arready; ev_araddr = m_araddr; ev_arlen = m_arlen; ev_arid = m_arid;
        ev_r  = m_rvalid && m_rready;
        ev_aw = m_awvalid && m_awready; ev_awaddr = m_awaddr; ev_awlen = m_awlen;
        ev_w  = m_wvalid && m_wready; ev_wdata = m_wdata; ev_wstrb = m_wstrb; ev_wlast = m_wlast;
        ev_b  = m_bvalid && m_bready;
    end

    task ram_reset; begin
        arq_wp = 0; arq_rp = 0; arq_n = 0; r_act = 0; r_idle = 1000; last_was_rlast = 0;
        awq_wp = 0; awq_rp = 0; awq_n = 0; w_act = 0; b_pend = 0; b_wp = 0; b_rp = 0;
        m_awready = 0; m_wready = 0; m_bvalid = 0; m_arready = 0; m_rvalid = 0; m_rlast = 0;
    end endtask

    always @(negedge clk) begin
        if (!rst_n) ram_reset;
        else begin
            cyc = cyc + 1;
            // ---- 结算上一个上升沿的握手 ----
            if (ev_ar) begin
                arq_addr[arq_wp] = ev_araddr; arq_len[arq_wp] = ev_arlen; arq_id[arq_wp] = ev_arid; arq_t[arq_wp] = cyc;
                arq_l[arq_wp] = (use_rtab != 0) ? {16'd0, rlat_tab[rnd8(1'b0)]} : rlat;
                arq_wp = (arq_wp + 1) % QN; arq_n = arq_n + 1;
            end
            last_was_rlast = 0;
            if (ev_r) begin
                if (r_left == 0) begin r_act = 0; r_idle = 0; last_was_rlast = 1; end
                else begin r_addr = r_addr + T; r_left = r_left - 1; end
            end else if (!r_act) r_idle = r_idle + 1;
            if (ev_aw) begin
                awq_addr[awq_wp] = ev_awaddr; awq_len[awq_wp] = ev_awlen;
                awq_wp = (awq_wp + 1) % QN; awq_n = awq_n + 1;
            end
            if (ev_w) begin
                for (bi_ = 0; bi_ < T; bi_ = bi_ + 1)
                    if (ev_wstrb[bi_]) mem[w_addr - MEM_BASE + bi_] = ev_wdata[8*bi_ +: 8];
                w_addr = w_addr + T;
                if (ev_wlast) begin
                    w_act = 0; b_pend = b_pend + 1; b_t[b_wp] = cyc;
                    b_l[b_wp] = (use_btab != 0) ? {16'd0, blat_tab[rnd8(1'b0)]} : blat;
                    b_wp = (b_wp + 1) % 64;
                end
            end
            if (ev_b) begin b_pend = b_pend - 1; b_rp = (b_rp + 1) % 64; end
            // ---- 下一拍给什么 ----
            if (!r_act && arq_n > 0 && (cyc - arq_t[arq_rp]) >= arq_l[arq_rp] - 1 /* AR 握手在上一个上升沿 */ && r_idle >= rgap
                && (serial == 0 || b_pend == 0 || arq_t[arq_rp] < b_t[b_rp])) begin
                r_act = 1; r_addr = arq_addr[arq_rp]; r_left = arq_len[arq_rp]; r_id = arq_id[arq_rp];
                arq_rp = (arq_rp + 1) % QN; arq_n = arq_n - 1;
                if (last_was_rlast) nb2b = nb2b + 1;
            end
            if (!w_act && awq_n > 0) begin
                w_act = 1; w_addr = awq_addr[awq_rp];
                awq_rp = (awq_rp + 1) % QN; awq_n = awq_n - 1;
            end
            lfsr_step;
            for (k_ = 0; k_ < 14; k_ = k_ + 1) lfsr2 = {lfsr2[30:0], lfsr2[31] ^ lfsr2[21] ^ lfsr2[1] ^ lfsr2[0]};
            m_arready = (arq_n < QN) && !({25'd0, lfsr2[6:0]} < arstall);
            m_awready = (awq_n < QN) && !({25'd0, lfsr2[13:7]} < awstall) && !(awlock != 0 && (w_act || awq_n > 0));
            m_rvalid  = r_act && !(lfsr[6:0] < stall_r_lvl[6:0]);
            m_rid     = r_id;
            m_rlast   = (r_left == 0);
            if (r_act) for (bi_ = 0; bi_ < T; bi_ = bi_ + 1) m_rdata[8*bi_ +: 8] = mem[r_addr - MEM_BASE + bi_];
            m_wready  = w_act && !(lfsr[13:7] < stall_w_lvl[6:0]) && !(wsp > 0 && (cyc % wsp) < wsl);
            m_bvalid  = (b_pend > 0) && (cyc - b_t[b_rp]) >= b_l[b_rp]
                        && (serial == 0 || (!r_act && (arq_n == 0 || arq_t[arq_rp] >= b_t[b_rp])));
        end
    end

    lean_axi_check #(.BB(T), .DW(DW), .NAME("dram")) u_chk (
        .clk(clk), .rst_n(rst_n),
        .arvalid(m_arvalid), .arready(m_arready), .araddr(m_araddr), .arlen(m_arlen), .rvalid(m_rvalid), .rready(m_rready), .rlast(m_rlast),
        .awvalid(m_awvalid), .awready(m_awready), .awaddr(m_awaddr), .awlen(m_awlen),
        .wvalid(m_wvalid), .wready(m_wready), .wlast(m_wlast), .wdata(m_wdata), .bvalid(m_bvalid), .bready(m_bready));

`ifdef LEAN_POOL_MON
    lean_pool_monitor u_pmon (.clk(clk), .rst_n(rst_n));
`endif
`ifdef LEAN_DW_MON
    lean_dw_monitor u_dmon (.clk(clk), .rst_n(rst_n));
`endif

    //=== 3. 寄存器口(下降沿驱动和采样)==========================
    task csr_wr; input [31:0] off; input [31:0] data; begin
        @(negedge clk);
        s_awaddr = off; s_wdata = data; s_awvalid = 1; s_wvalid = 1;
        #1;
        while (!(s_awready && s_wready)) begin @(negedge clk); #1; end
        @(negedge clk);
        s_awvalid = 0; s_wvalid = 0;
        while (!s_bvalid) @(negedge clk);
        @(negedge clk);
    end endtask

    task csr_rd; input [31:0] off; output [31:0] data; begin
        @(negedge clk);
        s_araddr = off; s_arvalid = 1;
        #1;
        while (!s_arready) begin @(negedge clk); #1; end
        @(negedge clk);
        s_arvalid = 0;
        while (!s_rvalid) @(negedge clk);
        data = s_rdata;
        @(negedge clk);
    end endtask

    //=== 4. 主流程 ================================================
    localparam integer MAXEXP = 1048576;
    reg [31:0] exp_off [0:MAXEXP-1];
    reg [7:0]  exp_val [0:MAXEXP-1];
    reg [8*600-1:0] opsfile;
    reg [8*16-1:0]  label;
    integer fd, r, nops, k, i, n, nreg, polls, done, bad, total, totbad, hung, gap, maxpolls, maxshow, stall_both;
    integer expect_berr, nberr;   // +expect_berr=1:注入了一次响应出错,要恰好一个 op 的 STATUS.berr 为 1;缺省要 0 个
    reg [31:0] w, idx, rb, ctrl;
    reg [7:0]  got;

    initial begin
        if (!$value$plusargs("ops=%s", opsfile)) begin $display("usage: +ops=<pool_ops.txt>"); $finish; end
        fd = $fopen(opsfile, "r");
        if (fd == 0) begin $display("cannot open %0s", opsfile); $finish; end
        if (!$value$plusargs("name=%s", label)) label = "pool";
        if (!$value$plusargs("gap=%d", gap)) gap = 20;
        if (!$value$plusargs("maxpolls=%d", maxpolls)) maxpolls = 60000;
        if (!$value$plusargs("expect_berr=%d", expect_berr)) expect_berr = 0;
        nberr = 0;
        if (!$value$plusargs("maxshow=%d", maxshow)) maxshow = 6;
        if (!$value$plusargs("rgap=%d", rgap)) rgap = 1;
        if (!$value$plusargs("rlat=%d", rlat)) rlat = 1;
        if (!$value$plusargs("stall=%d", stall_both)) stall_both = 0;
        if (!$value$plusargs("stallr=%d", stall_r_lvl)) stall_r_lvl = stall_both;
        if (!$value$plusargs("stallw=%d", stall_w_lvl)) stall_w_lvl = stall_both;
        if (!$value$plusargs("seed=%d", stall_seed)) stall_seed = 1;
        if (!$value$plusargs("arstall=%d", arstall)) arstall = 0;
        if (!$value$plusargs("awstall=%d", awstall)) awstall = 0;
        if (!$value$plusargs("awlock=%d", awlock)) awlock = 0;   // 1 = 一次只收一笔写的 AW(像顶层汇流模块的写锁定那样)
        if (!$value$plusargs("blat=%d", blat)) blat = 0;
        if (!$value$plusargs("serial=%d", serial)) serial = 0;
        if ($value$plusargs("blatf=%s", latfile)) begin $readmemh(latfile, blat_tab); use_btab = 1; end
        if ($value$plusargs("rlatf=%s", latfile)) begin $readmemh(latfile, rlat_tab); use_rtab = 1; end
        lfsr2 = 32'h2468_ace1 ^ (stall_seed * 32'h9E37_79B9); if (lfsr2 == 0) lfsr2 = 32'h1;
        lfsr3 = 32'h0f1e_2d3c ^ (stall_seed * 32'h85EB_CA6B); if (lfsr3 == 0) lfsr3 = 32'h1;
        if (!$value$plusargs("wsl=%d", wsl)) wsl = 0;
        if (!$value$plusargs("wsp=%d", wsp)) wsp = 0;
        lfsr = 32'h1234_5678 ^ (stall_seed * 32'h9E37_79B9);
        if (lfsr == 0) lfsr = 32'h1;
        repeat (20) @(posedge clk); rst_n = 1; repeat (10) @(posedge clk);
        total = 0; totbad = 0; hung = 0;
        r = $fscanf(fd, "%h", nops);
        for (k = 0; k < nops; k = k + 1) begin
            r = $fscanf(fd, "%h", nreg);
            for (i = 0; i < nreg; i = i + 1) begin
                r = $fscanf(fd, "%h", idx); r = $fscanf(fd, "%h", w);
                csr_wr(idx, w);
            end
            r = $fscanf(fd, "%h", ctrl);
            r = $fscanf(fd, "%h", n);
            for (i = 0; i < n; i = i + 1) begin
                r = $fscanf(fd, "%h", idx); r = $fscanf(fd, "%h", w);
                mem[idx] = w[7:0];
            end
            r = $fscanf(fd, "%h", n);
            if (n > MAXEXP) begin $display("too many expected values"); $finish; end
            for (i = 0; i < n; i = i + 1) begin
                r = $fscanf(fd, "%h", idx); r = $fscanf(fd, "%h", w);
                exp_off[i] = idx; exp_val[i] = w[7:0];
                mem[idx] = 8'h5a ^ i[7:0];             // 先填成一个不会碰巧相等的值(下面比的时候 5a 异或序号 ≠ 期望值的才算数)
                if (mem[idx] == w[7:0]) mem[idx] = ~w[7:0];
            end
            csr_wr(32'h00, ctrl);                                   // CTRL:start | 子功能 << 4
            polls = 0; done = 0; rb = 0;
            //   STATUS:bit0 done、bit1 err、bit2 busy;起跑检查不过时只置 err、busy = 0,不会有 done,当场算超时
            while (!done && polls < maxpolls && !(rb[1] && !rb[2])) begin csr_rd(32'h04, rb); done = rb[0]; polls = polls + 1; end
            repeat (20) @(posedge clk);
            csr_rd(32'h04, rb);                 // done 之后再读一次:写响应可能晚几拍才回来
            if (rb[3]) begin nberr = nberr + 1; $display("lean_pool: op %0d STATUS.berr = 1 (STATUS=%h)", k, rb); end
            bad = 0;
            for (i = 0; i < n; i = i + 1) begin
                got = mem[exp_off[i]];
                if (got !== exp_val[i]) begin
                    bad = bad + 1;
                    if (bad <= maxshow)
                        $display("POOL MISMATCH op %0d item %0d (pixel %0d lane %0d): rtl=%02h lean=%02h", k, i, i / T, i % T, got, exp_val[i]);
                end
            end
            $display("lean_pool: op %0d: %0d outputs, %0d mismatches, %0d polls%0s", k, n, bad, polls, done ? "" : "  TIMEOUT waiting for done");
            total = total + n; totbad = totbad + bad;
            if (!done) begin
                hung = hung + 1;
                @(negedge clk); rst_n = 0; repeat (8) @(negedge clk); rst_n = 1; repeat (8) @(negedge clk);
            end
            repeat (gap) @(posedge clk);
        end
        $display("lean_pool: %0d ops, %0d outputs, %0d mismatches, %0d timeouts | TOUT=%0d rgap=%0d rlat=%0d stallr=%0d stallw=%0d | read bursts starting right after the previous one: %0d",
                 nops, total, totbad, hung, T, rgap, rlat, stall_r_lvl, stall_w_lvl, nb2b);
        $display("lean_pool: berr ops = %0d (expected %0s)", nberr, expect_berr != 0 ? "1" : "0");
        if (totbad == 0 && hung == 0 && total > 0 && (expect_berr != 0 ? nberr == 1 : nberr == 0)) $display("LEAN-COSIM %0s: PASS", label);
        else                                       $display("LEAN-COSIM %0s: FAIL", label);
        $finish;
    end

    initial begin #2000000000; $display("lean_pool: TB TIMEOUT"); $display("LEAN-COSIM pool: FAIL"); $finish; end
endmodule
