`timescale 1ns/1ps
//=================================================================
// tb_xbar_lean —— 顶层汇流模块 axi_xbar_Nto1 单独的测试台:三个主口同时随机地发读写,下游从机的 AR / AW READY 随机地压。
//   加速器级的对拍里一次只有一个算子在跑,汇流模块只有一个口在用,「仲裁在握手前换口」(formal/README.md §2.17 的 xb_grant_not_stable)
//   从来没有被跑到;这里专门让几个口一起抢。lean_xbar_monitor 用 bind 挂在被测模块上(X2 / X3 = 下游的 AW / AR 在 VALID、
//   没有 READY 的下一拍换了内容)。
//   主口按 AXI 的规矩:VALID 拉高之后保持到握手,内容不变;W 和 AW 同时备好(这个模块要求 AW 和 W 同时有效才授权)。
//   从机:AR / AW READY 随机;R 按收到 AR 的次序一拍一拍回(数据 = 地址 + 拍号,带 M_RID);W 收齐一笔就按次序回 B。
//   判据:监视器 PASS;每个口发出的读写都完成;读回的数据等于地址 + 拍号;没有卡住。
//       +seed=<n> +n=<每口的读写笔数> +rstall=<0..127>(从机 READY 压的强度)+mstall=<0..127>(主口 RREADY / BREADY 压的强度)
//=================================================================
module tb_xbar_lean;
    localparam N = 3, IDW = 4, DW = 32;
    reg clk = 0, rst_n = 0;
    always #5 clk = ~clk;

    // ---- 上游(主口)
    reg  [N*IDW-1:0] s_awid = 0; reg [N*32-1:0] s_awaddr = 0; reg [N*8-1:0] s_awlen = 0; reg [N-1:0] s_awvalid = 0; wire [N-1:0] s_awready;
    reg  [N*DW-1:0]  s_wdata = 0; reg [N-1:0] s_wlast = 0, s_wvalid = 0; wire [N-1:0] s_wready;
    wire [N*IDW-1:0] s_bid; wire [N*2-1:0] s_bresp; wire [N-1:0] s_bvalid; reg [N-1:0] s_bready = 0;
    reg  [N*IDW-1:0] s_arid = 0; reg [N*32-1:0] s_araddr = 0; reg [N*8-1:0] s_arlen = 0; reg [N-1:0] s_arvalid = 0; wire [N-1:0] s_arready;
    wire [N*IDW-1:0] s_rid; wire [N*DW-1:0] s_rdata; wire [N*2-1:0] s_rresp; wire [N-1:0] s_rlast, s_rvalid; reg [N-1:0] s_rready = 0;
    // ---- 下游(从机)
    wire [IDW-1:0] m_awid, m_arid; wire [31:0] m_awaddr, m_araddr; wire [7:0] m_awlen, m_arlen; wire [2:0] m_awsize, m_arsize;
    wire [1:0] m_awburst, m_arburst; wire m_awlock, m_arlock; wire [3:0] m_awcache, m_arcache, m_awqos, m_arqos; wire [2:0] m_awprot, m_arprot;
    wire m_awvalid, m_arvalid, m_wvalid, m_wlast, m_bready, m_rready; wire [DW-1:0] m_wdata; wire [DW/8-1:0] m_wstrb;
    reg  m_awready = 0, m_arready = 0, m_wready = 0;
    reg  [IDW-1:0] m_bid = 0, m_rid = 0; reg [1:0] m_bresp = 0, m_rresp = 0; reg m_bvalid = 0, m_rvalid = 0, m_rlast = 0; reg [DW-1:0] m_rdata = 0;

    axi_xbar_Nto1 #(.N_MST(N), .ID_WIDTH(IDW), .DATA_WIDTH(DW)) dut (
        .clk(clk), .rst_n(rst_n),
        .S_AWID(s_awid), .S_AWADDR(s_awaddr), .S_AWLEN(s_awlen), .S_AWSIZE({N{3'd2}}), .S_AWBURST({N{2'd1}}), .S_AWLOCK({N{1'b0}}),
        .S_AWCACHE({N{4'd0}}), .S_AWPROT({N{3'd0}}), .S_AWQOS({N{4'd0}}), .S_AWVALID(s_awvalid), .S_AWREADY(s_awready),
        .S_WDATA(s_wdata), .S_WSTRB({N*DW/8{1'b1}}), .S_WLAST(s_wlast), .S_WVALID(s_wvalid), .S_WREADY(s_wready),
        .S_BID(s_bid), .S_BRESP(s_bresp), .S_BVALID(s_bvalid), .S_BREADY(s_bready),
        .S_ARID(s_arid), .S_ARADDR(s_araddr), .S_ARLEN(s_arlen), .S_ARSIZE({N{3'd2}}), .S_ARBURST({N{2'd1}}), .S_ARLOCK({N{1'b0}}),
        .S_ARCACHE({N{4'd0}}), .S_ARPROT({N{3'd0}}), .S_ARQOS({N{4'd0}}), .S_ARVALID(s_arvalid), .S_ARREADY(s_arready),
        .S_RID(s_rid), .S_RDATA(s_rdata), .S_RRESP(s_rresp), .S_RLAST(s_rlast), .S_RVALID(s_rvalid), .S_RREADY(s_rready),
        .M_AWID(m_awid), .M_AWADDR(m_awaddr), .M_AWLEN(m_awlen), .M_AWSIZE(m_awsize), .M_AWBURST(m_awburst), .M_AWLOCK(m_awlock),
        .M_AWCACHE(m_awcache), .M_AWPROT(m_awprot), .M_AWQOS(m_awqos), .M_AWVALID(m_awvalid), .M_AWREADY(m_awready),
        .M_WDATA(m_wdata), .M_WSTRB(m_wstrb), .M_WLAST(m_wlast), .M_WVALID(m_wvalid), .M_WREADY(m_wready),
        .M_BID(m_bid), .M_BRESP(m_bresp), .M_BVALID(m_bvalid), .M_BREADY(m_bready),
        .M_ARID(m_arid), .M_ARADDR(m_araddr), .M_ARLEN(m_arlen), .M_ARSIZE(m_arsize), .M_ARBURST(m_arburst), .M_ARLOCK(m_arlock),
        .M_ARCACHE(m_arcache), .M_ARPROT(m_arprot), .M_ARQOS(m_arqos), .M_ARVALID(m_arvalid), .M_ARREADY(m_arready),
        .M_RID(m_rid), .M_RDATA(m_rdata), .M_RRESP(m_rresp), .M_RLAST(m_rlast), .M_RVALID(m_rvalid), .M_RREADY(m_rready));

    integer seed, seed0, nper, rstall, mstall;
    // 随机数:自己的线性同余(Verilator 的 $random(seed) 低位规律太强,地址几乎都落在 2 的高次幂上)。取高位,非负。
    reg [63:0] lcg_s = 64'd1;
    function integer rr; input integer d; begin lcg_s = lcg_s * 64'd6364136223846793005 + 64'd1442695040888963407; rr = lcg_s[62:32]; end endfunction

    // ---- 主口:读
    integer rd_issued [0:N-1], rd_done [0:N-1], rd_beat [0:N-1], rd_bad = 0;
    reg [31:0] rd_addr_q [0:N-1][0:63]; reg [7:0] rd_len_q [0:N-1][0:63]; integer rd_wp [0:N-1], rd_rp [0:N-1];
    // ---- 主口:写
    integer wr_issued [0:N-1], wr_done [0:N-1], w_left [0:N-1]; reg w_act [0:N-1];
    integer m, cyc = 0;
    reg [N-1:0] s_arready_q = 0, s_awready_q = 0, s_wready_q = 0;   // 上一个上升沿上各口的握手
    integer idle = 0;
    initial begin
        if (!$value$plusargs("seed=%d", seed)) seed = 1;
        seed0 = seed; lcg_s = 64'd1000003 * seed + 64'd77;
        if (!$value$plusargs("n=%d", nper)) nper = 200;
        if (!$value$plusargs("rstall=%d", rstall)) rstall = 60;
        if (!$value$plusargs("mstall=%d", mstall)) mstall = 30;
        for (m = 0; m < N; m = m + 1) begin
            rd_issued[m] = 0; rd_done[m] = 0; rd_beat[m] = 0; rd_wp[m] = 0; rd_rp[m] = 0;
            wr_issued[m] = 0; wr_done[m] = 0; w_left[m] = 0; w_act[m] = 0;
        end
        repeat (5) @(posedge clk); rst_n = 1;
    end

    always @(negedge clk) if (rst_n) begin
        cyc = cyc + 1;
        for (m = 0; m < N; m = m + 1) begin
            // AR:握手了就撤;没有在发、还没发够就随机发一笔(VALID 期间内容不变)
            if (s_arvalid[m] && s_arready_q[m]) s_arvalid[m] = 0;
            if (!s_arvalid[m] && rd_issued[m] < nper && (rd_wp[m] - rd_rp[m]) < 32 && rr(0) % 4 == 0) begin
                s_araddr[m*32 +: 32] = 32'h1000_0000 * (m + 1) + (rr(0) % 4096) * 4;
                s_arlen[m*8 +: 8] = rr(0) % 4; s_arid[m*IDW +: IDW] = rr(0) % 2; s_arvalid[m] = 1;
                rd_addr_q[m][rd_wp[m] % 64] = s_araddr[m*32 +: 32]; rd_len_q[m][rd_wp[m] % 64] = s_arlen[m*8 +: 8];
                rd_wp[m] = rd_wp[m] + 1; rd_issued[m] = rd_issued[m] + 1;
            end
            s_rready[m] = (rr(0) % 128) >= mstall;
            // AW + W:AW 握手后 W 跟着发完;AW 和第一拍 W 同时备好
            if (s_awvalid[m] && s_awready_q[m]) s_awvalid[m] = 0;
            if (s_wvalid[m] && s_wready_q[m]) begin
                if (w_left[m] == 0) begin s_wvalid[m] = 0; s_wlast[m] = 0; w_act[m] = 0; end
                else begin w_left[m] = w_left[m] - 1; s_wdata[m*DW +: DW] = s_wdata[m*DW +: DW] + 1; s_wlast[m] = (w_left[m] == 0); end
            end
            if (!w_act[m] && !s_awvalid[m] && wr_issued[m] < nper && rr(0) % 4 == 0) begin
                s_awaddr[m*32 +: 32] = 32'h2000_0000 * (m + 1) + (rr(0) % 4096) * 4;
                s_awlen[m*8 +: 8] = rr(0) % 4; s_awid[m*IDW +: IDW] = rr(0) % 2; s_awvalid[m] = 1;
                w_left[m] = s_awlen[m*8 +: 8]; s_wvalid[m] = 1; s_wlast[m] = (w_left[m] == 0); s_wdata[m*DW +: DW] = 0; w_act[m] = 1;
                wr_issued[m] = wr_issued[m] + 1;
            end
            s_bready[m] = (rr(0) % 128) >= mstall;
        end
    end
    // 上游在下降沿看到的 READY(组合的)要在下一个上升沿才算握手:在上升沿锁一份(声明在前面)
    always @(posedge clk) begin
        s_arready_q <= s_arvalid & s_arready; s_awready_q <= s_awvalid & s_awready; s_wready_q <= s_wvalid & s_wready;
        for (m = 0; m < N; m = m + 1) begin
            if (s_rvalid[m] && s_rready[m]) begin
                if (s_rdata[m*DW +: DW] !== rd_addr_q[m][rd_rp[m] % 64] + rd_beat[m]) rd_bad = rd_bad + 1;
                if (s_rlast[m]) begin rd_rp[m] = rd_rp[m] + 1; rd_beat[m] = 0; rd_done[m] = rd_done[m] + 1; end
                else rd_beat[m] = rd_beat[m] + 1;
            end
            if (s_bvalid[m] && s_bready[m]) wr_done[m] = wr_done[m] + 1;
        end
    end

    // ---- 从机
    reg [31:0] sar_addr [0:255]; reg [7:0] sar_len [0:255]; reg [IDW-1:0] sar_id [0:255]; integer sar_wp = 0, sar_rp = 0, sr_beat = 0;
    reg r_hs = 0, b_hs = 0;
    reg [IDW-1:0] sb_id [0:255]; integer sb_wp = 0, sb_rp = 0; reg [IDW-1:0] saw_id [0:255]; integer saw_wp = 0, saw_rp = 0;
    always @(negedge clk) if (rst_n) begin
        m_arready = (rr(0) % 128) >= rstall;
        m_awready = (rr(0) % 128) >= rstall;
        m_wready  = (rr(0) % 128) >= rstall / 2;
        if (m_rvalid && r_hs) m_rvalid = 0;   // 握手在上升沿锁下来,这里才撤
        if (m_bvalid && b_hs) m_bvalid = 0;
        if (!m_rvalid && sar_rp != sar_wp) begin
            m_rvalid = 1; m_rid = sar_id[sar_rp % 256]; m_rdata = sar_addr[sar_rp % 256] + sr_beat; m_rlast = (sr_beat == sar_len[sar_rp % 256]);
        end
        if (!m_bvalid && sb_rp != sb_wp) begin m_bvalid = 1; m_bid = sb_id[sb_rp % 256]; end
    end
    always @(posedge clk) if (rst_n) begin
        if (m_arvalid && m_arready) begin sar_addr[sar_wp % 256] = m_araddr; sar_len[sar_wp % 256] = m_arlen; sar_id[sar_wp % 256] = m_arid; sar_wp = sar_wp + 1; end
        if (m_awvalid && m_awready) begin saw_id[saw_wp % 256] = m_awid; saw_wp = saw_wp + 1; end
        if (m_wvalid && m_wready && m_wlast) begin sb_id[sb_wp % 256] = saw_id[saw_rp % 256]; saw_rp = saw_rp + 1; sb_wp = sb_wp + 1; end
        r_hs <= m_rvalid && m_rready; b_hs <= m_bvalid && m_bready;
        if (m_rvalid && m_rready) begin
            if (m_rlast) begin sar_rp = sar_rp + 1; sr_beat = 0; end else sr_beat = sr_beat + 1;
        end
        if (m_bvalid && m_bready) sb_rp = sb_rp + 1;
    end

    // ---- 结束
    integer done_all, k2, last_prog = 0, prog = 0;
    always @(posedge clk) begin
        done_all = 1; prog = 0;
        for (k2 = 0; k2 < N; k2 = k2 + 1) begin
            if (rd_done[k2] < nper || wr_done[k2] < nper) done_all = 0;
            prog = prog + rd_done[k2] + wr_done[k2];
        end
        if (prog != last_prog) begin last_prog = prog; idle = 0; end else idle = idle + 1;
        if (rst_n && (done_all || idle > 20000)) begin
            $display("lean_xbar: seed=%0d rstall=%0d mstall=%0d: 读 %0d/%0d/%0d 写 %0d/%0d/%0d(每口应 %0d),读数据错 %0d 拍%s",
                     seed0, rstall, mstall, rd_done[0], rd_done[1], rd_done[2], wr_done[0], wr_done[1], wr_done[2], nper, rd_bad,
                     done_all ? "" : "  ★卡住");
            if (done_all && rd_bad == 0) $display("LEAN-COSIM xbar: PASS"); else $display("LEAN-COSIM xbar: FAIL");
            $finish;
        end
    end
endmodule
