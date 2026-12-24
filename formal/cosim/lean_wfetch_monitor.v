// lean_wfetch_monitor —— 卷积权重取数计数器 conv_fsm_wt 的监视器(WtFetch.lean;formal/README.md §2.29):只读,文件末尾 bind 到 conv_fsm_wt(INT8 / FP16 两档共用)。
//   规格是 formal/AivadoFormal/WtFetch.lean:一条像素条要读 W = (Co − 1)·R·T + R·LL 行(R = Ky·Kx·⌈CHin/TIN⌉,
//   LL = 最后一组的通道数 = chout_max_chan_in − (Co − 1)·T + 1),第 k 次握手读第 k mod W 行(wt_inv_step:地址就是条内编号),
//   编号拆成 (co, j, t):co = 行号 / (R·T)、组内 j = 余数 / len(co)、t = 余数 mod len(co)。比:
//     W1  rd_wt_addr = k mod W
//     W2  rd_wt_last_comb 恰在 t = len(co) − 1(一个 tap 的那几行读完)
//     W3  done 恰在 k = S·W − 1(wt_done_iff)
//     W4  chout_grp_base_o(给逐通道参数用的组首通道号)= co·T
//   结束时(有过握手)打一行 LEAN-MON wfetch <实例>: … PASS / FAIL。
module lean_wfetch_monitor #(
    parameter TOUT = 8, parameter LOG2_TOUT = 3, parameter LOG2_TIN = 4, parameter LOG2_WT_BUF_DEPTH = 13,
    parameter log2_K = 8, parameter log2_CH = 16, parameter log2_W = 16, parameter log2_H = 16
) (
    input                                  clk,
    input                                  rst_n,
    input                                  start,
    input                                  done,
    input  [log2_K-1:0]                    Kx,
    input  [log2_K-1:0]                    Ky,
    input  [log2_CH-LOG2_TIN-1:0]          CHin_div_Tin,
    input  [log2_CH-LOG2_TOUT-1:0]         chout_per_split,
    input  [log2_CH-1:0]                   chout_max_chan_in,
    input  [(log2_W+log2_H-LOG2_TOUT-1):0] Hout_x_Wout_div_Tout,
    input                                  vld,
    input                                  rdy,
    input  [LOG2_WT_BUF_DEPTH-1:0]         addr,
    input                                  last_comb,
    input  [log2_CH-1:0]                   grp_base
);
    reg  [63:0] k;
    wire [63:0] T   = TOUT;
    wire [63:0] R   = Kx * Ky * CHin_div_Tin;
    wire [63:0] Co  = chout_per_split;
    wire [63:0] LL  = chout_max_chan_in - (Co - 64'd1) * T + 64'd1;
    wire [63:0] W   = (Co - 64'd1) * R * T + R * LL;
    wire [63:0] S   = Hout_x_Wout_div_Tout;
    reg  [63:0] rr, co, off, len, t;
    always @(*) begin
        rr  = k % W;
        co  = rr / (R * T); if (co > Co - 64'd1) co = Co - 64'd1;
        off = rr - co * R * T;
        len = (co == Co - 64'd1) ? LL : T;
        t   = off % len;
    end
    wire hs = vld & rdy;
    integer nhs = 0, nrun = 0, nW1 = 0, nW2 = 0, nW3 = 0, nW4 = 0;
    always @(posedge clk or negedge rst_n)
        if (~rst_n) k <= 64'd0;
        else if (start) k <= 64'd0;
        else if (hs) k <= (k + 64'd1 == S * W) ? 64'd0 : k + 64'd1;

    always @(posedge clk) if (rst_n && !start && hs) begin
        nhs = nhs + 1;
        if ({{(64-LOG2_WT_BUF_DEPTH){1'b0}}, addr} !== rr) begin
            nW1 = nW1 + 1;
            if (nW1 <= 3) $display("LEAN-MON wfetch W1 %m: handshake %0d (row %0d of %0d per stripe): addr=%0d", k, rr, W, addr);
        end
        if (last_comb !== (t + 64'd1 == len)) begin
            nW2 = nW2 + 1;
            if (nW2 <= 3) $display("LEAN-MON wfetch W2 %m: handshake %0d: last_comb=%b, spec t=%0d of %0d", k, last_comb, t, len);
        end
        if (done !== (k + 64'd1 == S * W)) begin
            nW3 = nW3 + 1;
            if (nW3 <= 3) $display("LEAN-MON wfetch W3 %m: handshake %0d of %0d: done=%b", k, S * W, done);
        end
        if ({{(64-log2_CH){1'b0}}, grp_base} !== co * T) begin
            nW4 = nW4 + 1;
            if (nW4 <= 3) $display("LEAN-MON wfetch W4 %m: handshake %0d (group %0d): chout_grp_base_o=%0d, spec %0d", k, co, grp_base, co * T);
        end
        if (k + 64'd1 == S * W) nrun = nrun + 1;
    end

    final if (nhs > 0) begin
        $display("LEAN-MON wfetch %m: handshakes=%0d runs=%0d | W1=%0d W2=%0d W3=%0d W4=%0d", nhs, nrun, nW1, nW2, nW3, nW4);
        if (nW1 == 0 && nW2 == 0 && nW3 == 0 && nW4 == 0 && nrun > 0) $display("LEAN-MON wfetch %m: PASS");
        else                                              $display("LEAN-MON wfetch %m: FAIL");
    end
endmodule

bind conv_fsm_wt lean_wfetch_monitor #(
    .TOUT(TOUT), .LOG2_TOUT(LOG2_TOUT), .LOG2_TIN(LOG2_TIN), .LOG2_WT_BUF_DEPTH(LOG2_WT_BUF_DEPTH),
    .log2_K(log2_K), .log2_CH(log2_CH), .log2_W(log2_W), .log2_H(log2_H)
) u_lean_wfetch (
    .clk(clk), .rst_n(rst_n), .start(start), .done(done), .Kx(Kx), .Ky(Ky), .CHin_div_Tin(CHin_div_Tin),
    .chout_per_split(chout_per_split), .chout_max_chan_in(chout_max_chan_in), .Hout_x_Wout_div_Tout(Hout_x_Wout_div_Tout),
    .vld(rd_wt_addr_vld), .rdy(rd_wt_addr_rdy), .addr(rd_wt_addr), .last_comb(rd_wt_last_comb), .grp_base(chout_grp_base_o));
