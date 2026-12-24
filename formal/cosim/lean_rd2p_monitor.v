// lean_rd2p_monitor —— 512 位读口拆两路 axi_rd_2path 的监视器(第五十六轮):只读,文件末尾 bind 到 axi_rd_2path。
//   规格是 formal/AivadoFormal/Rd2Path.lean。监视器自己记:上游第 k 笔该去第 k mod 2 条路(sel_eq)、每条路收到的 256 位拍,
//   上游出口按「上游次序 + 两拍拼一拍、先来的在低半」该出什么(merge_correct / pair_bursts),逐项比:
//     A1  下游第 j 笔 AR = 这条路上第 j 笔上游 AR(同一首地址、arlen = 2·(len+1) − 1)        A2  上游 64 字节对齐、上下游都不跨 4 KB
//     A3  下游 ARVALID 拉起之后到握手前地址 / 长度不变
//     D1  上游每拍 RDATA = 规格的那两拍拼起来,RLAST 恰在每笔最后一拍                         D2  上游 RVALID 拉起没握手时下一拍仍有效、数据不变
//     F1  下游 RVALID 时 RREADY 恒 1(push_room:预留保证不反压)                              F2  每条路已收未出的 512 位项 ≤ FIFO 深度,在途笔数 ≤ 次序 FIFO 深度
//     F3  下游回的拍数不超过请求的                                                            E   结束时两条路的拍都被取走、没有半笔
//     R1  上游每拍 RRESP = 拼成这一拍的两拍下游 RRESP 里较重的那个(Rd2Path.lean 的 worst / pair_resp;2026-12-09 前恒 OKAY)
//   违例当场打一行 MXTB ERROR(run_mx_acc.sh 据此判 FAIL)并结束仿真;仿真结束时把一行总结追加到 `RD2P_LOG(编译宏,run_rd2p.sh 给)。
`ifndef RD2P_LOG
`define RD2P_LOG "/dev/null"
`endif
module lean_rd2p_monitor #(parameter integer FD = 128, parameter integer OD = 8) (
    input clk, input rst_n,
    input [31:0] s_araddr, input [7:0] s_arlen, input s_arvalid, input s_arready,
    input [511:0] s_rdata, input s_rlast, input s_rvalid, input s_rready,
    input [31:0] m0_araddr, input [7:0] m0_arlen, input m0_arvalid, input m0_arready,
    input [255:0] m0_rdata, input [1:0] m0_rresp, input m0_rvalid, input m0_rready,
    input [31:0] m1_araddr, input [7:0] m1_arlen, input m1_arvalid, input m1_arready,
    input [255:0] m1_rdata, input [1:0] m1_rresp, input m1_rvalid, input m1_rready,
    input [1:0] s_rresp
);
    localparam QA = 64, QB = 1024;
    // 上游 AR 的影子:全局次序(路号、len)和每条路的期望 AR
    reg        o_path [0:QA-1]; reg [7:0] o_len [0:QA-1]; integer o_wp = 0, o_rp = 0;
    reg [31:0] e_addr [0:1][0:QA-1]; reg [7:0] e_len [0:1][0:QA-1]; integer e_wp [0:1], e_rp [0:1];
    // 每条路收到的 256 位拍
    reg [255:0] bq [0:1][0:QB-1]; reg [1:0] rq [0:1][0:QB-1]; integer b_wp [0:1], b_rp [0:1];
    integer req_beats [0:1], got_beats [0:1], held [0:1];   // 请求的 256 位拍、收到的、已收未出的 512 位项
    integer k_sel = 0, beat = 0, nar = 0, nr = 0, maxheld = 0, maxord = 0;
    integer nA1 = 0, nA2 = 0, nA3 = 0, nD1 = 0, nD2 = 0, nF1 = 0, nF2 = 0, nF3 = 0, nE = 0, nR1 = 0, nerr = 0;
    reg [1:0] wr;
    reg [31:0] pa0, pa1; reg [7:0] pl0, pl1; reg pv0 = 0, pv1 = 0;
    reg [511:0] prd; reg pstall = 0;
    reg [1023:0] dir;
    integer p, fd;
    initial begin
        e_wp[0] = 0; e_wp[1] = 0; e_rp[0] = 0; e_rp[1] = 0; b_wp[0] = 0; b_wp[1] = 0; b_rp[0] = 0; b_rp[1] = 0;
        req_beats[0] = 0; req_beats[1] = 0; got_beats[0] = 0; got_beats[1] = 0; held[0] = 0; held[1] = 0;
        if (!$value$plusargs("dir=%s", dir)) dir = "?";
    end
    // 第一次违例就结束仿真(final 块照样写总结):变异常常让台卡到超时(4M 次轮询),等不起
    task err(input [8*24-1:0] tag, input integer n);
        begin
            if (n <= 3) $display("MXTB ERROR: LEAN-MON rd2p %0s (#%0d) at AR %0d / R %0d", tag, n, nar, nr);
            $finish;
        end
    endtask

    task dn_ar(input integer pp, input [31:0] a, input [7:0] l);
        begin
            if (e_rp[pp] == e_wp[pp] || a !== e_addr[pp][e_rp[pp] % QA] || {24'd0, l} + 1 !== 2 * ({24'd0, e_len[pp][e_rp[pp] % QA]} + 1)) begin
                nA1 = nA1 + 1; err("A1 route/len", nA1);
                if (nA1 <= 3) $display("  path %0d: addr %h len %0d, expected %h len %0d (queued %0d)", pp, a, l,
                                       e_addr[pp][e_rp[pp] % QA], 2 * (e_len[pp][e_rp[pp] % QA] + 1) - 1, e_wp[pp] - e_rp[pp]);
            end
            if (e_rp[pp] != e_wp[pp]) e_rp[pp] = e_rp[pp] + 1;
            if (a % 4096 + 32 * (l + 1) > 4096) begin nA2 = nA2 + 1; err("A2 dn 4KB", nA2); end
            req_beats[pp] = req_beats[pp] + l + 1;
        end
    endtask
    task dn_r(input integer pp, input [255:0] d, input [1:0] r);
        begin
            bq[pp][b_wp[pp] % QB] = d; rq[pp][b_wp[pp] % QB] = r; b_wp[pp] = b_wp[pp] + 1;
            got_beats[pp] = got_beats[pp] + 1;
            if (got_beats[pp] > req_beats[pp]) begin nF3 = nF3 + 1; err("F3 extra beat", nF3); end
        end
    endtask

    always @(posedge clk) if (rst_n) begin
        // ---- 上游 AR ----
        if (s_arvalid & s_arready) begin
            nar = nar + 1;
            p = k_sel % 2; k_sel = k_sel + 1;
            o_path[o_wp % QA] = p; o_len[o_wp % QA] = s_arlen; o_wp = o_wp + 1;
            e_addr[p][e_wp[p] % QA] = s_araddr; e_len[p][e_wp[p] % QA] = s_arlen; e_wp[p] = e_wp[p] + 1;
            held[p] = held[p] + s_arlen + 1;
            if (held[p] > FD) begin nF2 = nF2 + 1; err("F2 fifo bound", nF2); end
            if (held[p] > maxheld) maxheld = held[p];
            if (o_wp - o_rp > OD) begin nF2 = nF2 + 1; err("F2 order bound", nF2); end
            if (o_wp - o_rp > maxord) maxord = o_wp - o_rp;
            if (s_araddr[5:0] != 0 || s_araddr % 4096 + 64 * (s_arlen + 1) > 4096) begin nA2 = nA2 + 1; err("A2 up align/4KB", nA2); end
        end
        // ---- 下游 AR(稳定性 + 次序)----
        if (pv0 && (!m0_arvalid || m0_araddr !== pa0 || m0_arlen !== pl0)) begin nA3 = nA3 + 1; err("A3 m0 AR unstable", nA3); end
        if (pv1 && (!m1_arvalid || m1_araddr !== pa1 || m1_arlen !== pl1)) begin nA3 = nA3 + 1; err("A3 m1 AR unstable", nA3); end
        pv0 = m0_arvalid & ~m0_arready; pa0 = m0_araddr; pl0 = m0_arlen;
        pv1 = m1_arvalid & ~m1_arready; pa1 = m1_araddr; pl1 = m1_arlen;
        if (m0_arvalid & m0_arready) dn_ar(0, m0_araddr, m0_arlen);
        if (m1_arvalid & m1_arready) dn_ar(1, m1_araddr, m1_arlen);
        // ---- 下游 R ----
        if (m0_rvalid & ~m0_rready) begin nF1 = nF1 + 1; err("F1 m0 backpressure", nF1); end
        if (m1_rvalid & ~m1_rready) begin nF1 = nF1 + 1; err("F1 m1 backpressure", nF1); end
        if (m0_rvalid & m0_rready) dn_r(0, m0_rdata, m0_rresp);
        if (m1_rvalid & m1_rready) dn_r(1, m1_rdata, m1_rresp);
        // ---- 上游 R ----
        if (pstall && (!s_rvalid || s_rdata !== prd)) begin nD2 = nD2 + 1; err("D2 R unstable", nD2); end
        pstall = s_rvalid & ~s_rready; prd = s_rdata;
        if (s_rvalid & s_rready) begin
            nr = nr + 1;
            if (o_rp == o_wp) begin nD1 = nD1 + 1; err("D1 R without AR", nD1); end
            else begin
                p = o_path[o_rp % QA];
                if (b_wp[p] - b_rp[p] < 2 || s_rdata !== {bq[p][(b_rp[p] + 1) % QB], bq[p][b_rp[p] % QB]}
                    || s_rlast !== (beat == o_len[o_rp % QA])) begin
                    nD1 = nD1 + 1; err("D1 data/last", nD1);
                    if (nD1 <= 3) $display("  burst %0d (path %0d) beat %0d of %0d: rlast=%0d, beats on path %0d", o_rp, p, beat,
                                           o_len[o_rp % QA] + 1, s_rlast, b_wp[p] - b_rp[p]);
                end
                if (b_wp[p] - b_rp[p] >= 2) begin
                    wr = (rq[p][(b_rp[p] + 1) % QB] > rq[p][b_rp[p] % QB]) ? rq[p][(b_rp[p] + 1) % QB] : rq[p][b_rp[p] % QB];
                    if (wr != 2'b00) nerr = nerr + 1;
                    if (s_rresp !== wr) begin nR1 = nR1 + 1; err("R1 rresp merge", nR1); end
                end
                b_rp[p] = b_rp[p] + 2; held[p] = held[p] - 1;
                if (beat == o_len[o_rp % QA]) begin beat = 0; o_rp = o_rp + 1; end else beat = beat + 1;
            end
        end
    end
    final if (nar > 0) begin
        if (o_rp != o_wp || b_rp[0] != b_wp[0] || b_rp[1] != b_wp[1] || e_rp[0] != e_wp[0] || e_rp[1] != e_wp[1]) begin
            nE = nE + 1;
            $display("MXTB ERROR: LEAN-MON rd2p E: bursts left %0d, path beats left %0d / %0d, ARs not forwarded %0d / %0d",
                     o_wp - o_rp, b_wp[0] - b_rp[0], b_wp[1] - b_rp[1], e_wp[0] - e_rp[0], e_wp[1] - e_rp[1]);
        end
        fd = $fopen(`RD2P_LOG, "a");
        $fdisplay(fd, "LEAN-MON rd2p %0s: up AR=%0d R=%0d | path0 AR=%0d beats=%0d path1 AR=%0d beats=%0d | max held %0d/%0d, max bursts %0d/%0d | err beats %0d | A1=%0d A2=%0d A3=%0d D1=%0d D2=%0d F1=%0d F2=%0d F3=%0d R1=%0d E=%0d | %0s",
                  dir, nar, nr, e_wp[0], got_beats[0], e_wp[1], got_beats[1], maxheld, FD, maxord, OD, nerr,
                  nA1, nA2, nA3, nD1, nD2, nF1, nF2, nF3, nR1, nE,
                  (nA1 + nA2 + nA3 + nD1 + nD2 + nF1 + nF2 + nF3 + nR1 + nE == 0) ? "PASS" : "FAIL");
        $fclose(fd);
    end
