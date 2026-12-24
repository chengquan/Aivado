`timescale 1ns/1ps
//=================================================================
// lean_rsz_monitor —— 位宽转换器 common/axi/axi_width_resizer.v 的监视器(formal/README.md §2.19)。只读。文件末尾用 bind 挂到设计里
//   【每一个】axi_width_resizer 实例上(平铺顶层的 u_rsz_N / u_rsz_out / u_dma_wide、SoC 的 u_cpu_upsizer)。
//   等宽直通的实例不查也不打行;降宽 / 升宽的实例结束时各打一行,行首 LEAN-MON rsz,带层次路径。
//   对应 formal/AivadoFormal/Resizer.lean。只看端口,不看模块里面的寄存器 —— 换一种写法的转换器也能挂。
//
//     Z1  下游的 B 握了手而上游这一拍没有握手(B 在转换器里被收下、没交给上游;rz_b_fixed_same / rz_b_rtl_lost_iff);
//         降宽拆段时只查最后一段的 B,中间段的 B 必须在转换器里收掉(上游这一拍不能有 B);
//         Z1b 反过来:上游握了 B 而下游没有(凭空的 B);
//     Z2  结束时「上游 AW 笔数 − 上游 B 个数」大于 1(rz_b_conserved:最多差正在处理的那一笔);
//     Z3  上游的 W 被收下时没有「AW 已收、WLAST 未收」的写(rz_sw_after_aw);下游的 W 握手时这一笔的下游 AW 还没握手(rz_mw_after_aw);
//     Z4  下游一笔写实际的拍数(到 WLAST 为止)≠ 下游申报的 AWLEN + 1;
//     Z5  下游申报的 AWLEN / AWADDR ≠ 按上游的 AWLEN / AWADDR 折算出来的(降宽 (len+1)×R,升宽 ⌈(s0+len+1)/R⌉;地址向下对齐到宽拍);
//         降宽折算后超过 256 拍时按段查(rzdSplit):第 k 段 min(256, 剩下的) 拍、地址顺延 k×256 个窄拍;
//     Z6  写数据:降宽 —— 第 k 个窄拍 ≠ 宽拍的第 k 段(数据和 strb);升宽 —— 宽拍 ≠ 按子格攒起来的窄拍(rzuWalk);
//     Z7  下游申报的 ARLEN / ARADDR ≠ 折算值;下游一笔读回来的拍数(到 RLAST)≠ ARLEN + 1;
//     Z8  读数据:降宽 —— 给上游的宽拍 ≠ 下游 R 个窄拍拼起来的(先到的在低位);升宽 —— 给上游的窄拍 ≠ 下游宽拍里它那个子格;
//         上游一笔读的拍数 / RLAST 的位置 ≠ 它的 ARLEN + 1;
//     Z9  握手前保持:给上游的 R、给下游的 AW / W / AR 在 VALID 而没有 READY 的下一拍撤了 VALID 或者换了内容;
//     另报:折算后超过 256 拍、拆了段的 AW / AR 笔数(split;2026-12-09 起转换器自己拆段,这些笔照样进全部检查)。
//     Z10 降宽 RD_PIPE = 1:下游在途的读(按上游的笔数:已发出第一段、最后一段的最后一拍还没回)超过 4 笔(RszPipe.ptr_inv_step;formal/README.md §2.30)。
//   判据:Z1 … Z10 全是 0 时 PASS。
//=================================================================
module lean_rsz_monitor #(parameter integer S_DW = 256, parameter integer M_DW = 128, parameter integer RD_PIPE = 0) (
    input clk, input rst,
    input s_awvalid, input s_awready, input [31:0] s_awaddr, input [7:0] s_awlen,
    input s_wvalid, input s_wready, input s_wlast, input [S_DW-1:0] s_wdata, input [S_DW/8-1:0] s_wstrb,
    input s_bvalid, input s_bready,
    input s_arvalid, input s_arready, input [31:0] s_araddr, input [7:0] s_arlen,
    input s_rvalid, input s_rready, input s_rlast, input [S_DW-1:0] s_rdata,
    input m_awvalid, input m_awready, input [31:0] m_awaddr, input [7:0] m_awlen,
    input m_wvalid, input m_wready, input m_wlast, input [M_DW-1:0] m_wdata, input [M_DW/8-1:0] m_wstrb,
    input m_bvalid, input m_bready,
    input m_arvalid, input m_arready, input [31:0] m_araddr, input [7:0] m_arlen,
    input m_rvalid, input m_rready, input m_rlast, input [M_DW-1:0] m_rdata
);
generate if (S_DW != M_DW) begin : g_chk
    localparam integer DOWN = (S_DW > M_DW) ? 1 : 0;
    localparam integer R    = DOWN ? (S_DW / M_DW) : (M_DW / S_DW);
    localparam integer WW   = DOWN ? S_DW : M_DW;          // 宽侧位宽
    localparam integer NW   = DOWN ? M_DW : S_DW;          // 窄侧位宽
    localparam integer WBY  = WW / 8, NBY = NW / 8;
    localparam integer QN   = 64;

    integer Z1 = 0, Z1b = 0, Z2 = 0, Z3 = 0, Z4 = 0, Z5 = 0, Z6 = 0, Z7 = 0, Z8 = 0, Z9 = 0, Z10 = 0, ovf = 0, maxout = 0, outs = 0;
    integer n_saw = 0, n_sw = 0, n_sb = 0, n_maw = 0, n_mw = 0, n_mb = 0, n_sar = 0, n_sr = 0, n_mar = 0, n_mr = 0;
    integer cyc = 0, first_t = -1;

    // ---- 写:当前这一笔(转换器一次只处理一笔写)----
    reg        w_open = 0;            // 上游 AW 已收、WLAST 未收
    reg        w_ovf = 0;             // 这一笔折算后超过 256 拍(要拆段)
    integer    w_off = 0;             // 这一笔已经发出去的下游窄拍数(拆段时第几段从哪开始)
    reg        m_seg_final = 1;       // 当前这一段下游 AW 是这一笔的最后一段
    reg [31:0] w_saddr = 0; reg [7:0] w_slen = 0;
    reg        m_aw_seen = 0;         // 这一笔的下游 AW 已握手
    reg [7:0]  m_awlen_q = 0; integer m_wbeats = 0; reg m_wdone = 0;
    integer    exp_mbeats;
    // 降宽:锁住的宽拍和已经吐到第几段;升宽:正在攒的宽拍、子格、攒好待吐的宽拍
    reg [WW-1:0]  wd_wide = 0; reg [WBY-1:0] wd_strb = 0; integer wd_idx = 0; reg wd_have = 0;
    reg [WW-1:0]  wu_acc = 0;  reg [WBY-1:0] wu_accs = 0; integer wu_sub = 0;
    reg [WW-1:0]  wu_pend = 0; reg [WBY-1:0] wu_pends = 0; reg wu_have = 0;

    // ---- 读:上游 AR 的队列(收下的次序)、下游 AR 的队列(发出的次序)、宽拍 / 窄拍的队列 ----
    reg [31:0] aq_addr [0:QN-1]; reg [7:0] aq_len [0:QN-1]; reg aq_ovf [0:QN-1]; integer aq_off [0:QN-1];   // aq_off:已发出去的下游窄拍数
    integer    aq_wp = 0, aq_ip = 0, aq_rp = 0;           // 写入 / 已发给下游 / 上游一侧读完
    reg [7:0]  mq_len [0:QN-1]; reg mq_ovf [0:QN-1]; reg mq_fin [0:QN-1]; integer mq_wp = 0, mq_rp = 0; integer m_rbeats = 0;
    reg [WW-1:0] rq_data [0:QN-1]; reg rq_last [0:QN-1]; integer rq_wp = 0, rq_rp = 0, rq_n = 0;
    reg [WW-1:0] rd_acc = 0; integer rd_idx = 0;           // 降宽:正在拼的宽拍
    integer    s_rbeats = 0; integer ru_sub = 0; reg ru_new = 1;   // 上游一侧:当前这一笔吐了几拍;升宽的子格

    // ---- 保持 ----
    reg p_sr = 0, p_maw = 0, p_mw = 0, p_mar = 0;
    reg [S_DW-1:0] p_srdata = 0; reg p_srlast = 0;
    reg [31:0] p_mawaddr = 0, p_maraddr = 0; reg [7:0] p_mawlen = 0, p_marlen = 0;
    reg [M_DW-1:0] p_mwdata = 0; reg [M_DW/8-1:0] p_mwstrb = 0; reg p_mwlast = 0;

    integer k, total, sub0, seg;
    reg [WW-1:0] expw; reg [WBY-1:0] exps; reg [NW-1:0] expn;
    task hit(inout integer z); begin z = z + 1; if (first_t < 0) first_t = cyc; end endtask

    always @(posedge clk) begin
        if (rst) begin
            w_open = 0; m_aw_seen = 0; m_wbeats = 0; m_wdone = 0; wd_have = 0; wd_idx = 0; wu_have = 0; wu_sub = 0; wu_acc = 0; wu_accs = 0;
            aq_wp = 0; aq_ip = 0; aq_rp = 0; mq_wp = 0; mq_rp = 0; outs = 0; m_rbeats = 0; rq_wp = 0; rq_rp = 0; rq_n = 0; rd_idx = 0;
            s_rbeats = 0; ru_new = 1; p_sr = 0; p_maw = 0; p_mw = 0; p_mar = 0;
        end else begin
            cyc = cyc + 1;
            // ---------------- Z9 保持 ----------------
            if (p_sr  && !(s_rvalid && s_rdata == p_srdata && s_rlast == p_srlast)) hit(Z9);
            if (p_maw && !(m_awvalid && m_awaddr == p_mawaddr && m_awlen == p_mawlen)) hit(Z9);
            if (p_mw  && !(m_wvalid && m_wdata == p_mwdata && m_wstrb == p_mwstrb && m_wlast == p_mwlast)) hit(Z9);
            if (p_mar && !(m_arvalid && m_araddr == p_maraddr && m_arlen == p_marlen)) hit(Z9);
            p_sr  = s_rvalid && !s_rready;   p_srdata = s_rdata; p_srlast = s_rlast;
            p_maw = m_awvalid && !m_awready; p_mawaddr = m_awaddr; p_mawlen = m_awlen;
            p_mw  = m_wvalid && !m_wready;   p_mwdata = m_wdata; p_mwstrb = m_wstrb; p_mwlast = m_wlast;
            p_mar = m_arvalid && !m_arready; p_maraddr = m_araddr; p_marlen = m_arlen;

            // ---------------- 写 ----------------
            // B:两侧必须同拍握手
            if ((m_bvalid && m_bready) && m_seg_final && !(s_bvalid && s_bready)) hit(Z1);
            if ((m_bvalid && m_bready) && !m_seg_final && (s_bvalid && s_bready)) hit(Z1);   // 中间段的 B 不该给上游
            if ((s_bvalid && s_bready) && !(m_bvalid && m_bready)) hit(Z1b);
            if (m_bvalid && m_bready) n_mb = n_mb + 1;
            if (s_bvalid && s_bready) n_sb = n_sb + 1;
            // 下游 W(先于这一拍的上游 W 结算:同一拍里两侧不会都握手,次序无所谓)
            if (m_wvalid && m_wready) begin
                n_mw = n_mw + 1;
                if (!m_aw_seen || m_wdone) hit(Z3);
                m_wbeats = m_wbeats + 1;
                begin
                    if (DOWN) begin
                        if (!wd_have || wd_idx >= R) hit(Z6);
                        else begin
                            if (m_wdata !== wd_wide[wd_idx*NW +: NW] || m_wstrb !== wd_strb[wd_idx*NBY +: NBY]) hit(Z6);
                            wd_idx = wd_idx + 1; if (wd_idx == R) wd_have = 0;
                        end
                    end else begin
                        if (!wu_have) hit(Z6);
                        else begin
                            if (m_wstrb !== wu_pends) hit(Z6);
                            for (k = 0; k < WBY; k = k + 1)
                                if (wu_pends[k] && m_wdata[k*8 +: 8] !== wu_pend[k*8 +: 8]) hit(Z6);
                            wu_have = 0;
                        end
                    end
                end
                if (m_wlast) begin
                    if (m_wbeats != {24'd0, m_awlen_q} + 1) hit(Z4);
                    m_wdone = 1;
                end
            end
            // 下游 AW
            if (m_awvalid && m_awready) begin
                n_maw = n_maw + 1; m_aw_seen = 1; m_awlen_q = m_awlen; m_wbeats = 0; m_wdone = 0;
                total = {24'd0, w_slen} + 1;
                if (DOWN) exp_mbeats = total * R;
                else begin sub0 = (w_saddr / NBY) % R; exp_mbeats = (sub0 + total + R - 1) / R; end
                seg = exp_mbeats - w_off; if (seg > 256) seg = 256;                    // 这一段该是几拍(rzdSplit)
                if ({24'd0, m_awlen} + 1 != seg) hit(Z5);
                if (m_awaddr != (w_saddr & ~(WBY - 1)) + w_off * NBY) hit(Z5);
                w_off = w_off + {24'd0, m_awlen} + 1;
                m_seg_final = (w_off >= exp_mbeats);
            end
            // 上游 W
            if (s_wvalid && s_wready) begin
                n_sw = n_sw + 1;
                if (!w_open) hit(Z3);
                if (DOWN) begin
                    if (wd_have) hit(Z6);                 // 上一个宽拍还没吐完
                    wd_wide = s_wdata; wd_strb = s_wstrb; wd_idx = 0; wd_have = 1;
                end else begin
                    if (wu_have) hit(Z6);
                    wu_acc[wu_sub*NW +: NW] = s_wdata; wu_accs[wu_sub*NBY +: NBY] = s_wstrb;
                    if (wu_sub == R - 1 || s_wlast) begin
                        wu_pend = wu_acc; wu_pends = wu_accs; wu_have = 1; wu_acc = 0; wu_accs = 0; wu_sub = 0;
                    end else wu_sub = wu_sub + 1;
                end
                if (s_wlast) w_open = 0;
            end
            // 上游 AW(开始新的一笔)
            if (s_awvalid && s_awready) begin
                n_saw = n_saw + 1;
                if (w_open) hit(Z3);
                w_open = 1; w_saddr = s_awaddr; w_slen = s_awlen; m_aw_seen = 0; m_wbeats = 0; m_wdone = 0; w_off = 0; m_seg_final = 1;
                w_ovf = (DOWN && ({24'd0, s_awlen} + 1) * R > 256); if (w_ovf) ovf = ovf + 1;
                wd_have = 0; wd_idx = 0; wu_have = 0; wu_acc = 0; wu_accs = 0; wu_sub = (s_awaddr / NBY) % R;
            end

            // ---------------- 读 ----------------
            // 上游 R(先结算:它用的是这一拍之前拼好 / 锁好的数据)
            if (s_rvalid && s_rready) begin
                n_sr = n_sr + 1;
                if (aq_rp == aq_wp) hit(Z8);
                else begin
                    if (DOWN) begin
                        if (rq_n == 0) hit(Z8);
                        else begin
                            if (s_rdata !== rq_data[rq_rp]) hit(Z8);
                            rq_rp = (rq_rp + 1) % QN; rq_n = rq_n - 1;
                        end
                    end else begin
                        if (ru_new) begin ru_sub = (aq_addr[aq_rp % QN] / NBY) % R; ru_new = 0; end
                        if (rq_n == 0) hit(Z8);
                        else begin
                            expw = rq_data[rq_rp]; expn = expw[ru_sub*NW +: NW];
                            if (s_rdata !== expn) hit(Z8);
                            if (s_rlast || ru_sub == R - 1) begin rq_rp = (rq_rp + 1) % QN; rq_n = rq_n - 1; ru_sub = 0; end
                            else ru_sub = ru_sub + 1;
                        end
                    end
                    if (s_rlast != (s_rbeats == {24'd0, aq_len[aq_rp % QN]})) hit(Z8);
                    s_rbeats = s_rbeats + 1;
                    if (s_rlast) begin
                        if (!DOWN && rq_n != 0 && RD_PIPE == 0) hit(Z8);      // 升宽:这一笔结束时不该还剩宽拍
                        aq_rp = aq_rp + 1; s_rbeats = 0; ru_new = 1;
                    end
                end
            end
            // 下游 R
            if (m_rvalid && m_rready) begin
                n_mr = n_mr + 1;
                if (mq_rp == mq_wp) hit(Z7);
                else begin
                    m_rbeats = m_rbeats + 1;
                    begin
                        if (m_rlast != (m_rbeats == {24'd0, mq_len[mq_rp % QN]} + 1)) hit(Z7);
                        if (DOWN) begin
                            rd_acc[rd_idx*NW +: NW] = m_rdata; rd_idx = rd_idx + 1;
                            if (rd_idx == R) begin
                                rq_data[rq_wp] = rd_acc; rq_last[rq_wp] = m_rlast; rq_wp = (rq_wp + 1) % QN; rq_n = rq_n + 1; rd_idx = 0;
                            end
                        end else begin
                            rq_data[rq_wp] = m_rdata; rq_last[rq_wp] = m_rlast; rq_wp = (rq_wp + 1) % QN; rq_n = rq_n + 1;
                        end
                    end
                    if (m_rlast) begin if (mq_fin[mq_rp % QN]) outs = outs - 1; mq_rp = mq_rp + 1; m_rbeats = 0; end
                end
            end
            // 下游 AR:按上游收下的次序发
            if (m_arvalid && m_arready) begin
                n_mar = n_mar + 1;
                if (aq_ip == aq_wp) hit(Z7);
                else begin
                    if (aq_off[aq_ip % QN] == 0) begin                   // 这一笔的第一段:上游一笔进入在途
                        outs = outs + 1;
                        if (outs > maxout) maxout = outs;
                        if (DOWN && RD_PIPE != 0 && outs > 4) hit(Z10);
                    end
                    total = {24'd0, aq_len[aq_ip % QN]} + 1;
                    if (DOWN) exp_mbeats = total * R;
                    else begin sub0 = (aq_addr[aq_ip % QN] / NBY) % R; exp_mbeats = (sub0 + total + R - 1) / R; end
                    seg = exp_mbeats - aq_off[aq_ip % QN]; if (seg > 256) seg = 256;  // 这一段该是几拍(rzdSplit)
                    if ({24'd0, m_arlen} + 1 != seg) hit(Z7);
                    if (m_araddr != (aq_addr[aq_ip % QN] & ~(WBY - 1)) + aq_off[aq_ip % QN] * NBY) hit(Z7);
                    aq_off[aq_ip % QN] = aq_off[aq_ip % QN] + {24'd0, m_arlen} + 1;
                    mq_len[mq_wp % QN] = m_arlen; mq_ovf[mq_wp % QN] = aq_ovf[aq_ip % QN];
                    mq_fin[mq_wp % QN] = (aq_off[aq_ip % QN] >= exp_mbeats); mq_wp = mq_wp + 1;
                    if (aq_off[aq_ip % QN] >= exp_mbeats) aq_ip = aq_ip + 1;
                end
            end
            // 上游 AR
            if (s_arvalid && s_arready) begin
                n_sar = n_sar + 1;
                aq_addr[aq_wp % QN] = s_araddr; aq_len[aq_wp % QN] = s_arlen; aq_off[aq_wp % QN] = 0;
                aq_ovf[aq_wp % QN] = (DOWN && ({24'd0, s_arlen} + 1) * R > 256);
                if (aq_ovf[aq_wp % QN]) ovf = ovf + 1;
                aq_wp = aq_wp + 1;
            end
        end
    end

    final if (n_saw + n_sar > 0) begin
        if (n_saw - n_sb > 1) Z2 = 1;
        $display("LEAN-MON rsz %m S%0d->M%0d(%s R=%0d pipe=%0d): AW %0d/%0d  W %0d/%0d  B %0d/%0d  AR %0d/%0d  R %0d/%0d (上游/下游)  拆段=%0d  Z1=%0d Z1b=%0d Z2=%0d Z3=%0d Z4=%0d Z5=%0d Z6=%0d Z7=%0d Z8=%0d Z9=%0d Z10=%0d maxout=%0d : %s",
                 S_DW, M_DW, DOWN ? "降宽" : "升宽", R, RD_PIPE, n_saw, n_maw, n_sw, n_mw, n_sb, n_mb, n_sar, n_mar, n_sr, n_mr, ovf,
                 Z1, Z1b, Z2, Z3, Z4, Z5, Z6, Z7, Z8, Z9, Z10, maxout,
                 (Z1 + Z1b + Z2 + Z3 + Z4 + Z5 + Z6 + Z7 + Z8 + Z9 + Z10 == 0) ? "PASS" : "FAIL");
        if (first_t >= 0) $display("LEAN-MON rsz %m   第一次违例在复位之后第 %0d 拍", first_t);
    end
end endgenerate
endmodule

`ifndef LEAN_RSZ_NO_BIND
bind axi_width_resizer lean_rsz_monitor #(.S_DW(S_DW), .M_DW(M_DW), .RD_PIPE(RD_PIPE)) u_lean_rsz (
    .clk(clk_i), .rst(rst_i),
    .s_awvalid(s_awvalid_i), .s_awready(s_awready_o), .s_awaddr(s_awaddr_i), .s_awlen(s_awlen_i),
    .s_wvalid(s_wvalid_i), .s_wready(s_wready_o), .s_wlast(s_wlast_i), .s_wdata(s_wdata_i), .s_wstrb(s_wstrb_i),
    .s_bvalid(s_bvalid_o), .s_bready(s_bready_i),
    .s_arvalid(s_arvalid_i), .s_arready(s_arready_o), .s_araddr(s_araddr_i), .s_arlen(s_arlen_i),
    .s_rvalid(s_rvalid_o), .s_rready(s_rready_i), .s_rlast(s_rlast_o), .s_rdata(s_rdata_o),
    .m_awvalid(m_awvalid_o), .m_awready(m_awready_i), .m_awaddr(m_awaddr_o), .m_awlen(m_awlen_o),
    .m_wvalid(m_wvalid_o), .m_wready(m_wready_i), .m_wlast(m_wlast_o), .m_wdata(m_wdata_o), .m_wstrb(m_wstrb_o),
    .m_bvalid(m_bvalid_i), .m_bready(m_bready_o),
    .m_arvalid(m_arvalid_o), .m_arready(m_arready_i), .m_araddr(m_araddr_o), .m_arlen(m_arlen_o),
    .m_rvalid(m_rvalid_i), .m_rready(m_rready_o), .m_rlast(m_rlast_i), .m_rdata(m_rdata_i)
);
`endif
