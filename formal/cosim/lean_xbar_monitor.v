`timescale 1ns/1ps
//=================================================================
// lean_xbar_monitor —— 汇流模块 common/axi/axi_xbar_Nto1.v 的监视器(formal/README.md §2.17)。只读。文件末尾用 bind 挂到设计里
//   【每一个】axi_xbar_Nto1 实例上(平铺顶层的 u_data_xbar、融合壳的 u_op_xbar)。每个实例结束时打一行,行首 LEAN-MON xbar,带层次路径。
//   对应 formal/AivadoFormal/Xbar.lean。
//
//     X1  上游某个口的 AW 握了手(S_AWVALID & S_AWREADY),而下游这一拍没有 AW 握手 —— 这个 AW 被吃掉了(xw_lost_reachable);
//     X1r 同样的事在 AR 上(RTL 里读侧给上游的 ARREADY 带着下游的握手,应当永远是 0);
//     X2 / X3  下游的 AW / AR 在 VALID 而没有 READY 的下一拍换了内容或者撤了 VALID(仲裁在握手前不锁定,xb_grant_not_stable)—— 只计数;
//     X4  上游某个口的 W 被收下时,这个口没有「AW 已握手、WLAST 还没握手」的写(公共访存接口的前提 (D));
//     X5  B 送给的口不是「最早那一笔还没回 B 的写」的来源口(影子队列;xw_b_route);
//     X6  R 送给的口不是「最早那一笔还没读完的读」的来源口;X7 那一笔读的拍数与它的 ARLEN 不符(RLAST 的位置);
//     另报:两个 ID 队列里最多几项(深 16)、队列满的拍数、各口 AW / AR 的笔数、一个口举着 ARVALID 最长等了几拍。
//   判据:X1 = X1r = X2 = X3 = X4 = X5 = X6 = X7 = 0 时 PASS(RTL 的仲裁在握手前锁定,所以 X2 / X3 也进判据)。
//=================================================================
module lean_xbar_monitor #(parameter integer N = 3, parameter integer IDW = 4) (
    input clk, input rst_n,
    input [N-1:0] s_awvalid, input [N-1:0] s_awready, input [N-1:0] s_wvalid, input [N-1:0] s_wready, input [N-1:0] s_wlast,
    input [N-1:0] s_bvalid, input [N-1:0] s_bready,
    input [N-1:0] s_arvalid, input [N-1:0] s_arready, input [N*8-1:0] s_arlen,
    input [N-1:0] s_rvalid, input [N-1:0] s_rready,
    input m_awvalid, input m_awready, input [31:0] m_awaddr, input [7:0] m_awlen, input [IDW-1:0] m_awid,
    input m_wvalid, input m_wready, input m_wlast, input m_bvalid, input m_bready,
    input m_arvalid, input m_arready, input [31:0] m_araddr, input [7:0] m_arlen, input [IDW-1:0] m_arid,
    input m_rvalid, input m_rready, input m_rlast,
    input awq_full, input arq_full
);
    localparam QN = 64;
    integer wq_src [0:QN-1]; integer wq_wp = 0, wq_rp = 0, wq_n = 0;
    integer rq_src [0:QN-1]; integer rq_len [0:QN-1]; integer rq_wp = 0, rq_rp = 0, rq_n = 0;
    integer open_w [0:N-1];       // 每个口:AW 已握手(上游一侧)− WLAST 已握手
    integer n_aw [0:N-1]; integer n_ar [0:N-1]; integer ar_wait [0:N-1];
    integer X1 = 0, X1r = 0, X2 = 0, X3 = 0, X4 = 0, X5 = 0, X6 = 0, X7 = 0;
    integer max_wq = 0, max_rq = 0, n_awfull = 0, n_arfull = 0, max_arwait = 0, rbeats = 0, k, src;
    integer first_x1_t = -1, cyc = 0;
    reg        p_awv = 0, p_arv = 0;            // 上一拍:VALID 而没有 READY
    reg [31:0] p_awaddr = 0, p_araddr = 0; reg [7:0] p_awlen = 0, p_arlen = 0; reg [IDW-1:0] p_awid = 0, p_arid = 0;
    reg        any_saw, any_sar;
    integer    total = 0;
    initial for (k = 0; k < N; k = k + 1) begin open_w[k] = 0; n_aw[k] = 0; n_ar[k] = 0; ar_wait[k] = 0; end

    always @(posedge clk) begin
        if (!rst_n) begin
            wq_wp = 0; wq_rp = 0; wq_n = 0; rq_wp = 0; rq_rp = 0; rq_n = 0; rbeats = 0; p_awv = 0; p_arv = 0;
            for (k = 0; k < N; k = k + 1) begin open_w[k] = 0; ar_wait[k] = 0; end
        end else begin
            cyc = cyc + 1;
            // ---- 保持 ----
            if (p_awv && !(m_awvalid && m_awaddr == p_awaddr && m_awlen == p_awlen && m_awid == p_awid)) X2 = X2 + 1;
            if (p_arv && !(m_arvalid && m_araddr == p_araddr && m_arlen == p_arlen && m_arid == p_arid)) X3 = X3 + 1;
            p_awv = m_awvalid && !m_awready; p_awaddr = m_awaddr; p_awlen = m_awlen; p_awid = m_awid;
            p_arv = m_arvalid && !m_arready; p_araddr = m_araddr; p_arlen = m_arlen; p_arid = m_arid;
            // ---- B / R:先按这一拍开始时的影子核对(这一拍刚握手的 AW / AR 的响应不可能同拍回来)----
            for (k = 0; k < N; k = k + 1) begin
                if (s_bvalid[k] && s_bready[k]) begin
                    if (wq_n == 0 || wq_src[wq_rp] != k) X5 = X5 + 1;
                    if (wq_n > 0) begin wq_rp = (wq_rp + 1) % QN; wq_n = wq_n - 1; end
                end
                if (s_rvalid[k] && s_rready[k]) begin
                    if (rq_n == 0 || rq_src[rq_rp] != k) X6 = X6 + 1;
                    if (rq_n > 0) begin
                        if (m_rlast != (rbeats == rq_len[rq_rp])) X7 = X7 + 1;
                        if (m_rlast) begin rq_rp = (rq_rp + 1) % QN; rq_n = rq_n - 1; rbeats = 0; end
                        else rbeats = rbeats + 1;
                    end
                end
            end
            // ---- W:要有开着的写 ----
            for (k = 0; k < N; k = k + 1)
                if (s_wvalid[k] && s_wready[k]) begin
                    if (open_w[k] <= 0) X4 = X4 + 1;
                    if (s_wlast[k]) open_w[k] = open_w[k] - 1;
                end
            // ---- AW / AR ----
            any_saw = 0; any_sar = 0; src = -1;
            for (k = 0; k < N; k = k + 1) begin
                if (s_awvalid[k] && s_awready[k]) begin
                    any_saw = 1; src = k; n_aw[k] = n_aw[k] + 1; open_w[k] = open_w[k] + 1;
                end
            end
            if (any_saw && !(m_awvalid && m_awready)) begin X1 = X1 + 1; if (first_x1_t < 0) first_x1_t = cyc; end
            if (m_awvalid && m_awready) begin
                wq_src[wq_wp] = src; wq_wp = (wq_wp + 1) % QN; wq_n = wq_n + 1;
                if (wq_n > max_wq) max_wq = wq_n;
            end
            src = -1;
            for (k = 0; k < N; k = k + 1) begin
                if (s_arvalid[k] && s_arready[k]) begin any_sar = 1; src = k; n_ar[k] = n_ar[k] + 1; ar_wait[k] = 0; end
                else if (s_arvalid[k]) begin ar_wait[k] = ar_wait[k] + 1; if (ar_wait[k] > max_arwait) max_arwait = ar_wait[k]; end
                else ar_wait[k] = 0;
            end
            if (any_sar && !(m_arvalid && m_arready)) X1r = X1r + 1;
            if (m_arvalid && m_arready) begin
                rq_src[rq_wp] = src; rq_len[rq_wp] = (src >= 0) ? s_arlen[src*8 +: 8] : 0; rq_wp = (rq_wp + 1) % QN; rq_n = rq_n + 1;
                if (rq_n > max_rq) max_rq = rq_n;
            end
            if (awq_full) n_awfull = n_awfull + 1;
            if (arq_full) n_arfull = n_arfull + 1;
        end
    end

    final begin
        total = 0;
        for (k = 0; k < N; k = k + 1) total = total + n_aw[k] + n_ar[k];
        if (total > 0) begin
            $write("LEAN-MON xbar %m: N=%0d | AW per port:", N);
            for (k = 0; k < N; k = k + 1) $write(" %0d", n_aw[k]);
            $write(" | AR per port:");
            for (k = 0; k < N; k = k + 1) $write(" %0d", n_ar[k]);
            $display(" | most in write-ID queue %0d, read-ID queue %0d (depth 16); queue-full cycles %0d / %0d | longest AR wait %0d | X1=%0d X1r=%0d X4=%0d X5=%0d X6=%0d X7=%0d | AW changed while waiting X2=%0d, AR X3=%0d | first X1 at cycle %0d",
                     max_wq, max_rq, n_awfull, n_arfull, max_arwait, X1, X1r, X4, X5, X6, X7, X2, X3, first_x1_t);
            // RTL 的仲裁在握手前锁定,X2 / X3 也进判据。
            if (X1 == 0 && X1r == 0 && X2 == 0 && X3 == 0 && X4 == 0 && X5 == 0 && X6 == 0 && X7 == 0) $display("LEAN-MON xbar %m: PASS");
            else $display("LEAN-MON xbar %m: FAIL");
        end
    end
endmodule

bind axi_xbar_Nto1 lean_xbar_monitor #(.N(N_MST), .IDW(ID_WIDTH)) u_lean_xbar (
    .clk(clk), .rst_n(rst_n),
    .s_awvalid(S_AWVALID), .s_awready(S_AWREADY), .s_wvalid(S_WVALID), .s_wready(S_WREADY), .s_wlast(S_WLAST),
    .s_bvalid(S_BVALID), .s_bready(S_BREADY),
    .s_arvalid(S_ARVALID), .s_arready(S_ARREADY), .s_arlen(S_ARLEN), .s_rvalid(S_RVALID), .s_rready(S_RREADY),
    .m_awvalid(M_AWVALID), .m_awready(M_AWREADY), .m_awaddr(M_AWADDR), .m_awlen(M_AWLEN), .m_awid(M_AWID),
    .m_wvalid(M_WVALID), .m_wready(M_WREADY), .m_wlast(M_WLAST), .m_bvalid(M_BVALID), .m_bready(M_BREADY),
    .m_arvalid(M_ARVALID), .m_arready(M_ARREADY), .m_araddr(M_ARADDR), .m_arlen(M_ARLEN), .m_arid(M_ARID),
    .m_rvalid(M_RVALID), .m_rready(M_RREADY), .m_rlast(M_RLAST),
    .awq_full(awq_full), .arq_full(arq_full));