endmodule

bind axi_rd_2path lean_rd2p_monitor #(.FD(FIFO_DEPTH), .OD(ORD_DEPTH)) u_lean_rd2p (
    .clk(clk_i), .rst_n(~rst_i),
    .s_araddr(s_araddr_i), .s_arlen(s_arlen_i), .s_arvalid(s_arvalid_i), .s_arready(s_arready_o),
    .s_rdata(s_rdata_o), .s_rresp(s_rresp_o), .s_rlast(s_rlast_o), .s_rvalid(s_rvalid_o), .s_rready(s_rready_i),
    .m0_araddr(m0_araddr_o), .m0_arlen(m0_arlen_o), .m0_arvalid(m0_arvalid_o), .m0_arready(m0_arready_i),
    .m0_rdata(m0_rdata_i), .m0_rresp(m0_rresp_i), .m0_rvalid(m0_rvalid_i), .m0_rready(m0_rready_o),
    .m1_araddr(m1_araddr_o), .m1_arlen(m1_arlen_o), .m1_arvalid(m1_arvalid_o), .m1_arready(m1_arready_i),
    .m1_rdata(m1_rdata_i), .m1_rresp(m1_rresp_i), .m1_rvalid(m1_rvalid_i), .m1_rready(m1_rready_o)
);
