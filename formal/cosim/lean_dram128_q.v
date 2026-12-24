`timescale 1ns/1ps
//=================================================================
// lean_dram128_q —— tb/tb_convint8/dram128.v 的「会排队」版本,模块名和端口、后门任务(wr_byte / rd_byte)都与 dram128.v 相同,
//   所以 tb_convint8_pc.v 不用改:编译时拿这个文件【代替】dram128.v(两个文件不能同时给)。formal/cosim/run_flowq.sh 就是这样用的。
//   和 dram128.v 不同的地方(dram128.v 一次只处理一笔读,AR 要等上一笔的数据发完):
//     · AR / AW 各有 16 深的队列;
//     · +rgap=<n>  两个读 burst 之间至少空 n 拍(默认 1;0 = 下一个 burst 的第一拍可以紧跟上一个的最后一拍);
//     · +rlat=<n>  AR 握手到第一拍读数据至少 n 拍(默认 1);
//     · +arstall=<0..127> / +awstall=<0..127>  ARREADY / AWREADY 每拍为 0 的概率(/128,默认 0);
//     · +blat=<n>  一个写 burst 的最后一拍收下之后至少 n 拍才给 BVALID(默认 0);
//     · +wstall=<0..127> / +rstall=<0..127>  WREADY 每拍为 0 的概率、一拍读数据晚一拍才亮 RVALID 的概率(/128,默认 0;
//         RVALID 亮了之后保持到握手,不违反协议);
//     · +wsl=<n> +wsp=<p>  每 p 拍里连着 n 拍 WREADY = 0(默认不加);
//     · +bqmax=<n>  最多允许 n 个写响应(B)在途,到了就不再收 W(默认 15 = dram128.v 的固定值;上限 1000)。
//         汇流模块 axi_xbar_Nto1 的写 ID 队列是 16 深:n ≥ 16 再配上 +blat 才能让它满(formal/README.md §2.17);
//     · +awlock=<1|2>  1 = 一次只收一笔写的 AW(上一笔的最后一拍 W 收下之后才收下一笔);2 = 还要等上一笔的 B 握手之后 ——
//         SoC 的仲裁器 axi_arb_wide 的写通道就是 2 这样,被测设计直接接 DRAM 的台(融合壳、INT8 卷积)用它来模仿「接在仲裁器后面」(formal/README.md §4 第二十六轮);
//     · +wsame=1  写通道空闲时,AW 握手的同一拍就收 W 的第一拍(AXI 允许;默认 0 = AW 握手之后的下一拍才开始收 W)。
//         公共访存接口 mcif_wr_1w 里有专门为「同拍」写的一条路(wlen FIFO 空时取当拍 AW 的长度),只有打开它才走得到(formal/README.md §2.16)。
//   (tb_convint8_pc.v 自己在 DRAM 外面另有一套 +lean_stall;没有那套的台 —— 例如 ops/convdw/tb/tb_convdw_fuse.v —— 用这里的。)
//   读数据按 AR 的次序回。给被测设计的信号在时钟下降沿更新;握手在上升沿记下、紧接着的下降沿结算。
//   按字节存;字宽的版本是 lean_axi_qram.v(tb_mvm_lean.v 用)。
//=================================================================
`ifdef LEAN_DRAM_FABRIC
module dram128_core     // 夹上 SoC 的拆分器和仲裁器时,这个模型改名,dram128 是文件末尾的那层壳
`else
module dram128
`endif
#(
     parameter [31:0] MEM_BASE = 32'h80000000
    ,parameter        MEM_BYTES = 32'h00800000
    ,parameter        ID_W = 4
    ,parameter        DW   = 128
)
(
     input              clk
    ,input              rst_n
    ,input  [ID_W-1:0]  awid
    ,input  [31:0]      awaddr
    ,input  [7:0]       awlen
    ,input              awvalid
    ,output reg         awready
    ,input  [DW-1:0]    wdata
    ,input  [DW/8-1:0]  wstrb
    ,input              wlast
    ,input              wvalid
    ,output reg         wready
    ,output reg [ID_W-1:0] bid
    ,output [1:0]       bresp
    ,output reg         bvalid
    ,input              bready
    ,input  [ID_W-1:0]  arid
    ,input  [31:0]      araddr
    ,input  [7:0]       arlen
    ,input              arvalid
    ,output reg         arready
    ,output reg [ID_W-1:0] rid
    ,output reg [DW-1:0] rdata
    ,output [1:0]       rresp
    ,output reg         rlast
    ,output reg         rvalid
    ,input              rready
);
    reg [1:0] bresp_q, rresp_q;
    localparam integer BB = DW / 8;
    localparam integer QN = 16;
    reg [7:0] mem [0:MEM_BYTES-1];

    task wr_byte; input [31:0] a; input [7:0] d;
        begin if (a >= MEM_BASE && a < MEM_BASE + MEM_BYTES) mem[a - MEM_BASE] = d; end
    endtask
    function [7:0] rd_byte; input [31:0] a;
        begin if (a >= MEM_BASE && a < MEM_BASE + MEM_BYTES) rd_byte = mem[a - MEM_BASE]; else rd_byte = 8'h0; end
    endfunction

    integer rgap, rlat, arstall, awstall, blat, qseed, wstall, rstall, wsl, wsp, wsame;
    integer n_wsame = 0, awlock = 0;
    reg wstall_now = 0;
    reg r_shown = 0;
    integer n_wstall = 0, n_rstall = 0;
    reg [31:0] qlfsr;
    initial begin
        if (!$value$plusargs("rgap=%d", rgap)) rgap = 1;
        if (!$value$plusargs("rlat=%d", rlat)) rlat = 1;
        if (!$value$plusargs("arstall=%d", arstall)) arstall = 0;
        if (!$value$plusargs("awstall=%d", awstall)) awstall = 0;
        if (!$value$plusargs("blat=%d", blat)) blat = 0;
        if (!$value$plusargs("wstall=%d", wstall)) wstall = 0;
        if (!$value$plusargs("rstall=%d", rstall)) rstall = 0;
        if (!$value$plusargs("wsl=%d", wsl)) wsl = 0;
        if (!$value$plusargs("wsp=%d", wsp)) wsp = 0;
        if (!$value$plusargs("wsame=%d", wsame)) wsame = 0;
        if (!$value$plusargs("awlock=%d", awlock)) awlock = 0;
        if (!$value$plusargs("bqmax=%d", bqmax)) bqmax = QN - 1;
        if (bqmax > BQN - 24) bqmax = BQN - 24;
        if (!$value$plusargs("lean_seed=%d", qseed)) qseed = 1;
        qlfsr = 32'h2468_ace1 ^ (qseed * 32'h9E37_79B9); if (qlfsr == 0) qlfsr = 32'h1;
        awready = 0; wready = 0; bid = 0; bresp_q = 0; bvalid = 0; arready = 0; rid = 0; rdata = 0; rresp_q = 0; rlast = 0; rvalid = 0;
    end

    reg ev_ar = 0, ev_r = 0, ev_aw = 0, ev_w = 0, ev_wlast = 0, ev_b = 0;
    reg [31:0] ev_araddr = 0, ev_awaddr = 0; reg [7:0] ev_arlen = 0; reg [ID_W-1:0] ev_arid = 0, ev_awid = 0;
    reg [DW-1:0] ev_wdata = 0; reg [DW/8-1:0] ev_wstrb = 0;
    always @(posedge clk) begin
        ev_ar = arvalid && arready; ev_araddr = araddr; ev_arlen = arlen; ev_arid = arid;
        ev_r  = rvalid && rready;
        ev_aw = awvalid && awready; ev_awaddr = awaddr; ev_awid = awid;
        ev_w  = wvalid && wready; ev_wdata = wdata; ev_wstrb = wstrb; ev_wlast = wlast;
        ev_b  = bvalid && bready;
    end

    reg [31:0] arq_addr [0:QN-1]; reg [7:0] arq_len [0:QN-1]; reg [ID_W-1:0] arq_id [0:QN-1]; integer arq_t [0:QN-1];
    reg [31:0] awq_addr [0:QN-1]; reg [ID_W-1:0] awq_id [0:QN-1];
    localparam integer BQN = 1024;
    reg [ID_W-1:0] bq_id [0:BQN-1];
    integer bqmax, max_bq = 0;
    integer arq_wp = 0, arq_rp = 0, arq_n = 0, awq_wp = 0, awq_rp = 0, awq_n = 0, bq_wp = 0, bq_rp = 0, bq_n = 0;
    integer cyc = 0, r_idle = 1000, bi;
    reg        r_act = 0, w_act = 0, last_was_rlast = 0;
    reg [31:0] r_addr = 0, w_addr = 0; reg [7:0] r_left = 0; reg [ID_W-1:0] r_id = 0, w_id = 0;
    integer    bq_t [0:BQN-1];
    integer    nb2b = 0, max_arq = 0, n_ar = 0, qk;

    always @(negedge clk) begin
        if (!rst_n) begin
            arq_wp = 0; arq_rp = 0; arq_n = 0; awq_wp = 0; awq_rp = 0; awq_n = 0; bq_wp = 0; bq_rp = 0; bq_n = 0;
            r_act = 0; w_act = 0; r_idle = 1000; last_was_rlast = 0;
            awready = 0; wready = 0; bvalid = 0; arready = 0; rvalid = 0; rlast = 0;
        end else begin
            cyc = cyc + 1;
            if (ev_ar) begin
                arq_addr[arq_wp] = ev_araddr; arq_len[arq_wp] = ev_arlen; arq_id[arq_wp] = ev_arid; arq_t[arq_wp] = cyc;
                arq_wp = (arq_wp + 1) % QN; arq_n = arq_n + 1; n_ar = n_ar + 1;
                if (arq_n + (r_act ? 1 : 0) > max_arq) max_arq = arq_n + (r_act ? 1 : 0);
            end
            last_was_rlast = 0;
            if (ev_r) begin
                r_shown = 0;
                if (r_left == 0) begin r_act = 0; r_idle = 0; last_was_rlast = 1; end
                else begin r_addr = r_addr + BB; r_left = r_left - 1; end
            end else if (!r_act) r_idle = r_idle + 1;
            if (ev_aw) begin
                awq_addr[awq_wp] = ev_awaddr; awq_id[awq_wp] = ev_awid;
                awq_wp = (awq_wp + 1) % QN; awq_n = awq_n + 1;
            end
            if (ev_w && !w_act && awq_n > 0) begin       // +wsame:这一拍 AW 和 W 的第一拍一起握的手
                w_act = 1; w_addr = awq_addr[awq_rp]; w_id = awq_id[awq_rp];
                awq_rp = (awq_rp + 1) % QN; awq_n = awq_n - 1; n_wsame = n_wsame + 1;
            end
            if (ev_w) begin
                for (bi = 0; bi < BB; bi = bi + 1)
                    if (ev_wstrb[bi] && (w_addr + bi) >= MEM_BASE && (w_addr + bi) < MEM_BASE + MEM_BYTES) mem[w_addr - MEM_BASE + bi] = ev_wdata[bi * 8 +: 8];
                w_addr = w_addr + BB;
                if (ev_wlast) begin w_act = 0; bq_id[bq_wp] = w_id; bq_t[bq_wp] = cyc; bq_wp = (bq_wp + 1) % BQN; bq_n = bq_n + 1; if (bq_n > max_bq) max_bq = bq_n; end
            end
            if (ev_b) begin bq_rp = (bq_rp + 1) % BQN; bq_n = bq_n - 1; end
            if (!r_act && arq_n > 0 && (cyc - arq_t[arq_rp]) >= rlat - 1 && r_idle >= rgap) begin
                r_act = 1; r_addr = arq_addr[arq_rp]; r_left = arq_len[arq_rp]; r_id = arq_id[arq_rp];
                arq_rp = (arq_rp + 1) % QN; arq_n = arq_n - 1;
                if (last_was_rlast) nb2b = nb2b + 1;
            end
            if (!w_act && awq_n > 0) begin
                w_act = 1; w_addr = awq_addr[awq_rp]; w_id = awq_id[awq_rp];
                awq_rp = (awq_rp + 1) % QN; awq_n = awq_n - 1;
            end
            for (qk = 0; qk < 14; qk = qk + 1) qlfsr = {qlfsr[30:0], qlfsr[31] ^ qlfsr[21] ^ qlfsr[1] ^ qlfsr[0]};
            arready = (arq_n < QN - 1) && !({25'd0, qlfsr[6:0]} < arstall);
            awready = (awq_n < QN - 1) && !({25'd0, qlfsr[13:7]} < awstall)
                      && !(awlock >= 1 && (w_act || awq_n > 0)) && !(awlock >= 2 && bq_n > 0);
            if (!r_act) r_shown = 0;
            else if (!r_shown) begin
                if ({25'd0, qlfsr[27:21]} < rstall) n_rstall = n_rstall + 1; else r_shown = 1;
            end
            rvalid  = r_act && r_shown;
            rid     = r_id;
            rlast   = (r_left == 0);
            if (r_act)
                for (bi = 0; bi < BB; bi = bi + 1)
                    rdata[bi * 8 +: 8] = ((r_addr + bi) >= MEM_BASE && (r_addr + bi) < MEM_BASE + MEM_BYTES) ? mem[r_addr - MEM_BASE + bi] : 8'h0;
            wstall_now = ({25'd0, qlfsr[20:14]} < wstall) || (wsp > 0 && (cyc % wsp) < wsl);
            wready  = (bq_n < bqmax) && !wstall_now && (w_act || (wsame != 0 && awq_n == 0 && awvalid && awready));
            if (w_act && !wready) n_wstall = n_wstall + 1;
            bvalid  = (bq_n > 0) && (cyc - bq_t[bq_rp]) >= blat;
            bid     = bq_id[bq_rp];
        end
    end

    lean_axi_check #(.BB(BB), .DW(DW), .NAME("dram")) u_chk (
        .clk(clk), .rst_n(rst_n),
        .arvalid(arvalid), .arready(arready), .araddr(araddr), .arlen(arlen), .rvalid(rvalid), .rready(rready), .rlast(rlast),
        .awvalid(awvalid), .awready(awready), .awaddr(awaddr), .awlen(awlen),
        .wvalid(wvalid), .wready(wready), .wlast(wlast), .wdata(wdata), .bvalid(bvalid), .bready(bready));

    final $display("LEAN-QRAM: rgap=%0d rlat=%0d | AR total %0d, most queued at once %0d | read bursts starting right after the previous one: %0d | W-not-ready cycles %0d, R beats held back %0d, bursts whose first W beat went with the AW: %0d | most B pending %0d",
                   rgap, rlat, n_ar, max_arq, nb2b, n_wstall, n_rstall, n_wsame, max_bq);

    // 响应出错注入(STATUS.berr 的对拍用;缺省 0 = 从不注入,行为不变):
    //   +rerr_beat=N  第 N 次读数据握手(从 1 数)那一拍 RRESP = SLVERR;+berr_resp=N  第 N 次写响应握手那一拍 BRESP = SLVERR。
    integer inj_rerr_beat, inj_berr_resp, inj_r_n, inj_b_n;
    initial begin
        if (!$value$plusargs("rerr_beat=%d", inj_rerr_beat)) inj_rerr_beat = 0;
        if (!$value$plusargs("berr_resp=%d", inj_berr_resp)) inj_berr_resp = 0;
        inj_r_n = 0; inj_b_n = 0;
    end
    always @(posedge clk) begin
        if (rvalid && rready) inj_r_n = inj_r_n + 1;
        if (bvalid && bready) inj_b_n = inj_b_n + 1;
    end
    assign rresp = (inj_rerr_beat != 0 && inj_r_n + 1 == inj_rerr_beat) ? 2'b10 : rresp_q;
    assign bresp = (inj_berr_resp != 0 && inj_b_n + 1 == inj_berr_resp) ? 2'b10 : bresp_q;

endmodule

`ifdef LEAN_DRAM_FABRIC
//=================================================================
// 编译宏 LEAN_DRAM_FABRIC(formal/README.md §4 第二十七轮):上面的模型改名叫 dram128_core,这里的 dram128 是一层壳 ——
//   被测设计的口先过 SoC 里加速器出口到 DDR 之间的两个模块,再到模型,接法照 src/soc/biriscv_soc.v:
//     读口 → axi_rd_4kb_split(u_acc_rd_split)→ axi_arb_wide(u_dram_arb)的 inport1;写口直接进 inport1;
//     inport0(CPU 一侧)空着。不定义 ARB_MULTI_OUTSTANDING / SPLIT_MULTI_OUTSTANDING 就是 CNN 的 bit 的档。
//   后门任务 wr_byte / rd_byte 转给里面的模型,所以直接例化 dram128 的台(tb_convdw_fuse.v、tb_convint8_pc.v)不用改。
//   这样「每笔写等 B 回来」「一次一笔读」用的是真的仲裁器,不用 +awlock 去模仿。
//=================================================================
module dram128
#(
     parameter [31:0] MEM_BASE = 32'h80000000
    ,parameter        MEM_BYTES = 32'h00800000
    ,parameter        ID_W = 4
    ,parameter        DW   = 128
)
(
     input              clk
    ,input              rst_n
    ,input  [ID_W-1:0]  awid
    ,input  [31:0]      awaddr
    ,input  [7:0]       awlen
    ,input              awvalid
    ,output             awready
    ,input  [DW-1:0]    wdata
    ,input  [DW/8-1:0]  wstrb
    ,input              wlast
    ,input              wvalid
    ,output             wready
    ,output [ID_W-1:0]  bid
    ,output [1:0]       bresp
    ,output             bvalid
    ,input              bready
    ,input  [ID_W-1:0]  arid
    ,input  [31:0]      araddr
    ,input  [7:0]       arlen
    ,input              arvalid
    ,output             arready
    ,output [ID_W-1:0]  rid
    ,output [DW-1:0]    rdata
    ,output [1:0]       rresp
    ,output             rlast
    ,output             rvalid
    ,input              rready
);
    // 拆分器之后的读口(sp_*)、仲裁器之后到模型的口(m_*)
    wire [ID_W-1:0] sp_arid, sp_rid;  wire [31:0] sp_araddr;  wire [7:0] sp_arlen;  wire [1:0] sp_arburst, sp_rresp;
    wire            sp_arvalid, sp_arready, sp_rvalid, sp_rready, sp_rlast;
    wire [DW-1:0]   sp_rdata;
    wire [ID_W-1:0] m_awid, m_arid, m_bid, m_rid;  wire [31:0] m_awaddr, m_araddr;  wire [7:0] m_awlen, m_arlen;
    wire            m_awvalid, m_awready, m_wvalid, m_wready, m_wlast, m_bvalid, m_bready, m_arvalid, m_arready, m_rvalid, m_rready, m_rlast;
    wire [DW-1:0]   m_wdata, m_rdata;  wire [DW/8-1:0] m_wstrb;  wire [1:0] m_bresp, m_rresp;

    axi_rd_4kb_split #(.DW(DW), .IDW(ID_W)) u_acc_rd_split (
        .clk_i(clk), .rst_i(~rst_n),
        .s_arid_i(arid), .s_araddr_i(araddr), .s_arlen_i(arlen), .s_arburst_i(2'b01), .s_arvalid_i(arvalid), .s_arready_o(arready),
        .s_rid_o(rid), .s_rdata_o(rdata), .s_rresp_o(rresp), .s_rlast_o(rlast), .s_rvalid_o(rvalid), .s_rready_i(rready),
        .m_arid_o(sp_arid), .m_araddr_o(sp_araddr), .m_arlen_o(sp_arlen), .m_arburst_o(sp_arburst), .m_arvalid_o(sp_arvalid), .m_arready_i(sp_arready),
        .m_rid_i(sp_rid), .m_rdata_i(sp_rdata), .m_rresp_i(sp_rresp), .m_rlast_i(sp_rlast), .m_rvalid_i(sp_rvalid), .m_rready_o(sp_rready)
    );
    axi_arb_wide #(.ID_WIDTH(ID_W), .DATA_WIDTH(DW)) u_dram_arb (
        .clk_i(clk), .rst_i(~rst_n),
        .in0_awvalid_i(1'b0), .in0_awaddr_i(32'b0), .in0_awid_i({ID_W{1'b0}}), .in0_awlen_i(8'b0), .in0_awburst_i(2'b01), .in0_awready_o(),
        .in0_wvalid_i(1'b0), .in0_wdata_i({DW{1'b0}}), .in0_wstrb_i({(DW/8){1'b0}}), .in0_wlast_i(1'b0), .in0_wready_o(),
        .in0_bvalid_o(), .in0_bresp_o(), .in0_bid_o(), .in0_bready_i(1'b1),
        .in0_arvalid_i(1'b0), .in0_araddr_i(32'b0), .in0_arid_i({ID_W{1'b0}}), .in0_arlen_i(8'b0), .in0_arburst_i(2'b01), .in0_arready_o(),
        .in0_rvalid_o(), .in0_rdata_o(), .in0_rresp_o(), .in0_rid_o(), .in0_rlast_o(), .in0_rready_i(1'b1),
        .in1_awvalid_i(awvalid), .in1_awaddr_i(awaddr), .in1_awid_i(awid), .in1_awlen_i(awlen), .in1_awburst_i(2'b01), .in1_awready_o(awready),
        .in1_wvalid_i(wvalid), .in1_wdata_i(wdata), .in1_wstrb_i(wstrb), .in1_wlast_i(wlast), .in1_wready_o(wready),
        .in1_bvalid_o(bvalid), .in1_bresp_o(bresp), .in1_bid_o(bid), .in1_bready_i(bready),
        .in1_arvalid_i(sp_arvalid), .in1_araddr_i(sp_araddr), .in1_arid_i(sp_arid), .in1_arlen_i(sp_arlen), .in1_arburst_i(sp_arburst), .in1_arready_o(sp_arready),
        .in1_rvalid_o(sp_rvalid), .in1_rdata_o(sp_rdata), .in1_rresp_o(sp_rresp), .in1_rid_o(sp_rid), .in1_rlast_o(sp_rlast), .in1_rready_i(sp_rready),
        .out_awvalid_o(m_awvalid), .out_awaddr_o(m_awaddr), .out_awid_o(m_awid), .out_awlen_o(m_awlen), .out_awburst_o(), .out_awready_i(m_awready),
        .out_wvalid_o(m_wvalid), .out_wdata_o(m_wdata), .out_wstrb_o(m_wstrb), .out_wlast_o(m_wlast), .out_wready_i(m_wready),
        .out_bvalid_i(m_bvalid), .out_bresp_i(m_bresp), .out_bid_i(m_bid), .out_bready_o(m_bready),
        .out_arvalid_o(m_arvalid), .out_araddr_o(m_araddr), .out_arid_o(m_arid), .out_arlen_o(m_arlen), .out_arburst_o(), .out_arready_i(m_arready),
        .out_rvalid_i(m_rvalid), .out_rdata_i(m_rdata), .out_rresp_i(m_rresp), .out_rid_i(m_rid), .out_rlast_i(m_rlast), .out_rready_o(m_rready)
    );
    dram128_core #(.MEM_BASE(MEM_BASE), .MEM_BYTES(MEM_BYTES), .ID_W(ID_W), .DW(DW)) u_core (
        .clk(clk), .rst_n(rst_n),
        .awid(m_awid), .awaddr(m_awaddr), .awlen(m_awlen), .awvalid(m_awvalid), .awready(m_awready),
        .wdata(m_wdata), .wstrb(m_wstrb), .wlast(m_wlast), .wvalid(m_wvalid), .wready(m_wready),
        .bid(m_bid), .bresp(m_bresp), .bvalid(m_bvalid), .bready(m_bready),
        .arid(m_arid), .araddr(m_araddr), .arlen(m_arlen), .arvalid(m_arvalid), .arready(m_arready),
        .rid(m_rid), .rdata(m_rdata), .rresp(m_rresp), .rlast(m_rlast), .rvalid(m_rvalid), .rready(m_rready)
    );
    task wr_byte; input [31:0] a; input [7:0] d;
        begin u_core.wr_byte(a, d); end
    endtask
    function [7:0] rd_byte; input [31:0] a;
        begin rd_byte = u_core.rd_byte(a); end
    endfunction

    // 量一下:被测设计一侧,一笔写的最后一拍 W 握手到它的 B 握手隔了几拍(最大值);一笔读的 AR 握手到第一拍数据隔了几拍(最大值)
    integer t_now = 0, t_wl = 0, t_ar = 0, b_max = 0, r_max = 0, n_b = 0; reg r_wait = 0;
    always @(posedge clk) if (rst_n) begin
        t_now <= t_now + 1;
        if (wvalid && wready && wlast) t_wl <= t_now;
        if (bvalid && bready) begin n_b <= n_b + 1; if (t_now - t_wl > b_max) b_max <= t_now - t_wl; end
        if (arvalid && arready && !r_wait) begin t_ar <= t_now; r_wait <= 1; end
        if (rvalid && rready && r_wait) begin r_wait <= 0; if (t_now - t_ar > r_max) r_max <= t_now - t_ar; end
    end
    final $display("LEAN-FAB: at the DUT port: writes %0d, last W -> B at most %0d cycles | AR -> first R at most %0d cycles", n_b, b_max, r_max);
endmodule
`endif
