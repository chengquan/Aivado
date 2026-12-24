//=================================================================
// tb_arb2_rr —— axi_rd_arb2_rr(平台 512 位读口的两家仲裁器)的单元对拍台:两个随机请求方 + 按次序回数的下游。
//   请求方:每个突发随机的 64 字节对齐地址、拍数 1..16;+busy0 / +busy1 = 那一家一直在发(发完立刻发下一个);否则随机间隔。
//     ARVALID 拉起后保持到握手(AXI)。RREADY 随机(+rstall)。各自按发出的次序记期望的 (地址, 拍数)。
//   下游:收下的突发进队列,随机延迟、随机停顿地按次序回数,一拍数据 = 16 个 32 位字,都是「地址 + 拍号 × 64」。
//   查:
//     D  每家收到的每一拍 = 自己队头那个突发的那一拍,RLAST 在最后一拍(次序、路由、拍数)
//     W  等待上界:一家的 ARVALID 拉着没被收下的期间,另一家被收下的突发数 ≤ 1(Arb2Rr.lean 的 rr_wait_one)
//     S  下游 ARVALID 拉起后到握手前不撤、地址 / 拍数不变(AXI)
//     N  每家发出的突发都收完了(没有丢、没有卡死),两家都发出过突发
//   用法:formal/cosim/run_arb2_rr.sh(几种模式各跑一次;MUT=… 编变异体)。
//=================================================================
`timescale 1ns/1ps
module tb_arb2_rr;
    reg clk = 0, rst_n = 0;
    always #5 clk = ~clk;

    wire [3:0]   s_arid  [0:1];
    reg  [31:0]  s_araddr[0:1];
    reg  [7:0]   s_arlen [0:1];
    reg          s_arvalid[0:1];
    wire         s_arready[0:1];
    wire [511:0] s_rdata [0:1];
    wire [1:0]   s_rresp [0:1];
    wire         s_rlast [0:1], s_rvalid[0:1];
    reg          s_rready[0:1];
    wire [3:0] m_arid; wire [31:0] m_araddr; wire [7:0] m_arlen; wire m_arvalid; reg m_arready;
    reg [511:0] m_rdata; reg m_rlast, m_rvalid; wire m_rready;
    assign s_arid[0] = 4'd0; assign s_arid[1] = 4'd0;

    axi_rd_arb2_rr #(.IDW(4), .DW(512), .ORD_W(3)) dut (
        .clk(clk), .rst_n(rst_n),
        .s0_arid(s_arid[0]), .s0_araddr(s_araddr[0]), .s0_arlen(s_arlen[0]), .s0_arvalid(s_arvalid[0]), .s0_arready(s_arready[0]),
        .s0_rdata(s_rdata[0]), .s0_rresp(s_rresp[0]), .s0_rlast(s_rlast[0]), .s0_rvalid(s_rvalid[0]), .s0_rready(s_rready[0]),
        .s1_arid(s_arid[1]), .s1_araddr(s_araddr[1]), .s1_arlen(s_arlen[1]), .s1_arvalid(s_arvalid[1]), .s1_arready(s_arready[1]),
        .s1_rdata(s_rdata[1]), .s1_rresp(s_rresp[1]), .s1_rlast(s_rlast[1]), .s1_rvalid(s_rvalid[1]), .s1_rready(s_rready[1]),
        .m_arid(m_arid), .m_araddr(m_araddr), .m_arlen(m_arlen), .m_arvalid(m_arvalid), .m_arready(m_arready),
        .m_rdata(m_rdata), .m_rresp(2'b00), .m_rlast(m_rlast), .m_rvalid(m_rvalid), .m_rready(m_rready)
    );

    integer seed, busy0, busy1, rstall, ncyc, i, k;
    integer nD = 0, nW = 0, nS = 0;
    // 请求方的期望队列
    reg [31:0] qa [0:1][0:255]; reg [7:0] ql [0:1][0:255];
    integer qw[0:1], qr[0:1], beat[0:1], nburst[0:1], ndone[0:1], gap[0:1], waitcnt[0:1], maxwait[0:1];
    // 下游队列
    reg [31:0] da [0:255]; reg [7:0] dl [0:255]; integer dw = 0, dr = 0, dbeat = 0, dlat = 0;
    // S 检查
    reg pv; reg [31:0] pa; reg [7:0] pl;

    function [511:0] pat(input [31:0] a, input [7:0] b);
        integer j; begin for (j = 0; j < 16; j = j + 1) pat[j*32 +: 32] = a + b * 64 + j; end
    endfunction

    initial begin
        if (!$value$plusargs("seed=%d", seed)) seed = 1;
        busy0 = $test$plusargs("busy0"); busy1 = $test$plusargs("busy1");
        if (!$value$plusargs("rstall=%d", rstall)) rstall = 30;
        if (!$value$plusargs("cyc=%d", ncyc)) ncyc = 40000;
        for (i = 0; i < 2; i = i + 1) begin
            qw[i] = 0; qr[i] = 0; beat[i] = 0; nburst[i] = 0; ndone[i] = 0; gap[i] = 0; waitcnt[i] = 0; maxwait[i] = 0;
            s_arvalid[i] = 0; s_araddr[i] = 0; s_arlen[i] = 0; s_rready[i] = 0;
        end
        m_arready = 0; m_rvalid = 0; m_rlast = 0; m_rdata = 0; pv = 0;
        repeat (5) @(posedge clk); rst_n = 1;
    end

    // ---- 请求方(驱动的信号一律非阻塞赋值,和 DUT 同一个沿不抢跑)----
    reg       nv; reg [31:0] na; reg [7:0] nl;
    always @(posedge clk) if (rst_n) begin
        for (i = 0; i < 2; i = i + 1) begin
            nv = s_arvalid[i]; na = s_araddr[i]; nl = s_arlen[i];
            // AR
            if (s_arvalid[i] && s_arready[i]) begin
                qa[i][qw[i] % 256] = s_araddr[i]; ql[i][qw[i] % 256] = s_arlen[i]; qw[i] = qw[i] + 1; nburst[i] = nburst[i] + 1;
                nv = 0;
                gap[i] = ((i == 0 ? busy0 : busy1) != 0) ? 0 : ($random(seed) & 31);
            end
            if (!nv && cyc_ok && qw[i] - qr[i] < 200) begin
                if (gap[i] > 0) gap[i] = gap[i] - 1;
                else begin
                    nv = 1;
                    na = {($random(seed) & 32'h3ffff), 6'd0} | (i << 28);
                    nl = $random(seed) & 15;
                end
            end
            s_arvalid[i] <= nv; s_araddr[i] <= na; s_arlen[i] <= nl;
            // R
            if (s_rvalid[i] && s_rready[i]) begin
                if (qw[i] == qr[i]) begin nD = nD + 1; if (nD <= 4) $display("ARB2 D: side %0d got a beat with nothing outstanding", i); end
                else begin
                    if (s_rdata[i] !== pat(qa[i][qr[i] % 256], beat[i]) || s_rlast[i] !== (beat[i] == ql[i][qr[i] % 256])) begin
                        nD = nD + 1;
                        if (nD <= 4) $display("ARB2 D @%0t: side %0d burst %0d beat %0d: data/last wrong", $time, i, qr[i], beat[i]);
                    end
                    if (beat[i] == ql[i][qr[i] % 256]) begin beat[i] = 0; qr[i] = qr[i] + 1; ndone[i] = ndone[i] + 1; end
                    else beat[i] = beat[i] + 1;
                end
            end
            s_rready[i] <= (($random(seed) & 127) >= rstall);
        end
    end
    reg cyc_ok; integer cyc = 0;
    always @(posedge clk) begin cyc = cyc + 1; cyc_ok = (cyc < ncyc); end

    // ---- W:等待上界 ----
    always @(posedge clk) if (rst_n) begin
        for (k = 0; k < 2; k = k + 1) begin
            if (m_arvalid && m_arready && dut.pick != k[0] && s_arvalid[k] && !s_arready[k]) begin
                waitcnt[k] = waitcnt[k] + 1;
                if (waitcnt[k] > maxwait[k]) maxwait[k] = waitcnt[k];
                if (waitcnt[k] > 1) begin nW = nW + 1; if (nW <= 4) $display("ARB2 W @%0t: side %0d waited %0d bursts", $time, k, waitcnt[k]); end
            end
            if (s_arvalid[k] && s_arready[k]) waitcnt[k] = 0;
        end
    end

    // ---- S:下游 AR 的稳定性 ----
    always @(posedge clk) if (rst_n) begin
        if (pv && (!m_arvalid || m_araddr != pa || m_arlen != pl)) begin nS = nS + 1; if (nS <= 4) $display("ARB2 S @%0t: ARVALID dropped or AR changed before handshake", $time); end
        pv = m_arvalid && !m_arready; pa = m_araddr; pl = m_arlen;
    end

    // ---- 下游:按次序回数(RVALID 拉起后保持到握手)----
    reg nrv;
    always @(posedge clk) if (rst_n) begin
        if (m_arvalid && m_arready) begin da[dw % 256] = m_araddr; dl[dw % 256] = m_arlen; dw = dw + 1; end
        nrv = m_rvalid;
        if (m_rvalid && m_rready) begin
            nrv = 0;
            if (dbeat == dl[dr % 256]) begin dbeat = 0; dr = dr + 1; dlat = $random(seed) & 15; end
            else dbeat = dbeat + 1;
        end
        m_arready <= (($random(seed) & 3) != 0);
        if (!nrv) begin
            if (dlat > 0) dlat = dlat - 1;
            else if (dw != dr && (($random(seed) & 7) != 0)) begin
                nrv = 1; m_rdata <= pat(da[dr % 256], dbeat); m_rlast <= (dbeat == dl[dr % 256]);
            end
        end
        m_rvalid <= nrv;
    end

    initial begin
        wait (rst_n);
        wait (cyc >= ncyc + 4000);
        if (qw[0] != qr[0] || qw[1] != qr[1]) $display("ARB2 N: outstanding at end: side0 %0d side1 %0d", qw[0] - qr[0], qw[1] - qr[1]);
        $display("ARB2: bursts side0 %0d (done %0d, max wait %0d) side1 %0d (done %0d, max wait %0d) | D=%0d W=%0d S=%0d",
                 nburst[0], ndone[0], maxwait[0], nburst[1], ndone[1], maxwait[1], nD, nW, nS);
        if (nD == 0 && nW == 0 && nS == 0 && qw[0] == qr[0] && qw[1] == qr[1] && nburst[0] > 0 && nburst[1] > 0) $display("ARB2: PASS");
        else $display("ARB2: FAIL");
        $finish;
    end
endmodule
