`timescale 1ns/1ps
//=================================================================
// tb_rsz_lean —— 位宽转换器 axi_width_resizer 单独的对拍台(formal/README.md §5.20)。
//   上游:随机的主机(写和读两套状态机同时跑);被测:axi_width_resizer;下游:按字节存的行为级 AXI 从机(可调停顿)。
//   判据有三层:① 主机读回来的每一拍 = 参考内存(主机每握一拍 W 就按 strb 更新参考内存);
//               ② 结束时从机的内存逐字节 = 参考内存;③ 挂在被测模块上的 lean_rsz_monitor(端口上的握手、长度、数据)。
//   两个 32 KB 的区轮换:每一轮写一个区、读另一个区(读的区这一轮没人写,期望值是确定的)。
//
//   编译宏:RSZ_S_DW / RSZ_M_DW(两侧位宽)、RSZ_RD_PIPE(降宽时是 RD_PIPE,升宽时是 UP_RD_PIPE)。
//   +aridmod=<n>:读的 ID 取 0..n-1(默认 16);1 = 全部同 ID。升宽 UP_RD_PIPE=1 只在同 ID 时叠加在途,要靠它测到。
//   +interleave=<n>:从机发每一拍之前按概率 n/128 换成另一笔不同 ID 的读接着回(拍级交错,AXI4 允许不同 ID 的读数据交错;
//     同 ID 的次序不变)。用来抓降宽 RD_PIPE=1 的宽拍拼装把两笔读拼在一起(Lean 第 51 轮 chunks_interleave_mix,)。
//   +reorder=<n>:从机按概率 n/128 让不同 ID 的读插队返回(AXI 允许;同 ID 次序不变)。主机按发出次序核对,
//     所以只适合「保证按发出次序还数据」的配置(升宽);降宽 RD_PIPE=1 透传下游 RID、不保证次序,别开。
//   plusarg:+seed=<n>  +phases=<轮数,默认 4>  +nw=<每轮写几笔,默认 60>  +nr=<每轮读几笔,默认 60>
//     +bmode=<0|1|2>  上游的 BREADY:0 = 一直是 1;1 = 看到 BVALID 的下一拍才给(公共访存接口 mcif_wr_1w 的习惯);2 = 随机
//     +bwait=<0|1>    1 = 等上一笔的 B 回来才发下一笔 AW;0(默认)= 不等(访存接口就是不等的)
//     +mwgap / +mrstall  主机 WVALID 不给 / RREADY 不给的概率(/128)
//     +swstall / +srgap / +sawstall / +sarstall  从机 WREADY 不给 / RVALID 不给 / AWREADY / ARREADY 不给的概率(/128)
//     +blat / +rlat      从机:WLAST 到 BVALID、AR 到第一拍 R 至少几拍
//     +maxlen=<n>  一笔最多几拍(上游一侧;降宽时另外受 256 / R 的限制)
//     +ovf=1  降宽时也发折算后超过 256 拍的读和写(2026-12-09 起转换器拆段:这些笔照样核对数据,监视器按段核对长度 / 地址;
//             拆段之前的转换器在这里挂死或数据错 —— 反向对照见 run_rsz_neg.sh 的 OLDSPLIT)
//   输出:一行 lean_rsz: …,一行 LEAN-COSIM rsz: PASS / FAIL;监视器另有一行 LEAN-MON rsz。
//=================================================================
`ifndef RSZ_S_DW
`define RSZ_S_DW 128
`endif
`ifndef RSZ_M_DW
`define RSZ_M_DW 32
`endif
`ifndef RSZ_RD_PIPE
`define RSZ_RD_PIPE 0
`endif
module tb_rsz_lean;
    localparam integer S_DW = `RSZ_S_DW, M_DW = `RSZ_M_DW, RD_PIPE = `RSZ_RD_PIPE;
    localparam integer SB = S_DW / 8, MB = M_DW / 8;
    localparam integer RATIO_DN = (S_DW > M_DW) ? S_DW / M_DW : 1;
    localparam integer REGION = 32'h8000;
    localparam [31:0]  BASE = 32'h8000_0000;
    localparam integer QN = 16;

    reg clk = 0, rst = 1;
    always #5 clk = ~clk;

    // ---- 上游(主机)一侧 ----
    reg  [3:0] s_awid = 0; reg [31:0] s_awaddr = 0; reg [7:0] s_awlen = 0; reg s_awvalid = 0; wire s_awready;
    reg  [S_DW-1:0] s_wdata = 0; reg [SB-1:0] s_wstrb = 0; reg s_wlast = 0, s_wvalid = 0; wire s_wready;
    wire [3:0] s_bid; wire [1:0] s_bresp; wire s_bvalid; reg s_bready = 0;
    reg  [3:0] s_arid = 0; reg [31:0] s_araddr = 0; reg [7:0] s_arlen = 0; reg s_arvalid = 0; wire s_arready;
    wire [3:0] s_rid; wire [S_DW-1:0] s_rdata; wire [1:0] s_rresp; wire s_rlast, s_rvalid; reg s_rready = 0;
    // ---- 下游(从机)一侧 ----
    wire [3:0] m_awid; wire [31:0] m_awaddr; wire [7:0] m_awlen; wire [2:0] m_awsize; wire [1:0] m_awburst; wire m_awvalid; reg m_awready = 0;
    wire [M_DW-1:0] m_wdata; wire [MB-1:0] m_wstrb; wire m_wlast, m_wvalid; reg m_wready = 0;
    reg  [3:0] m_bid = 0; reg m_bvalid = 0; wire m_bready;
    wire [3:0] m_arid; wire [31:0] m_araddr; wire [7:0] m_arlen; wire [2:0] m_arsize; wire [1:0] m_arburst; wire m_arvalid; reg m_arready = 0;
    reg  [3:0] m_rid = 0; reg [M_DW-1:0] m_rdata = 0; reg [1:0] m_rresp = 0; reg m_rlast = 0, m_rvalid = 0; wire m_rready;

    //   RSZ_RD_PIPE 同时给 UP_RD_PIPE:降宽时它是 RD_PIPE,升宽时它是 UP_RD_PIPE,各自只在自己那一支生效。
    axi_width_resizer #(.ID_WIDTH(4), .S_DW(S_DW), .M_DW(M_DW), .RD_PIPE(RD_PIPE), .UP_RD_PIPE(RD_PIPE)) dut (
        .clk_i(clk), .rst_i(rst),
        .s_awid_i(s_awid), .s_awaddr_i(s_awaddr), .s_awlen_i(s_awlen), .s_awsize_i(3'd0), .s_awburst_i(2'b01),
        .s_awvalid_i(s_awvalid), .s_awready_o(s_awready),
        .s_wdata_i(s_wdata), .s_wstrb_i(s_wstrb), .s_wlast_i(s_wlast), .s_wvalid_i(s_wvalid), .s_wready_o(s_wready),
        .s_bid_o(s_bid), .s_bresp_o(s_bresp), .s_bvalid_o(s_bvalid), .s_bready_i(s_bready),
        .s_arid_i(s_arid), .s_araddr_i(s_araddr), .s_arlen_i(s_arlen), .s_arsize_i(3'd0), .s_arburst_i(2'b01),
        .s_arvalid_i(s_arvalid), .s_arready_o(s_arready),
        .s_rid_o(s_rid), .s_rdata_o(s_rdata), .s_rresp_o(s_rresp), .s_rlast_o(s_rlast), .s_rvalid_o(s_rvalid), .s_rready_i(s_rready),
        .m_awid_o(m_awid), .m_awaddr_o(m_awaddr), .m_awlen_o(m_awlen), .m_awsize_o(m_awsize), .m_awburst_o(m_awburst),
        .m_awvalid_o(m_awvalid), .m_awready_i(m_awready),
        .m_wdata_o(m_wdata), .m_wstrb_o(m_wstrb), .m_wlast_o(m_wlast), .m_wvalid_o(m_wvalid), .m_wready_i(m_wready),
        .m_bid_i(m_bid), .m_bresp_i(2'b00), .m_bvalid_i(m_bvalid), .m_bready_o(m_bready),
        .m_arid_o(m_arid), .m_araddr_o(m_araddr), .m_arlen_o(m_arlen), .m_arsize_o(m_arsize), .m_arburst_o(m_arburst),
        .m_arvalid_o(m_arvalid), .m_arready_i(m_arready),
        .m_rid_i(m_rid), .m_rdata_i(m_rdata), .m_rresp_i(m_rresp), .m_rlast_i(m_rlast), .m_rvalid_i(m_rvalid), .m_rready_o(m_rready)
    );

    // ---- 内存 ----
    reg [7:0] ref_mem [0:2*REGION-1];      // 主机认为的内容
    reg [7:0] slv_mem [0:2*REGION-1];      // 从机实际存的

    // ---- 参数 ----
    integer seed, phases, nw, nr, bmode, bwait, mwgap, mrstall, swstall, srgap, sawstall, sarstall, blat, rlat, maxlen, do_ovf;
    integer reorder;   // +reorder=<n>,见文件头
    integer interleave;   // +interleave=<n>,见文件头
    integer aridmod;   // +aridmod=<n> 读的 ID 取 0..n-1(默认 16 = 4 位随机);1 = 全部同 ID
    integer max_mar_out = 0;   // 下游同时挂着(已发 AR、数据没回完)的读最多几笔
    reg [31:0] lw, lr, ls;                 // 三套随机数:主机写、主机读、从机
    function [31:0] rw; input dummy; begin lw = lw ^ (lw << 13); lw = lw ^ (lw >> 17); lw = lw ^ (lw << 5); rw = lw; end endfunction
    function [31:0] rr; input dummy; begin lr = lr ^ (lr << 13); lr = lr ^ (lr >> 17); lr = lr ^ (lr << 5); rr = lr; end endfunction
    function [31:0] rs; input dummy; begin ls = ls ^ (ls << 13); ls = ls ^ (ls >> 17); ls = ls ^ (ls << 5); rs = ls; end endfunction

    integer i;
    initial begin
        if (!$value$plusargs("seed=%d", seed)) seed = 1;
        if (!$value$plusargs("phases=%d", phases)) phases = 4;
        if (!$value$plusargs("nw=%d", nw)) nw = 60;
        if (!$value$plusargs("nr=%d", nr)) nr = 60;
        if (!$value$plusargs("bmode=%d", bmode)) bmode = 1;
        if (!$value$plusargs("bwait=%d", bwait)) bwait = 0;
        if (!$value$plusargs("mwgap=%d", mwgap)) mwgap = 0;
        if (!$value$plusargs("mrstall=%d", mrstall)) mrstall = 0;
        if (!$value$plusargs("swstall=%d", swstall)) swstall = 0;
        if (!$value$plusargs("srgap=%d", srgap)) srgap = 0;
        if (!$value$plusargs("sawstall=%d", sawstall)) sawstall = 0;
        if (!$value$plusargs("sarstall=%d", sarstall)) sarstall = 0;
        if (!$value$plusargs("blat=%d", blat)) blat = 0;
        if (!$value$plusargs("rlat=%d", rlat)) rlat = 1;
        if (!$value$plusargs("maxlen=%d", maxlen)) maxlen = 24;
        if (!$value$plusargs("ovf=%d", do_ovf)) do_ovf = 0;
        if (!$value$plusargs("rerr=%d", rerr)) rerr = 0;
        if (!$value$plusargs("aridmod=%d", aridmod)) aridmod = 16;
        if (!$value$plusargs("reorder=%d", reorder)) reorder = 0;
        if (!$value$plusargs("interleave=%d", interleave)) interleave = 0;
        lw = 32'h1357_9bdf ^ (seed * 32'h9E37_79B9); if (lw == 0) lw = 1;
        lr = 32'h0246_8ace ^ (seed * 32'h85EB_CA6B); if (lr == 0) lr = 1;
        ls = 32'hdead_beef ^ (seed * 32'hC2B2_AE35); if (ls == 0) ls = 1;
        for (i = 0; i < 2*REGION; i = i + 1) begin ref_mem[i] = rs(0); slv_mem[i] = ref_mem[i]; end
        repeat (8) @(posedge clk);
        @(negedge clk) rst = 0;
    end

    // ---- 上升沿记下握手(主机和从机都在紧接着的下降沿结算)----
    reg ev_saw = 0, ev_sw = 0, ev_sb = 0, ev_sbv = 0, ev_sar = 0, ev_sr = 0, ev_srlast = 0;
    reg [3:0] ev_sbid = 0, ev_srid = 0; reg [S_DW-1:0] ev_srdata = 0; reg [1:0] ev_srresp = 0;
    reg ev_maw = 0, ev_mw = 0, ev_mwlast = 0, ev_mb = 0, ev_mar = 0, ev_mr = 0;
    reg [31:0] ev_mawaddr = 0, ev_maraddr = 0; reg [7:0] ev_mawlen = 0, ev_marlen = 0; reg [3:0] ev_mawid = 0, ev_marid = 0;
    reg [M_DW-1:0] ev_mwdata = 0; reg [MB-1:0] ev_mwstrb = 0;
    integer idle_cyc = 0;
    always @(posedge clk) begin
        ev_saw = s_awvalid && s_awready; ev_sw = s_wvalid && s_wready;
        ev_sb = s_bvalid && s_bready; ev_sbv = s_bvalid; ev_sbid = s_bid;
        ev_sar = s_arvalid && s_arready; ev_sr = s_rvalid && s_rready; ev_srlast = s_rlast; ev_srid = s_rid; ev_srdata = s_rdata; ev_srresp = s_rresp;
        ev_maw = m_awvalid && m_awready; ev_mawaddr = m_awaddr; ev_mawlen = m_awlen; ev_mawid = m_awid;
        ev_mw = m_wvalid && m_wready; ev_mwdata = m_wdata; ev_mwstrb = m_wstrb; ev_mwlast = m_wlast;
        ev_mb = m_bvalid && m_bready;
        ev_mar = m_arvalid && m_arready; ev_maraddr = m_araddr; ev_marlen = m_arlen; ev_marid = m_arid;
        ev_mr = m_rvalid && m_rready;
        if (ev_saw || ev_sw || ev_sb || ev_sar || ev_sr || ev_maw || ev_mw || ev_mb || ev_mar || ev_mr) idle_cyc = 0;
        else idle_cyc = idle_cyc + 1;
    end

    // =============== 主机:写 ===============
    integer phase = 0, wreg = 0, rreg = 1;                 // 这一轮写哪个区、读哪个区
    integer w_left = 0, w_state = 0, w_delay = 0, w_i = 0, w_len = 0, w_gap = 0, w_early = 0;
    reg [31:0] w_addr = 0; reg w_aw_done = 0, w_w_done = 0;
    integer n_wr = 0, n_wbeats = 0, n_b = 0, n_bid_bad = 0, b_out = 0;
    reg [3:0] bq_id [0:255]; integer bq_wp = 0, bq_rp = 0; reg [3:0] w_id = 0;
    integer bi, maxw, maxbeats_dn;
    task w_load_beat; begin
        for (bi = 0; bi < SB; bi = bi + 1) s_wdata[bi*8 +: 8] = rw(0);
        s_wstrb = (rw(0) % 4 == 0) ? rw(0) : {SB{1'b1}};
        s_wlast = (w_i == w_len);
    end endtask
    always @(negedge clk) if (!rst) begin
        // B:三种 READY 习惯
        if (ev_sb) begin
            n_b = n_b + 1; b_out = b_out - 1;
            if (bq_rp == bq_wp || ev_sbid !== bq_id[bq_rp % 256]) n_bid_bad = n_bid_bad + 1;
            bq_rp = bq_rp + 1;
        end
        case (bmode)
            0: s_bready = 1;
            1: s_bready = ev_sbv && !ev_sb;                // 上一拍看到 BVALID(而且还没握手)→ 这一拍给 READY
            default: s_bready = (rw(0) % 4 == 0);
        endcase
        // AW / W
        if (ev_saw) begin s_awvalid = 0; w_aw_done = 1; end
        if (ev_sw) begin
            for (bi = 0; bi < SB; bi = bi + 1)
                if (s_wstrb[bi]) ref_mem[wreg*REGION + ((w_addr - BASE) % REGION) + w_i*SB + bi] = s_wdata[bi*8 +: 8];
            n_wbeats = n_wbeats + 1;
            if (w_i == w_len) begin s_wvalid = 0; w_w_done = 1; end
            else begin
                w_i = w_i + 1; w_load_beat;
                if (mwgap > 0 && (rw(0) % 128) < mwgap) begin s_wvalid = 0; w_gap = 1 + rw(0) % 4; end
            end
        end else if (w_state == 1 && !s_wvalid && !w_w_done) begin
            if (w_gap > 0) w_gap = w_gap - 1;
            if (w_gap == 0 && (w_early || w_aw_done || s_awvalid)) s_wvalid = 1;
        end
        if (w_state == 1 && !s_awvalid && !w_aw_done) begin
            if (w_delay > 0) w_delay = w_delay - 1; else s_awvalid = 1;
        end
        if (w_state == 1 && w_aw_done && w_w_done) begin w_state = 0; n_wr = n_wr + 1; w_left = w_left - 1; end
        if (w_state == 0 && w_left > 0 && !(bwait != 0 && b_out > 0)) begin
            maxbeats_dn = 256 / RATIO_DN;
            maxw = (maxlen < maxbeats_dn) ? maxlen : maxbeats_dn;
            w_len = (rw(0) % 16 == 0) ? (maxw - 1) : (rw(0) % maxw);
            if (do_ovf != 0 && RATIO_DN > 1 && rw(0) % 4 == 0) w_len = 256 / RATIO_DN + rw(0) % 8;   // 折算后超过 256 拍(要拆段)
            if (w_len > 255) w_len = 255;
            w_addr = BASE + wreg*REGION + ((rw(0) % (REGION - (w_len + 1) * SB)) / SB) * SB;
            w_id = rw(0); w_i = 0; w_aw_done = 0; w_w_done = 0;
            s_awaddr = w_addr; s_awlen = w_len[7:0]; s_awid = w_id;
            bq_id[bq_wp % 256] = w_id; bq_wp = bq_wp + 1; b_out = b_out + 1;
            w_delay = rw(0) % 4; w_early = (rw(0) % 3 == 0); w_gap = 0;
            w_load_beat;
            s_wvalid = w_early;                           // 有时 W 先于 AW 举起来:转换器不该在收下 AW 之前收它
            if (w_delay == 0) s_awvalid = 1;
            w_state = 1;
        end
    end

    // =============== 主机:读 ===============
    integer r_left = 0, r_out = 0, r_i = 0, r_delay = 0;
    reg [31:0] rq_addr [0:QN-1]; reg [7:0] rq_len [0:QN-1]; reg [3:0] rq_id [0:QN-1]; integer rq_wp = 0, rq_rp = 0;
    integer n_rd = 0, n_rbeats = 0, n_rdata_bad = 0, n_rlast_bad = 0, n_rid_bad = 0, first_bad_beat = -1;
    // +rerr=1:从机对落在「错误区」的拍回 SLVERR(2)。错误区按 256 字节的块划分(块号 % 4 == 3),比任何一拍都粗,
    //   所以一拍上游响应里的每个字节同属一个块:期望的 RRESP 只看这一拍上游响应的地址。n_rresp_bad 数不对的拍。
    integer rerr, n_rresp_bad = 0, n_rresp_err = 0;
    function [1:0] err_of; input [31:0] a; err_of = (rerr != 0 && ((a - BASE) / 256) % 4 == 3) ? 2'd2 : 2'd0; endfunction
    integer rlen, maxr, ri; reg [31:0] raddr; reg [7:0] expb;
    always @(negedge clk) if (!rst) begin
        if (ev_sr) begin
            n_rbeats = n_rbeats + 1;
            if (rq_rp == rq_wp) n_rdata_bad = n_rdata_bad + 1;
            else begin
                raddr = rq_addr[rq_rp % QN];
                //   拆段以后折算超过 256 拍的读也照样核对(以前这里跳过:截断后的数据本来就是错的)
                    for (ri = 0; ri < SB; ri = ri + 1) begin
                        expb = ref_mem[(raddr - BASE) + r_i*SB + ri];
                        if (ev_srdata[ri*8 +: 8] !== expb) begin
                            if (first_bad_beat < 0) begin
                                first_bad_beat = n_rbeats;
                                $display("MISMATCH read: burst addr=%08x len=%0d beat=%0d byte=%0d got=%02x exp=%02x t=%0t",
                                         raddr, rq_len[rq_rp % QN], r_i, ri, ev_srdata[ri*8 +: 8], expb, $time);
                            end
                            n_rdata_bad = n_rdata_bad + 1;
                        end
                    end
                if (ev_srid !== rq_id[rq_rp % QN]) n_rid_bad = n_rid_bad + 1;
                if (ev_srresp !== err_of(raddr + r_i*SB)) begin
                    if (n_rresp_bad == 0) $display("MISMATCH rresp: burst addr=%08x beat=%0d got=%0d exp=%0d t=%0t", raddr, r_i, ev_srresp, err_of(raddr + r_i*SB), $time);
                    n_rresp_bad = n_rresp_bad + 1;
                end
                if (ev_srresp != 0) n_rresp_err = n_rresp_err + 1;
                if (ev_srlast != (r_i == {24'd0, rq_len[rq_rp % QN]})) n_rlast_bad = n_rlast_bad + 1;
                if (ev_srlast) begin rq_rp = rq_rp + 1; r_i = 0; r_out = r_out - 1; n_rd = n_rd + 1; end
                else r_i = r_i + 1;
            end
        end
        s_rready = !(mrstall > 0 && (rr(0) % 128) < mrstall);
        if (ev_sar) begin s_arvalid = 0; r_left = r_left - 1; r_delay = rr(0) % 3; end
        if (!s_arvalid && r_left > 0 && r_out < QN - 2) begin
            if (r_delay > 0) r_delay = r_delay - 1;
            else begin
                maxr = (maxlen < 256 / RATIO_DN) ? maxlen : (256 / RATIO_DN);
                rlen = (rr(0) % 16 == 0) ? (maxr - 1) : (rr(0) % maxr);
                if (do_ovf != 0 && rr(0) % 4 == 0) rlen = 256 / RATIO_DN + rr(0) % 8;       // 折算后超过 256 拍
                if (rlen > 255) rlen = 255;
                raddr = BASE + rreg*REGION + ((rr(0) % (REGION - (rlen + 1) * SB)) / SB) * SB;
                s_araddr = raddr; s_arlen = rlen[7:0]; s_arid = rr(0) % aridmod; s_arvalid = 1;
                rq_addr[rq_wp % QN] = raddr; rq_len[rq_wp % QN] = rlen[7:0]; rq_id[rq_wp % QN] = s_arid; rq_wp = rq_wp + 1; r_out = r_out + 1;
            end
        end
    end

    // =============== 从机 ===============
    reg [31:0] saw_addr [0:QN-1]; reg [7:0] saw_len [0:QN-1]; reg [3:0] saw_id [0:QN-1]; integer saw_wp = 0, saw_rp = 0;
    reg [31:0] sar_addr [0:QN-1]; reg [7:0] sar_len [0:QN-1]; reg [3:0] sar_id [0:QN-1]; integer sar_t [0:QN-1]; integer sar_wp = 0, sar_rp = 0;
    reg sw_act = 0, sr_act = 0; reg [31:0] sw_addr = 0, sr_addr = 0; reg [7:0] sw_len = 0, sr_left = 0; reg [3:0] sw_id = 0, sr_id = 0;
    integer sw_beats = 0, n_sl_len = 0, n_sl_early = 0, n_sl_range = 0, scyc = 0;
    reg [3:0] sb_id [0:QN-1]; integer sb_t [0:QN-1]; integer sb_wp = 0, sb_rp = 0;
    integer sj; reg [31:0] off;
    integer n_ilv = 0;
    integer n_reord = 0, ro_j, ro_k, ro_m, ro_ok, ro_t; reg [31:0] ro_a; reg [7:0] ro_l; reg [3:0] ro_i;   // +reorder
    task s_drive_r; begin
        for (sj = 0; sj < MB; sj = sj + 1) begin
            off = (sr_addr - BASE) + sj;
            m_rdata[sj*8 +: 8] = (off < 2*REGION) ? slv_mem[off] : 8'hxx;
        end
        m_rid = sr_id; m_rlast = (sr_left == 0); m_rresp = err_of(sr_addr);
    end endtask
    always @(negedge clk) if (!rst) begin
        scyc = scyc + 1;
        if (ev_maw) begin
            saw_addr[saw_wp % QN] = ev_mawaddr & ~(MB - 1); saw_len[saw_wp % QN] = ev_mawlen; saw_id[saw_wp % QN] = ev_mawid; saw_wp = saw_wp + 1;
        end
        if (ev_mw) begin
            if (!sw_act) n_sl_early = n_sl_early + 1;
            else begin
                for (sj = 0; sj < MB; sj = sj + 1) if (ev_mwstrb[sj]) begin
                    off = (sw_addr - BASE) + sj;
                    if (off < 2*REGION) slv_mem[off] = ev_mwdata[sj*8 +: 8]; else n_sl_range = n_sl_range + 1;
                end
                sw_addr = sw_addr + MB; sw_beats = sw_beats + 1;
                if (ev_mwlast) begin
                    if (sw_beats != {24'd0, sw_len} + 1) n_sl_len = n_sl_len + 1;
                    sw_act = 0; sb_id[sb_wp % QN] = sw_id; sb_t[sb_wp % QN] = scyc; sb_wp = sb_wp + 1;
                end
            end
        end
        if (!sw_act && saw_rp != saw_wp) begin
            sw_act = 1; sw_addr = saw_addr[saw_rp % QN]; sw_len = saw_len[saw_rp % QN]; sw_id = saw_id[saw_rp % QN]; sw_beats = 0; saw_rp = saw_rp + 1;
        end
        m_awready = (saw_wp - saw_rp < QN - 2) && !(sawstall > 0 && (rs(0) % 128) < sawstall);
        m_wready  = sw_act && !(swstall > 0 && (rs(0) % 128) < swstall);
        // B:握手前一直举着
        if (ev_mb) begin m_bvalid = 0; sb_rp = sb_rp + 1; end
        if (!m_bvalid && sb_rp != sb_wp && (scyc - sb_t[sb_rp % QN]) >= blat) begin m_bvalid = 1; m_bid = sb_id[sb_rp % QN]; end
        // AR / R
        if (ev_mar) begin if (sar_wp - sar_rp + (sr_act ? 1 : 0) + 1 > max_mar_out) max_mar_out = sar_wp - sar_rp + (sr_act ? 1 : 0) + 1;   // 在途计数
            sar_addr[sar_wp % QN] = ev_maraddr & ~(MB - 1); sar_len[sar_wp % QN] = ev_marlen; sar_id[sar_wp % QN] = ev_marid;
            sar_t[sar_wp % QN] = scyc; sar_wp = sar_wp + 1;
        end
        m_arready = (sar_wp - sar_rp < QN - 2) && !(sarstall > 0 && (rs(0) % 128) < sarstall);
        if (ev_mr) begin
            m_rvalid = 0;
            if (sr_left == 0) sr_act = 0; else begin sr_addr = sr_addr + MB; sr_left = sr_left - 1; end
        end
        // +reorder=<n>(/128):开始回下一笔之前,按概率把「ID 与它前面所有在等的读都不同」的第一笔挪到最前面
        //   —— AXI 允许不同 ID 乱序返回,同 ID 的相对次序不变。用来抓「不同 ID 也叠加在途」的转换器。
        if (!sr_act && reorder > 0 && sar_wp - sar_rp > 1 && (rs(0) % 128) < reorder) begin
            ro_k = -1;
            for (ro_j = sar_rp + 1; ro_j < sar_wp && ro_k < 0; ro_j = ro_j + 1) begin
                ro_ok = 1;
                for (ro_m = sar_rp; ro_m < ro_j; ro_m = ro_m + 1) if (sar_id[ro_m % QN] == sar_id[ro_j % QN]) ro_ok = 0;
                if (ro_ok) ro_k = ro_j;
            end
            if (ro_k >= 0) begin
                ro_a = sar_addr[ro_k % QN]; ro_l = sar_len[ro_k % QN]; ro_i = sar_id[ro_k % QN]; ro_t = sar_t[ro_k % QN];
                for (ro_m = ro_k; ro_m > sar_rp; ro_m = ro_m - 1) begin
                    sar_addr[ro_m % QN] = sar_addr[(ro_m - 1) % QN]; sar_len[ro_m % QN] = sar_len[(ro_m - 1) % QN];
                    sar_id[ro_m % QN] = sar_id[(ro_m - 1) % QN]; sar_t[ro_m % QN] = sar_t[(ro_m - 1) % QN];
                end
                sar_addr[sar_rp % QN] = ro_a; sar_len[sar_rp % QN] = ro_l; sar_id[sar_rp % QN] = ro_i; sar_t[sar_rp % QN] = ro_t;
                n_reord = n_reord + 1;
            end
        end
        if (!sr_act && sar_rp != sar_wp && (scyc - sar_t[sar_rp % QN]) >= rlat - 1) begin
            sr_act = 1; sr_addr = sar_addr[sar_rp % QN]; sr_left = sar_len[sar_rp % QN]; sr_id = sar_id[sar_rp % QN]; sar_rp = sar_rp + 1;
        end
        // +interleave:发下一拍之前,把正在回的这一笔(剩下的拍)放回队首,换一笔「ID 与它、与排在前面的都不同」的接着回
        if (sr_act && !m_rvalid && interleave > 0 && sar_wp != sar_rp && (rs(0) % 128) < interleave) begin
            ro_k = -1;
            for (ro_j = sar_rp; ro_j < sar_wp && ro_k < 0; ro_j = ro_j + 1) begin
                ro_ok = (sar_id[ro_j % QN] != sr_id);
                for (ro_m = sar_rp; ro_m < ro_j; ro_m = ro_m + 1) if (sar_id[ro_m % QN] == sar_id[ro_j % QN]) ro_ok = 0;
                if (ro_ok) ro_k = ro_j;
            end
            if (ro_k >= 0) begin
                ro_a = sar_addr[ro_k % QN]; ro_l = sar_len[ro_k % QN]; ro_i = sar_id[ro_k % QN];
                for (ro_m = ro_k; ro_m > sar_rp; ro_m = ro_m - 1) begin
                    sar_addr[ro_m % QN] = sar_addr[(ro_m - 1) % QN]; sar_len[ro_m % QN] = sar_len[(ro_m - 1) % QN];
                    sar_id[ro_m % QN] = sar_id[(ro_m - 1) % QN]; sar_t[ro_m % QN] = sar_t[(ro_m - 1) % QN];
                end
                sar_addr[sar_rp % QN] = sr_addr; sar_len[sar_rp % QN] = sr_left; sar_id[sar_rp % QN] = sr_id; sar_t[sar_rp % QN] = 0;
                sr_addr = ro_a; sr_left = ro_l; sr_id = ro_i;
                n_ilv = n_ilv + 1;
            end
        end
        if (sr_act && !m_rvalid && !(srgap > 0 && (rs(0) % 128) < srgap)) begin s_drive_r; m_rvalid = 1; end
    end

    // =============== 主控:分轮、收尾 ===============
    integer n_mem_bad = 0, stuck = 0, p;
    initial begin
        wait (!rst);
        for (p = 0; p < phases; p = p + 1) begin
            @(negedge clk);
            phase = p; wreg = p % 2; rreg = 1 - (p % 2); w_left = nw; r_left = nr;
            // 这一轮结束:写读都发完、B 都回来、R 都读完;卡住超过 20000 拍没有任何握手就判失败
            while (!(w_left == 0 && w_state == 0 && r_left == 0 && r_out == 0 && !s_arvalid && b_out == 0) && !stuck) begin
                @(posedge clk);
                if (idle_cyc > 20000) stuck = 1;
            end
            if (stuck) p = phases;
        end
        repeat (20) @(posedge clk);
        for (i = 0; i < 2*REGION; i = i + 1) if (slv_mem[i] !== ref_mem[i]) n_mem_bad = n_mem_bad + 1;
        $display("lean_rsz: S%0d->M%0d pipe=%0d seed=%0d bmode=%0d: 写 %0d 笔 %0d 拍, B %0d 个(未回 %0d), 读 %0d 笔 %0d 拍; 读数据错 %0d 字节, RLAST 错 %0d, ID 错 %0d/%0d, 内存不同 %0d 字节, 从机:长度不符 %0d 早到的 W %0d 越界 %0d%s",
                 S_DW, M_DW, RD_PIPE, seed, bmode, n_wr, n_wbeats, n_b, b_out, n_rd, n_rbeats,
                 n_rdata_bad, n_rlast_bad, n_rid_bad, n_bid_bad, n_mem_bad, n_sl_len, n_sl_early, n_sl_range,
                 stuck ? "  ★卡住:20000 拍没有任何握手" : "");
        $display("lean_rsz: 下游同时在途的读最多 %0d 笔(aridmod=%0d),从机乱序回了 %0d 笔(reorder=%0d),拍级交错换了 %0d 次(interleave=%0d)", max_mar_out, aridmod, n_reord, reorder, n_ilv, interleave);
        if (rerr != 0) $display("lean_rsz: RRESP:错误区的上游拍 %0d 个,RRESP 不对 %0d 拍", n_rresp_err, n_rresp_bad);
        if (!stuck && n_rdata_bad == 0 && n_rlast_bad == 0 && n_rid_bad == 0 && n_bid_bad == 0 && n_mem_bad == 0 && n_rresp_bad == 0 &&
            n_sl_len == 0 && n_sl_early == 0 && n_sl_range == 0 && b_out == 0 && n_wr == phases * nw && n_rd == phases * nr)
            $display("LEAN-COSIM rsz: PASS");
        else $display("LEAN-COSIM rsz: FAIL");
        $finish;
    end
endmodule
