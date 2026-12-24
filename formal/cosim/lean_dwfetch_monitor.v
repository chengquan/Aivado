// lean_dwfetch_monitor —— 深度可分卷积引擎 dw_engine 读写命令的监视器(DwFetch.lean;formal/README.md §2.33):只读,文件末尾 bind 到 dw_engine。
//   规格是 formal/AivadoFormal/DwFetch.lean:一次调用 NG 组,每组依次读
//     权重 KK 拍(wt_base + g·wg_stride 起连续)→ 参数 PB 拍(param_base + g·pg_stride 起连续)→
//     真实输入行 0 … nreal−1(nreal = 含 padding 的 rows_total = (Hout−1)·Sy + K 行里落在 [Py, Py+Hin) 的那些;流模式 0 行),
//     第 r 行第 c 拍的地址 = in_base + g·ig_stride + r·in_line_stride + c·每拍字节(fetch_cover / merged_read_rows)。
//   写:每组按 (oy, ox) 次序,第 oy 行第 ox 拍写 out_base + g·og_stride + oy·out_line_stride + ox·每拍字节。
//   监视器不看 RTL 怎么把行拼成一笔、在哪里切块,只按上面的次序把每一拍的地址列出来,握手时逐拍比:
//     R1  读命令不跨 4 KB 页                         R2  读命令每一拍的地址 = 规格的下一拍
//     R3  权重 / 参数那几笔的长度 = min(剩下的拍数, 到页尾的拍数, 2^LBL)(DwFetch.lean 的 cblen,B = 32 时就是 MxRd.bursts 的切法)
//     R4  读命令包里的长度 = 引擎自己等的拍数(cur_rd_len):「拍数 − 1」字段只有 LBL 位,超过 2^LBL 拍时高位被截掉(2026-12-10 D1)
//     W1  写命令不跨页、长度 = min(这一行剩下的拍数, 到页尾的拍数, 2^LBL)   W2  写命令每一拍的地址 = 规格的下一拍
//     W3  nonposted 正好标在整次调用的最后一条写命令上           W4  两条写命令之间的数据拍数 = 前一条的长度
//     W5  写命令包里的长度 = 引擎自己要发的数据拍数(wr_chunk_len),同 R4
//     E   done 时读、写两边都正好列完(最后一组的最后一行 / 最后一拍)
//   结束时(有过调用)打一行 LEAN-MON dwfetch <实例>: … PASS / FAIL。
module lean_dwfetch_monitor #(parameter BPB = 32, parameter KK = 9, parameter PB = 2, parameter K = 3,
                              parameter LBL = 7, parameter ADW = 256) (
    input clk, input rst_n, input go, input done, input stream,
    input [31:0] in_base, input [31:0] out_base, input [31:0] wt_base, input [31:0] param_base,
    input [31:0] Win, input [31:0] Wout, input [31:0] Hout, input [31:0] Sy, input [31:0] Py, input [31:0] Hin,
    input [31:0] ils, input [31:0] ols, input [31:0] NG,
    input [31:0] igs, input [31:0] ogs, input [31:0] wgs, input [31:0] pgs,
    input rvld, input rrdy, input [LBL+63:0] rpkt,
    input wvld, input wrdy, input [2+LBL+32+ADW-1:0] wpkt,
    input [31:0] rfull, input [31:0] wfull   // 引擎内部的整笔拍数(cur_rd_len / wr_chunk_len),R4 / W5 用
);
    localparam PAGE = 4096 / BPB;
    localparam BLMAX = 1 << LBL;            // 一笔最多几拍(包里的长度字段)
    // ---- 读侧游标:组 rg,阶段 ph(0 权重 / 1 参数 / 2 行),阶段内的拍号 off(行阶段 = r·Win + c 用 rr / rc)----
    reg        on;
    integer rg, ph, off, rr, rc, nreal;
    // ---- 写侧游标 ----
    integer wg, oy, ox, dleft, wlen_prev;
    integer ncall = 0, nrd = 0, nwr = 0;
    integer nR1 = 0, nR2 = 0, nR3 = 0, nR4 = 0, nW1 = 0, nW2 = 0, nW3 = 0, nW4 = 0, nW5 = 0, nE = 0;

    function integer real_rows(input integer hout, input integer sy, input integer py, input integer hin, input integer st);
        integer tot;
        begin
            tot = (hout - 1) * sy + K;
            if (st != 0 || tot <= py) real_rows = 0;
            else real_rows = (tot - py < hin) ? tot - py : hin;
        end
    endfunction

    // 读侧:把「行阶段已列完」推到下一组的权重(或者停在最后一组的末尾)
    task settle;
        begin
            if (ph == 2 && rr >= nreal && rg + 1 < NG) begin rg = rg + 1; ph = 0; off = 0; rr = 0; rc = 0; end
        end
    endtask
    function [31:0] rd_spec(input integer dummy);
        begin
            case (ph)
                0: rd_spec = wt_base + rg * wgs + off * BPB;
                1: rd_spec = param_base + rg * pgs + off * BPB;
                default: rd_spec = in_base + rg * igs + rr * ils + rc * BPB;
            endcase
        end
    endfunction
    function [0:0] rd_more(input integer dummy);   // 规格里还有下一拍
        rd_more = (ph != 2) || (rr < nreal);
    endfunction
    task rd_adv;
        begin
            if (ph == 0) begin off = off + 1; if (off == KK) begin ph = 1; off = 0; end end
            else if (ph == 1) begin off = off + 1; if (off == PB) begin ph = 2; off = 0; end end
            else begin rc = rc + 1; if (rc == Win) begin rc = 0; rr = rr + 1; end end
            settle;
        end
    endtask

    wire [LBL-1:0] r_len = rpkt[LBL+63:64];
    wire [31:0]    r_adr = rpkt[63:32] + rpkt[31:0];
    wire           w_cmd = wpkt[2+LBL+32+ADW-1];
    wire           w_np  = wpkt[32+LBL];
    wire [LBL-1:0] w_len = wpkt[32 +: LBL];
    wire [31:0]    w_adr = wpkt[31:0];

    integer j, n, left, first2;
    reg [31:0] a, e;
    always @(posedge clk or negedge rst_n)
        if (~rst_n) on <= 0;
        else begin
            if (go) begin
                if (on) nE = nE + 1;      // 上一次调用没收尾就又开了
                on <= 1; ncall = ncall + 1;
                rg = 0; ph = 0; off = 0; rr = 0; rc = 0;
                nreal = real_rows(Hout, Sy, Py, Hin, stream);
                wg = 0; oy = 0; ox = 0; dleft = 0; wlen_prev = 0;
            end
            // ---------------- 读命令 ----------------
            if (rvld & rrdy & on) begin
                nrd = nrd + 1;
                n = r_len + 1;
                if ((r_adr % 4096) / BPB + n > PAGE) begin
                    nR1 = nR1 + 1;
                    if (nR1 <= 3) $display("LEAN-MON dwfetch R1 %m: read %0d at %h, %0d beats crosses a 4 KB page", nrd, r_adr, n);
                end
                if (n != rfull) begin
                    nR4 = nR4 + 1;
                    if (nR4 <= 3) $display("LEAN-MON dwfetch R4 %m: read %0d at %h: packet length %0d beats, engine waits for %0d (length field is %0d bits)", nrd, r_adr, n, rfull, LBL);
                end
                if (ph != 2) begin
                    left = (ph == 0 ? KK : PB) - off;
                    e = PAGE - (r_adr % 4096) / BPB;
                    if (e > BLMAX) e = BLMAX;
                    if (n != (left < e ? left : e)) begin
                        nR3 = nR3 + 1;
                        if (nR3 <= 3) $display("LEAN-MON dwfetch R3 %m: read %0d (group %0d phase %0d): %0d beats, spec %0d", nrd, rg, ph, n, (left < e ? left : e));
                    end
                end
                first2 = 1;
                for (j = 0; j < n; j = j + 1) begin
                    a = r_adr + j * BPB;
                    if (!rd_more(0)) begin
                        if (first2) begin
                            nR2 = nR2 + 1; first2 = 0;
                            if (nR2 <= 3) $display("LEAN-MON dwfetch R2 %m: read %0d beat %0d at %h: spec has no more beats (group %0d all %0d real rows read)", nrd, j, a, rg, nreal);
                        end
                    end else begin
                        e = rd_spec(0);
                        if (a !== e && first2) begin
                            nR2 = nR2 + 1; first2 = 0;
                            if (nR2 <= 3) $display("LEAN-MON dwfetch R2 %m: read %0d beat %0d at %h, spec %h (group %0d phase %0d row %0d col %0d)", nrd, j, a, e, rg, ph, rr, rc);
                        end
                        rd_adv;
                    end
                end
            end
            // ---------------- 写命令 / 数据 ----------------
            if (wvld & wrdy & on) begin
                if (w_cmd) begin
                    nwr = nwr + 1;
                    if (dleft != 0) begin
                        nW4 = nW4 + 1;
                        if (nW4 <= 3) $display("LEAN-MON dwfetch W4 %m: write cmd %0d arrives with %0d data beats of the previous one missing", nwr, dleft);
                    end
                    n = w_len + 1; dleft = n;
                    if (n != wfull) begin
                        nW5 = nW5 + 1;
                        if (nW5 <= 3) $display("LEAN-MON dwfetch W5 %m: write cmd %0d at %h: packet length %0d beats, engine sends %0d (length field is %0d bits)", nwr, w_adr, n, wfull, LBL);
                    end
                    left = (wg < NG) ? Wout - ox : 0;
                    e = PAGE - (w_adr % 4096) / BPB;
                    if (e > BLMAX) e = BLMAX;
                    if ((w_adr % 4096) / BPB + n > PAGE || n != (left < e ? left : e)) begin
                        nW1 = nW1 + 1;
                        if (nW1 <= 3) $display("LEAN-MON dwfetch W1 %m: write cmd %0d at %h: %0d beats, spec %0d (row left %0d, page left %0d)", nwr, w_adr, n, (left < e ? left : e), left, e);
                    end
                    first2 = 1;
                    for (j = 0; j < n; j = j + 1) begin
                        a = w_adr + j * BPB;
                        e = out_base + wg * ogs + oy * ols + ox * BPB;
                        if ((wg >= NG || a !== e) && first2) begin
                            nW2 = nW2 + 1; first2 = 0;
                            if (nW2 <= 3) $display("LEAN-MON dwfetch W2 %m: write cmd %0d beat %0d at %h, spec %h (group %0d row %0d col %0d)", nwr, j, a, e, wg, oy, ox);
                        end
                        ox = ox + 1;
                        if (ox == Wout) begin ox = 0; oy = oy + 1; if (oy == Hout) begin oy = 0; wg = wg + 1; end end
                    end
                    if (w_np !== (wg == NG && oy == 0 && ox == 0)) begin
                        nW3 = nW3 + 1;
                        if (nW3 <= 3) $display("LEAN-MON dwfetch W3 %m: write cmd %0d nonposted=%0d, spec %0d", nwr, w_np, (wg == NG && oy == 0 && ox == 0));
                    end
                end else begin
                    if (dleft == 0) begin
                        nW4 = nW4 + 1;
                        if (nW4 <= 3) $display("LEAN-MON dwfetch W4 %m: a data beat with no write command open");
                    end else dleft = dleft - 1;
                end
            end
            if (done & on) begin
                on <= 0;
                if (!(rg + 1 == NG && !rd_more(0)) || wg != NG || dleft != 0) begin
                    nE = nE + 1;
                    if (nE <= 3) $display("LEAN-MON dwfetch E %m: done with reads at group %0d phase %0d row %0d/%0d, writes at group %0d row %0d col %0d (NG %0d)",
                                          rg, ph, rr, nreal, wg, oy, ox, NG);
                end
            end
        end
    final if (ncall > 0) begin
        if (on) nE = nE + 1;
        $display("LEAN-MON dwfetch %m: calls=%0d read cmds=%0d write cmds=%0d | R1=%0d R2=%0d R3=%0d R4=%0d W1=%0d W2=%0d W3=%0d W4=%0d W5=%0d E=%0d",
                 ncall, nrd, nwr, nR1, nR2, nR3, nR4, nW1, nW2, nW3, nW4, nW5, nE);
        if (nR1 + nR2 + nR3 + nR4 + nW1 + nW2 + nW3 + nW4 + nW5 + nE == 0) $display("LEAN-MON dwfetch %m: PASS");
        else                                                    $display("LEAN-MON dwfetch %m: FAIL");
    end
endmodule

bind dw_engine lean_dwfetch_monitor #(.BPB(BYTES_PER_BEAT), .KK(KK), .PB(PARAM_BEATS), .K(K), .LBL(LOG2_BL), .ADW(AXI_DW)) u_lean_dwfetch (
    .clk(clk), .rst_n(rst_n), .go(start & ~cfg_bad & (fetch_state == 0)), .done(done), .stream(stream_mode),
    .in_base(in_base), .out_base(out_base), .wt_base(wt_base), .param_base(param_base),
    .Win(Win), .Wout(Wout), .Hout(Hout), .Sy(Sy), .Py(Py), .Hin(Hin),
    .ils(in_line_stride), .ols(out_line_stride), .NG(NG),
    .igs(ig_stride), .ogs(og_stride), .wgs(wg_stride), .pgs(pg_stride),
    .rvld(rd_req_vld), .rrdy(rd_req_rdy), .rpkt(rd_req_pkt),
    .wvld(wr_req_vld), .wrdy(wr_req_rdy), .wpkt(wr_req_pkt),
    .rfull({{(32-BEAT_CNT_W){1'b0}}, cur_rd_len}), .wfull({{(32-BEAT_CNT_W){1'b0}}, wr_chunk_len})
);
