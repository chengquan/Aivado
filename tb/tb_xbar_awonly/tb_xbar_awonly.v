`timescale 1ns/1ps
//=================================================================
// tb_xbar_awonly —— 数据互联 axi_xbar_Nto1 的 AW_ONLY_GRANT 那条路(盲变异 M08 漏掉的那条,记录
//   docs/rtl-cleanup/2026-12-10-m08-check.md)。
//
//   结构照平铺顶层 aivado_acc_flat.v 的数据互联,只留两个口:
//     口 0 = 和总线一样宽的写主口(直通,AW_ONLY_GRANT = 0);
//     口 1 = OPW 位宽的写主口,经 axi_width_resizer(S_DW = OPW,M_DW = BUS)接上来。
//       缺省 OPW = 64、BUS = 128:就是 Tout 8 时 INT8 卷积口(8·Tout)接 16·Tout 总线(tb_soc_convint8、Linux bit、
//       生成器导出的混合位宽工程)。OPW > BUS 时是降宽(没有交付构建这样接,2026-12-10 以前的式子会挂死)。
//       转换器升宽、降宽都要等下游 AW 握手之后才给 W,所以 xbar 对这个口必须「有 AW 就授权」。
//     AW_ONLY_GRANT 按平铺顶层同一条式子算:口 k 的位 = (口 k 的位宽 != 总线位宽);
//       宏 AWO_OLD_LT = 2026-12-10 以前的式子(位宽 < 总线位宽),只给反向对照用(降宽时挂死)。
//   主口照 mcif_wr_1w 的样子:W 不等 AW(各自随机晚 0 ~ 3 拍拉起,拍与拍之间随机空泡),VALID 拉高后保持到握手。
//   从机:AW / W READY 随机压;按 AW 次序收 W、核对每笔拍数 = AWLEN + 1、按次序回 B。
//   判据:每个口的写都完成(B 收齐),存储器逐字节等于参考(写到的字节 = 地址的散列,没写到的保持 0,
//         升宽时不满的宽拍靠 WSTRB 选通);没有卡住(MAX 拍内做完)。另外要求口 1 在 xbar 输入端确实出现过
//         「AWVALID = 1、WVALID = 0」(变宽时必然出现;没出现说明台没走到 M08 的触发条件)。
//   +seed=<n> +n=<每口写几笔,缺省 200,不超过 512> +stall=<0..127 从机 READY 压的强度,缺省 40> +max=<拍数上限,缺省 400000>
//   宏:OPW(口 1 位宽,缺省 64)、BUS(总线位宽,缺省 128)、AWO_OLD_LT(旧式子,反向对照)。
//   判据行:XBAR_AWONLY PASS / XBAR_AWONLY FAIL ...
//=================================================================
`ifndef OPW
`define OPW 64
`endif
`ifndef BUS
`define BUS 128
`endif

// ---- 写主口(照 mcif_wr_1w:AWVALID / WVALID 互不等待;每笔写一个独立的 512 字节槽,起址在槽内随机错开几拍)----
module awo_master #(parameter integer DW = 64, parameter [31:0] BASE = 0, parameter integer SEED = 1) (
    input clk, input rst_n, input [31:0] nwr, input [31:0] sd,
    output reg awvalid, input awready, output reg [31:0] awaddr, output reg [7:0] awlen,
    output reg wvalid, input wready, output [DW-1:0] wdata, output [DW/8-1:0] wstrb, output wlast,
    input bvalid, output bready, output reg done
);
    localparam integer NB = DW / 8;
    integer k, wcnt, awdly, wdly, rs, bytes_total;
    reg aw_sent, w_done, wait_b, busy;
    reg aw_hs, wl_hs;   // 本拍 AW 握手 / 末拍 W 握手(在块首取,块里 wcnt 会被改)
    function [7:0] hb(input [31:0] a); hb = ((a * 7 + 3) % 255) + 1; endfunction
    genvar g;
    for (g = 0; g < NB; g = g + 1) begin : gd
        assign wdata[g*8 +: 8] = hb(awaddr + wcnt * NB + g);
    end
    assign wstrb = {NB{1'b1}};
    assign wlast = wvalid && (wcnt == awlen);
    assign bready = wait_b;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            awvalid <= 0; wvalid <= 0; awaddr <= 0; awlen <= 0; k = 0; wcnt = 0; awdly = 0; wdly = 0; bytes_total = 0; rs = SEED + sd * 7777;
            aw_sent <= 0; w_done <= 0; wait_b <= 0; busy <= 0; done <= 0;
        end else if (!done) begin
            if (!busy) begin
                awaddr <= BASE + k * 512 + NB * ($urandom(rs) % 4); rs = rs + 1;
                awlen  <= $urandom(rs) % 8; rs = rs + 1;
                awdly = $urandom(rs) % 4; rs = rs + 1;
                wdly  = $urandom(rs) % 4; rs = rs + 1;
                wcnt = 0; aw_sent <= 0; w_done <= 0; wait_b <= 0; busy <= 1;
            end else if (wait_b) begin
                if (bvalid) begin
                    wait_b <= 0; busy <= 0; k = k + 1; bytes_total = bytes_total + (awlen + 1) * NB;
                    if (k == nwr) done <= 1;
                end
            end else begin
                aw_hs = awvalid && awready; wl_hs = wvalid && wready && (wcnt == awlen);
                // AW:晚 awdly 拍拉起,保持到握手
                if (!aw_sent) begin
                    if (awvalid && awready) begin awvalid <= 0; aw_sent <= 1; end
                    else if (!awvalid) begin if (awdly == 0) awvalid <= 1; else awdly = awdly - 1; end
                end
                // W:不看 AW;晚 wdly 拍拉起,握手后随机空泡
                if (!w_done) begin
                    if (wvalid && wready) begin
                        if (wcnt == awlen) begin wvalid <= 0; w_done <= 1; end
                        else begin
                            wcnt = wcnt + 1;
                            if ($urandom(rs) % 4 == 0) begin wvalid <= 0; wdly = $urandom(rs + 7) % 3; end
                            rs = rs + 1;
                        end
                    end else if (!wvalid) begin if (wdly == 0) wvalid <= 1; else wdly = wdly - 1; end
                end
                if ((aw_sent || aw_hs) && (w_done || wl_hs)) wait_b <= 1;
            end
        end
    end
endmodule

module tb_xbar_awonly;
    localparam integer N = 2, IDW = 4, BUS = `BUS, OPW = `OPW, BB = BUS / 8;
`ifdef AWO_OLD_LT
    localparam [N-1:0] AWO = {(OPW < BUS) ? 1'b1 : 1'b0, 1'b0};   // 2026-12-10 以前的式子(反向对照)
`else
    localparam [N-1:0] AWO = {(OPW != BUS) ? 1'b1 : 1'b0, 1'b0};  // 同 aivado_acc_flat*.v / gen_acc_top.py 的 XAW_k 式子
`endif
    localparam integer MEMSZ = 1 << 19;   // 每口 200 笔 × 512 字节的槽 = 100 KB,口 1 从 0x40000 起
    reg clk = 0, rst_n = 0;
    always #5 clk = ~clk;
    integer seed, nwr, stall, maxc, cyc;
    initial begin
        if (!$value$plusargs("seed=%d", seed)) seed = 1;
        if (!$value$plusargs("n=%d", nwr)) nwr = 200;
        if (!$value$plusargs("stall=%d", stall)) stall = 40;
        if (!$value$plusargs("max=%d", maxc)) maxc = 400000;
    end

    // ---- 口 0:总线宽,直通 ----
    wire        a0_awvalid, a0_awready, a0_wvalid, a0_wready, a0_wlast, a0_bvalid, a0_bready, a0_done;
    wire [31:0] a0_awaddr; wire [7:0] a0_awlen; wire [BUS-1:0] a0_wdata; wire [BB-1:0] a0_wstrb;
    awo_master #(.DW(BUS), .BASE(32'h0), .SEED(1000)) u_m0 (.clk(clk), .rst_n(rst_n), .nwr(nwr), .sd(seed),
        .awvalid(a0_awvalid), .awready(a0_awready), .awaddr(a0_awaddr), .awlen(a0_awlen),
        .wvalid(a0_wvalid), .wready(a0_wready), .wdata(a0_wdata), .wstrb(a0_wstrb), .wlast(a0_wlast),
        .bvalid(a0_bvalid), .bready(a0_bready), .done(a0_done));

    // ---- 口 1:OPW 位宽,经位宽转换器 ----
    wire        o1_awvalid, o1_awready, o1_wvalid, o1_wready, o1_wlast, o1_bvalid, o1_bready, o1_done;
    wire [31:0] o1_awaddr; wire [7:0] o1_awlen; wire [OPW-1:0] o1_wdata; wire [OPW/8-1:0] o1_wstrb;
    awo_master #(.DW(OPW), .BASE(32'h40000), .SEED(2000)) u_m1 (.clk(clk), .rst_n(rst_n), .nwr(nwr), .sd(seed),
        .awvalid(o1_awvalid), .awready(o1_awready), .awaddr(o1_awaddr), .awlen(o1_awlen),
        .wvalid(o1_wvalid), .wready(o1_wready), .wdata(o1_wdata), .wstrb(o1_wstrb), .wlast(o1_wlast),
        .bvalid(o1_bvalid), .bready(o1_bready), .done(o1_done));

    wire        b1_awvalid, b1_awready, b1_wvalid, b1_wready, b1_wlast, b1_bvalid, b1_bready;
    wire [31:0] b1_awaddr; wire [7:0] b1_awlen; wire [2:0] b1_awsize; wire [1:0] b1_awburst; wire [IDW-1:0] b1_awid, b1_bid;
    wire [BUS-1:0] b1_wdata; wire [BB-1:0] b1_wstrb; wire [1:0] b1_bresp;
    wire [1:0] o1_bresp; wire [IDW-1:0] o1_bid;
    axi_width_resizer #(.ID_WIDTH(IDW), .S_DW(OPW), .M_DW(BUS)) u_rsz_1 (
        .clk_i(clk), .rst_i(~rst_n),
        .s_awid_i(4'd1), .s_awaddr_i(o1_awaddr), .s_awlen_i(o1_awlen), .s_awsize_i(3'($clog2(OPW/8))), .s_awburst_i(2'b01),
        .s_awvalid_i(o1_awvalid), .s_awready_o(o1_awready),
        .s_wdata_i(o1_wdata), .s_wstrb_i(o1_wstrb), .s_wlast_i(o1_wlast), .s_wvalid_i(o1_wvalid), .s_wready_o(o1_wready),
        .s_bid_o(o1_bid), .s_bresp_o(o1_bresp), .s_bvalid_o(o1_bvalid), .s_bready_i(o1_bready),
        .s_arid_i(4'd0), .s_araddr_i(32'd0), .s_arlen_i(8'd0), .s_arsize_i(3'd0), .s_arburst_i(2'b01), .s_arvalid_i(1'b0), .s_arready_o(),
        .s_rid_o(), .s_rdata_o(), .s_rresp_o(), .s_rlast_o(), .s_rvalid_o(), .s_rready_i(1'b1),
        .m_awid_o(b1_awid), .m_awaddr_o(b1_awaddr), .m_awlen_o(b1_awlen), .m_awsize_o(b1_awsize), .m_awburst_o(b1_awburst),
        .m_awvalid_o(b1_awvalid), .m_awready_i(b1_awready),
        .m_wdata_o(b1_wdata), .m_wstrb_o(b1_wstrb), .m_wlast_o(b1_wlast), .m_wvalid_o(b1_wvalid), .m_wready_i(b1_wready),
        .m_bid_i(b1_bid), .m_bresp_i(b1_bresp), .m_bvalid_i(b1_bvalid), .m_bready_o(b1_bready),
        .m_arid_o(), .m_araddr_o(), .m_arlen_o(), .m_arsize_o(), .m_arburst_o(), .m_arvalid_o(), .m_arready_i(1'b0),
        .m_rid_i(4'd0), .m_rdata_i({BUS{1'b0}}), .m_rresp_i(2'b00), .m_rlast_i(1'b0), .m_rvalid_i(1'b0), .m_rready_o()
    );

    // ---- 数据互联(被测)----
    wire [N-1:0] s_awready, s_wready, s_bvalid; wire [N*IDW-1:0] s_bid; wire [N*2-1:0] s_bresp;
    wire [N-1:0] s_awvalid = {b1_awvalid, a0_awvalid};
    wire [N-1:0] s_wvalid  = {b1_wvalid,  a0_wvalid};
    assign a0_awready = s_awready[0]; assign a0_wready = s_wready[0]; assign a0_bvalid = s_bvalid[0];
    assign b1_awready = s_awready[1]; assign b1_wready = s_wready[1]; assign b1_bvalid = s_bvalid[1];
    assign b1_bid = s_bid[IDW +: IDW]; assign b1_bresp = s_bresp[2 +: 2];
    wire        m_awvalid, m_wvalid, m_wlast, m_bready; wire [31:0] m_awaddr; wire [7:0] m_awlen; wire [IDW-1:0] m_awid;
    wire [BUS-1:0] m_wdata; wire [BB-1:0] m_wstrb;
    reg         m_awready, m_wready, m_bvalid;
    axi_xbar_Nto1 #(.N_MST(N), .ID_WIDTH(IDW), .DATA_WIDTH(BUS), .AW_ONLY_GRANT(AWO)) dut (
        .clk(clk), .rst_n(rst_n),
        .S_AWID({b1_awid, 4'd0}), .S_AWADDR({b1_awaddr, a0_awaddr}), .S_AWLEN({b1_awlen, a0_awlen}),
        .S_AWSIZE({b1_awsize, 3'($clog2(BB))}), .S_AWBURST({b1_awburst, 2'b01}), .S_AWLOCK(2'b0), .S_AWCACHE(8'b0), .S_AWPROT(6'b0), .S_AWQOS(8'b0),
        .S_AWVALID(s_awvalid), .S_AWREADY(s_awready),
        .S_WDATA({b1_wdata, a0_wdata}), .S_WSTRB({b1_wstrb, a0_wstrb}), .S_WLAST({b1_wlast, a0_wlast}), .S_WVALID(s_wvalid), .S_WREADY(s_wready),
        .S_BID(s_bid), .S_BRESP(s_bresp), .S_BVALID(s_bvalid), .S_BREADY({b1_bready, a0_bready}),
        .S_ARID({N*IDW{1'b0}}), .S_ARADDR({N*32{1'b0}}), .S_ARLEN({N*8{1'b0}}), .S_ARSIZE({N*3{1'b0}}), .S_ARBURST({N*2{1'b0}}),
        .S_ARLOCK({N{1'b0}}), .S_ARCACHE({N*4{1'b0}}), .S_ARPROT({N*3{1'b0}}), .S_ARQOS({N*4{1'b0}}), .S_ARVALID({N{1'b0}}), .S_ARREADY(),
        .S_RID(), .S_RDATA(), .S_RRESP(), .S_RLAST(), .S_RVALID(), .S_RREADY({N{1'b1}}),
        .M_AWID(m_awid), .M_AWADDR(m_awaddr), .M_AWLEN(m_awlen), .M_AWSIZE(), .M_AWBURST(), .M_AWLOCK(), .M_AWCACHE(), .M_AWPROT(), .M_AWQOS(),
        .M_AWVALID(m_awvalid), .M_AWREADY(m_awready),
        .M_WDATA(m_wdata), .M_WSTRB(m_wstrb), .M_WLAST(m_wlast), .M_WVALID(m_wvalid), .M_WREADY(m_wready),
        .M_BID(4'd0), .M_BRESP(2'b00), .M_BVALID(m_bvalid), .M_BREADY(m_bready),
        .M_ARID(), .M_ARADDR(), .M_ARLEN(), .M_ARSIZE(), .M_ARBURST(), .M_ARLOCK(), .M_ARCACHE(), .M_ARPROT(), .M_ARQOS(),
        .M_ARVALID(), .M_ARREADY(1'b0),
        .M_RID(4'd0), .M_RDATA({BUS{1'b0}}), .M_RRESP(2'b00), .M_RLAST(1'b0), .M_RVALID(1'b0), .M_RREADY()
    );

    // ---- 从机存储器:AW 进 4 深队列;按队头收 W、核对拍数;按次序回 B ----
    reg [7:0]  mem [0:MEMSZ-1];
    reg [31:0] aq_addr [0:3]; reg [7:0] aq_len [0:3];
    integer aq_wr, aq_rd, wbeat, nb_pend, errs, rs, i, j, aw_wo_w1;
    initial begin for (i = 0; i < MEMSZ; i = i + 1) mem[i] = 8'h0; end
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            aq_wr = 0; aq_rd = 0; wbeat = 0; nb_pend = 0; errs = 0; rs = seed * 7919; aw_wo_w1 = 0;
            m_awready <= 0; m_wready <= 0; m_bvalid <= 0;
        end else begin
            if (s_awvalid[1] && !s_wvalid[1]) aw_wo_w1 = aw_wo_w1 + 1;
            if (m_awvalid && m_awready) begin aq_addr[aq_wr % 4] = m_awaddr; aq_len[aq_wr % 4] = m_awlen; aq_wr = aq_wr + 1; end
            if (m_wvalid && m_wready) begin
                if (aq_wr == aq_rd) begin errs = errs + 1; $display("XBAR_AWONLY ERR: W beat with no AW outstanding"); end
                else begin
                    for (j = 0; j < BB; j = j + 1)
                        if (m_wstrb[j]) mem[(aq_addr[aq_rd % 4] + wbeat * BB + j) % MEMSZ] = m_wdata[j*8 +: 8];
                    if (m_wlast != (wbeat == aq_len[aq_rd % 4])) begin
                        errs = errs + 1; $display("XBAR_AWONLY ERR: WLAST at beat %0d, AWLEN %0d", wbeat, aq_len[aq_rd % 4]);
                    end
                    if (m_wlast) begin wbeat = 0; aq_rd = aq_rd + 1; nb_pend = nb_pend + 1; end
                    else wbeat = wbeat + 1;
                end
            end
            if (m_bvalid && m_bready) nb_pend = nb_pend - 1;
            m_awready <= (aq_wr - aq_rd < 4) && (($urandom(rs) % 128) >= stall); rs = rs + 1;
            m_wready  <= (($urandom(rs) % 128) >= stall); rs = rs + 1;
            m_bvalid  <= (m_bvalid && !m_bready) ? 1'b1 : (nb_pend > 0) && (($urandom(rs) % 128) >= stall / 2);
            rs = rs + 1;
        end
    end

    // ---- 收尾:做完或超时;逐字节核对 ----
    function [7:0] hb(input [31:0] a); hb = ((a * 7 + 3) % 255) + 1; endfunction
    integer a, nbytes, bad;
    initial begin
        repeat (5) @(posedge clk); rst_n = 1;
        cyc = 0;
        while (!(a0_done && o1_done) && cyc < maxc) begin @(posedge clk); cyc = cyc + 1; end
        if (!(a0_done && o1_done)) begin
            $display("XBAR_AWONLY FAIL hang: cycle %0d, port0 writes %0d/%0d done=%0d, port1 writes %0d/%0d done=%0d, AW_ONLY_GRANT=%b, port1 AW-without-W cycles %0d",
                     cyc, u_m0.k, nwr, a0_done, u_m1.k, nwr, o1_done, AWO, aw_wo_w1);
            $finish;
        end
        repeat (20) @(posedge clk);
        // 参考:每口每笔的起址 / 长度从主口重放不了(随机),所以直接用主口写过的字节集合:槽内 [起址, 起址 + 拍数·字节) 是散列,其余 0。
        // 主口每笔写一个独立的 512 字节槽,散列只取决于地址;于是「非 0 的字节必须等于散列」+「每笔写过的字节数」两条够用。
        nbytes = 0; bad = 0;
        for (a = 0; a < MEMSZ; a = a + 1)
            if (mem[a] != 8'h0) begin nbytes = nbytes + 1; if (mem[a] != hb(a)) bad = bad + 1; end
        if (bad != 0 || errs != 0 || nbytes != u_m0.bytes_total + u_m1.bytes_total ||
            (OPW != BUS && aw_wo_w1 == 0))
            $display("XBAR_AWONLY FAIL: bad bytes %0d, protocol errors %0d, bytes written %0d (expected %0d), port1 AW-without-W cycles %0d",
                     bad, errs, nbytes, u_m0.bytes_total + u_m1.bytes_total, aw_wo_w1);
        else
            $display("XBAR_AWONLY PASS: %0d + %0d writes, %0d bytes, %0d cycles, AW_ONLY_GRANT=%b, port1 AW-without-W cycles %0d",
                     nwr, nwr, nbytes, cyc, AWO, aw_wo_w1);
        $finish;
    end
endmodule
