// lean_mxrd_monitor —— MX 读 DMA(ops/mx/mx_dma_rd.v)读请求的监视器:只读,文件末尾 bind 到 mx_dma_rd(formal/README.md §2.26)。
//   规格:MxGroup.lean(段的次序)+ MxRd.lean(一段之内怎么切)。监视器自己按规格列出这次调用应当发出的每一笔请求:
//     第 q 组 = token q·ROWS … min(nt, (q + 1)·ROWS) − 1;组里每个 token t 一段激活(首地址 act_base + t·act_tstride,用乘法算,
//     act_beats 拍),然后一段权重流(wt_base,wt_beats 拍);一段之内:组距 = 32(或权重流)时连续,每笔 min(剩余, 128 − a[11:5]) 拍、
//     地址 + 32·拍数;否则一拍一笔、地址 + 组距。
//   每次请求握手时比:
//     R1  {拍数 − 1, 地址} = 规格的这一笔
//     R2  连续读的这一笔不跨 4 KB 页(地址对齐时;直接看包:a[11:5] + 拍数 ≤ 128)、1 ≤ 拍数 ≤ 128
//     R3  这次调用的请求发完时规格也正好列完(下一次 go 或仿真结束时没有剩下的)
//     X1  地址不按 32 字节对齐的连续读请求跨了 4 KB 页(MxRd.cross_unaligned:RTL 的 to4k 只看 a[11:5],默认对齐;
//         起跑检查不查对齐 —— 这是 AXI 协议违例,算 FAIL)
//   另外数地址不按 32 字节对齐的请求(unaligned),交付的固件应当是 0。
//   结束时打一行 LEAN-MON mxrd <实例>: … PASS / FAIL。
module lean_mxrd_monitor #(
    parameter ROWS = 1,
    parameter L    = 7
) (
    input              clk,
    input              rst_n,
    input              go,
    input  [31:0]      act_base,
    input  [31:0]      wt_base,
    input  [31:0]      act_gstride,
    input  [31:0]      act_tstride,
    input  [15:0]      nt,
    input  [9:0]       act_beats,
    input  [31:0]      wt_beats,
    input              rd_req_vld,
    input              rd_req_rdy,
    input  [L+63:0]    rd_req_pkt
);
    // 规格的游标
    reg         act_on;     // 这次调用还有没列完的请求
    reg         in_wt;      // 当前段是权重流
    reg  [31:0] grp0;       // 这一组的第一个 token
    reg  [31:0] tok;        // 当前激活段的 token
    reg  [63:0] sa;         // 当前这一笔的地址(规格)
    reg  [63:0] srem;       // 当前段还剩几拍

    wire        contig = in_wt | (act_gstride == 32'd32);
    wire [63:0] to4k   = 64'd128 - ((sa % 64'd4096) / 64'd32);
    wire [63:0] slen   = ~contig ? 64'd1 : ((srem < to4k) ? srem : to4k);
    wire [31:0] p_addr = rd_req_pkt[63:32];
    wire [63:0] p_len  = {{(64-L){1'b0}}, rd_req_pkt[L+63:64]} + 64'd1;
    wire        hs     = rd_req_vld & rd_req_rdy;
    wire [31:0] grpend = ((grp0 + ROWS) < {16'd0, nt}) ? grp0 + ROWS : {16'd0, nt};   // 这一组的末 token + 1

    integer nreq = 0, ncall = 0, nR1 = 0, nR2 = 0, nR3 = 0, nunal = 0, nX1 = 0;
    wire [63:0] p_end = {32'd0, p_addr} + 64'd32 * p_len - 64'd1;   // 这一笔最后一个字节

    always @(posedge clk or negedge rst_n)
        if (~rst_n) begin
            act_on <= 1'b0; in_wt <= 1'b0; grp0 <= 0; tok <= 0; sa <= 0; srem <= 0;
        end else if (go) begin
            if (act_on) nR3 = nR3 + 1;     // 上一次调用的请求没发完就又开始了
            ncall = ncall + 1;
            act_on <= (nt != 16'd0);
            in_wt  <= 1'b0;
            grp0   <= 0;
            tok    <= 0;
            sa     <= {32'd0, act_base};
            srem   <= {54'd0, act_beats};
        end else if (hs) begin
            nreq = nreq + 1;
            if (!act_on) begin
                nR3 = nR3 + 1;
                if (nR3 <= 3) $display("LEAN-MON mxrd R3 %m: request %h after the spec's list ended", p_addr);
            end else begin
                if (p_addr !== sa[31:0] || p_len !== slen) begin
                    nR1 = nR1 + 1;
                    if (nR1 <= 3) $display("LEAN-MON mxrd R1 %m: request %0d (%s, token %0d): addr=%h len=%0d, spec addr=%h len=%0d",
                                           nreq, in_wt ? "wt" : "act", tok, p_addr, p_len, sa[31:0], slen);
                end
                if (p_addr[4:0] != 5'd0) begin
                    nunal = nunal + 1;
                    if (contig && (p_end[63:12] != {32'd0, p_addr[31:12]})) begin
                        nX1 = nX1 + 1;
                        if (nX1 <= 3) $display("LEAN-MON mxrd X1 %m: request %0d addr=%h len=%0d is not 32-byte aligned and crosses a 4 KB page", nreq, p_addr, p_len);
                    end
                end
                if (p_len < 64'd1 || p_len > 64'd128 ||
                    (contig && p_addr[4:0] == 5'd0 && ({57'd0, p_addr[11:5]} + p_len > 64'd128))) begin
                    nR2 = nR2 + 1;
                    if (nR2 <= 3) $display("LEAN-MON mxrd R2 %m: request %0d addr=%h len=%0d crosses a 4 KB page or len out of 1..128", nreq, p_addr, p_len);
                end
                // 规格前进一笔
                if (srem > slen) begin
                    srem <= srem - slen;
                    sa   <= contig ? sa + 64'd32 * slen : sa + {32'd0, act_gstride};
                end else if (!in_wt && (tok + 1 < grpend)) begin       // 组内下一个 token
                    tok  <= tok + 1;
                    sa   <= {32'd0, act_base} + {32'd0, tok + 32'd1} * {32'd0, act_tstride};
                    srem <= {54'd0, act_beats};
                end else if (!in_wt) begin                             // 这一组的激活完了:权重流
                    in_wt <= 1'b1;
                    sa    <= {32'd0, wt_base};
                    srem  <= {32'd0, wt_beats};
                end else if (grpend < {16'd0, nt}) begin               // 权重流完了:下一组的第一个 token
                    in_wt <= 1'b0;
                    grp0  <= grpend;
                    tok   <= grpend;
                    sa    <= {32'd0, act_base} + {32'd0, grpend} * {32'd0, act_tstride};
                    srem  <= {54'd0, act_beats};
                end else
                    act_on <= 1'b0;                                    // 最后一组的权重流完了:这次调用列完
            end
        end

    final if (ncall > 0) begin
        if (act_on) nR3 = nR3 + 1;
        $display("LEAN-MON mxrd %m: calls=%0d requests=%0d unaligned=%0d | R1=%0d R2=%0d R3=%0d X1=%0d", ncall, nreq, nunal, nR1, nR2, nR3, nX1);
        if (nR1 == 0 && nR2 == 0 && nR3 == 0 && nX1 == 0 && nreq > 0) $display("LEAN-MON mxrd %m: PASS");
        else                                               $display("LEAN-MON mxrd %m: FAIL");
    end
endmodule

bind mx_dma_rd lean_mxrd_monitor #(.ROWS(ROWS), .L(log2_AXI_BURST_LEN)) u_lean_mxrd (
    .clk(clk), .rst_n(rst_n), .go(go), .act_base(act_base), .wt_base(wt_base), .act_gstride(act_gstride),
    .act_tstride(act_tstride), .nt(nt), .act_beats(act_beats), .wt_beats(wt_beats),
    .rd_req_vld(rd_req_vld), .rd_req_rdy(rd_req_rdy), .rd_req_pkt(rd_req_pkt));
