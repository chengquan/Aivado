`timescale 1ns/1ps
//=================================================================
// tb_wsplit_lean —— 写突发 4KB 拆分器 axi_wr_4kb_split 单独的测试台(这个模块写好之后一直没有接进 SoC,也没有测过)。
//   上游:随机的 INCR 写突发(地址按拍对齐、长度 1 ~ MAXLEN 拍,一部分故意跨 4KB),一次一笔(等 B 回来再发下一笔)。
//   下游:行为级从机,AW / W READY 随机地压,B 晚几拍回;落在「错误区」(256 字节块号 % 8 == 5)的段回 SLVERR。
//   判据:① 下游每一笔突发都不跨 4KB;② 下游每笔的拍数 = AWLEN + 1,WLAST 在最后一拍;③ 从机内存和参考内存逐字节相同;
//        ④ 上游每笔只回一个 B,BRESP = 这一笔拆出来的各段 BRESP 的或;⑤ 没有卡住;
//        ⑥不跨 4KB 的笔从上游 AWVALID 起到 B 握手,每一拍 m_* 与 s_* 逐位相同(= 一根线,不加拍);
//        ⑦ 下游侧的 AXI 规矩:VALID 拉起后到握手前不撤、AW / W 的内容不变;上游 B 同样。
//   下游从机的 BID 回的是这一段 AW 的 ID(不是恒 0)。
//       +seed=<n> +n=<笔数> +stall=<0..127> +maxlen=<拍>
//=================================================================
module tb_wsplit_lean;
    localparam DW = 256, IDW = 4, SB = DW / 8, MEMB = 65536;
    reg clk = 0, rst = 1;
    always #5 clk = ~clk;
    reg  [IDW-1:0] s_awid = 0; reg [31:0] s_awaddr = 0; reg [7:0] s_awlen = 0; reg s_awvalid = 0; wire s_awready;
    reg  [DW-1:0] s_wdata = 0; reg s_wlast = 0, s_wvalid = 0; wire s_wready;
    wire [IDW-1:0] s_bid; wire [1:0] s_bresp; wire s_bvalid; reg s_bready = 0;
    wire [IDW-1:0] m_awid; wire [31:0] m_awaddr; wire [7:0] m_awlen; wire [1:0] m_awburst; wire m_awvalid; reg m_awready = 0;
    wire [DW-1:0] m_wdata; wire [DW/8-1:0] m_wstrb; wire m_wlast, m_wvalid; reg m_wready = 0;
    reg [IDW-1:0] m_bid = 0; reg [1:0] m_bresp = 0; reg m_bvalid = 0; wire m_bready;

    axi_wr_4kb_split #(.DW(DW), .IDW(IDW)) dut (
        .clk_i(clk), .rst_i(rst),
        .s_awid_i(s_awid), .s_awaddr_i(s_awaddr), .s_awlen_i(s_awlen), .s_awburst_i(2'b01), .s_awvalid_i(s_awvalid), .s_awready_o(s_awready),
        .s_wdata_i(s_wdata), .s_wstrb_i({DW/8{1'b1}}), .s_wlast_i(s_wlast), .s_wvalid_i(s_wvalid), .s_wready_o(s_wready),
        .s_bid_o(s_bid), .s_bresp_o(s_bresp), .s_bvalid_o(s_bvalid), .s_bready_i(s_bready),
        .m_awid_o(m_awid), .m_awaddr_o(m_awaddr), .m_awlen_o(m_awlen), .m_awburst_o(m_awburst), .m_awvalid_o(m_awvalid), .m_awready_i(m_awready),
        .m_wdata_o(m_wdata), .m_wstrb_o(m_wstrb), .m_wlast_o(m_wlast), .m_wvalid_o(m_wvalid), .m_wready_i(m_wready),
        .m_bid_i(m_bid), .m_bresp_i(m_bresp), .m_bvalid_i(m_bvalid), .m_bready_o(m_bready));

    integer seed, seed0, nb, stall, maxlen;
    // 随机数:自己的线性同余(Verilator 的 $random(seed) 低位规律太强,地址几乎都落在 2 的高次幂上)。取高位,非负。
    reg [63:0] lcg_s = 64'd1;
    function integer rr; input integer d; begin lcg_s = lcg_s * 64'd6364136223846793005 + 64'd1442695040888963407; rr = lcg_s[62:32]; end endfunction
    reg [7:0] ref_mem [0:MEMB-1]; reg [7:0] slv_mem [0:MEMB-1];
    integer i, j, k;

    // ---- 上游:一次一笔
    integer sent = 0, bdone = 0, w_left = 0, n_cross = 0, n_bresp_bad = 0, n_bid_bad = 0, n_extra_b = 0;
    reg busy = 0; reg cur_cross = 0; integer n_pass = 0; reg [31:0] cur_addr; reg [7:0] cur_len; reg [1:0] exp_resp; reg [IDW-1:0] cur_id; integer wbeat = 0;
    function [1:0] err_of; input [31:0] a; err_of = ((a / 256) % 8 == 5) ? 2'd2 : 2'd0; endfunction
    initial begin
        if (!$value$plusargs("seed=%d", seed)) seed = 1;
        seed0 = seed; lcg_s = 64'd1000003 * seed + 64'd77;
        if (!$value$plusargs("n=%d", nb)) nb = 400;
        if (!$value$plusargs("stall=%d", stall)) stall = 50;
        if (!$value$plusargs("maxlen=%d", maxlen)) maxlen = 256;
        for (i = 0; i < MEMB; i = i + 1) begin ref_mem[i] = 0; slv_mem[i] = 0; end
        repeat (5) @(posedge clk); rst = 0;
    end
    always @(negedge clk) if (!rst) begin
        if (s_awvalid && aw_hs) s_awvalid = 0;
        if (s_wvalid && w_hs) begin
            if (w_left == 0) begin s_wvalid = 0; s_wlast = 0; end
            else begin
                w_left = w_left - 1; wbeat = wbeat + 1;
                for (k = 0; k < SB; k = k + 1) s_wdata[k*8 +: 8] = rr(0);
                for (k = 0; k < SB; k = k + 1) ref_mem[(cur_addr + wbeat*SB + k) % MEMB] = s_wdata[k*8 +: 8];
                s_wlast = (w_left == 0);
            end
        end
        if (!busy && sent < nb) begin
            cur_len = (rr(0) % 8 == 0) ? (maxlen - 1) : (rr(0) % maxlen);
            cur_addr = (rr(0) % ((MEMB - 256*SB) / SB)) * SB;
            if (rr(0) % 3 == 0) cur_addr = ((cur_addr / 4096) * 4096 + 4096 - (1 + rr(0) % 8) * SB) % (MEMB - 256*SB);   // 故意落在页尾附近
            cur_id = rr(0) % 16;
            s_awaddr = cur_addr; s_awlen = cur_len; s_awid = cur_id; s_awvalid = 1;
            w_left = cur_len; wbeat = 0; s_wvalid = 1; s_wlast = (cur_len == 0);
            for (k = 0; k < SB; k = k + 1) s_wdata[k*8 +: 8] = rr(0);
            for (k = 0; k < SB; k = k + 1) ref_mem[(cur_addr + k) % MEMB] = s_wdata[k*8 +: 8];
            exp_resp = 0;
            for (j = 0; j <= cur_len; j = j + 1) exp_resp = exp_resp | err_of(cur_addr + j*SB);
            busy = 1; sent = sent + 1;
            cur_cross = (cur_addr / 4096 != (cur_addr + (cur_len + 1) * SB - 1) / 4096);
            if (cur_cross) n_cross = n_cross + 1; else n_pass = n_pass + 1;
            if (trc && sent <= 12) $display("burst %0d: addr=%0h len=%0d", sent, cur_addr, cur_len);
        end
        s_bready = (rr(0) % 128) >= stall / 2;
    end
    reg aw_hs = 0, w_hs = 0;
    always @(posedge clk) begin
        aw_hs <= s_awvalid && s_awready; w_hs <= s_wvalid && s_wready;
        if (!rst && s_bvalid && s_bready) begin
            if (!busy) n_extra_b = n_extra_b + 1;
            if (s_bresp !== exp_resp) n_bresp_bad = n_bresp_bad + 1;
            if (s_bid !== cur_id) n_bid_bad = n_bid_bad + 1;
            busy = 0; bdone = bdone + 1;
        end
    end

    // ---- 下游从机
    integer n_seg = 0, n_seg_cross = 0, n_len_bad = 0, n_last_bad = 0, seg_beat = 0, seg_open = 0, b_due = 0;
    reg [31:0] seg_addr; reg [7:0] seg_len; reg [1:0] seg_resp; reg [IDW-1:0] seg_id; reg [IDW-1:0] pend_id [0:7];
    reg b_hs = 0;
    integer pend_b = 0; reg [1:0] pend_resp [0:7]; integer pb_wp = 0, pb_rp = 0;
    always @(negedge clk) if (!rst) begin
        m_awready = !seg_open && (rr(0) % 128) >= stall;
        m_wready = seg_open && (rr(0) % 128) >= stall;
        if (m_bvalid && b_hs) m_bvalid = 0;   // 握手在上升沿锁下来,这里才撤(在上升沿用阻塞赋值撤会和被测模块抢同一个沿)
        if (!m_bvalid && pb_rp != pb_wp && rr(0) % 4 == 0) begin m_bvalid = 1; m_bresp = pend_resp[pb_rp % 8]; m_bid = pend_id[pb_rp % 8]; end
    end
    always @(posedge clk) if (!rst) begin
        if (m_awvalid && m_awready) begin
            seg_addr = m_awaddr; seg_len = m_awlen; seg_id = m_awid; seg_beat = 0; seg_open = 1; seg_resp = 0; n_seg = n_seg + 1;
            if (m_awaddr / 4096 != (m_awaddr + (m_awlen + 1) * SB - 1) / 4096) n_seg_cross = n_seg_cross + 1;
        end
        if (m_wvalid && m_wready) begin
            for (k = 0; k < SB; k = k + 1) slv_mem[(seg_addr + seg_beat*SB + k) % MEMB] = m_wdata[k*8 +: 8];
            seg_resp = seg_resp | err_of(seg_addr + seg_beat*SB);
            if (m_wlast != (seg_beat == seg_len)) n_last_bad = n_last_bad + 1;
            if (seg_beat > seg_len) n_len_bad = n_len_bad + 1;
            if (m_wlast) begin seg_open = 0; pend_resp[pb_wp % 8] = seg_resp; pend_id[pb_wp % 8] = seg_id; pb_wp = pb_wp + 1; end
            seg_beat = seg_beat + 1;
        end
        b_hs <= m_bvalid && m_bready;
        if (m_bvalid && m_bready) pb_rp = pb_rp + 1;
    end

    // ---- +trace:前 300 拍逐拍打状态
    integer tcyc = 0; reg trc = 0;
    initial trc = $test$plusargs("trace");
    always @(posedge clk) if (!rst && trc && tcyc < 300) begin
        tcyc = tcyc + 1;
        $display("t%0d st=%0d left=%0d wcnt=%0d chunk=%0d | s_aw %b%b s_w %b%b last%b s_b %b%b | m_aw %b%b len=%0d addr=%0h m_w %b%b last%b m_b %b%b | w_left=%0d seg_open=%0d pb=%0d/%0d",
            tcyc, dut.st, dut.left_q, dut.wcnt_q, dut.chunk_w, s_awvalid, s_awready, s_wvalid, s_wready, s_wlast, s_bvalid, s_bready,
            m_awvalid, m_awready, m_awlen, m_awaddr, m_wvalid, m_wready, m_wlast, m_bvalid, m_bready, w_left, seg_open, pb_rp, pb_wp);
    end

    // ---- ⑥ 直通笔 = 一根线;⑦ 握手规矩
    integer n_wire_cyc = 0, n_wire_bad = 0, n_proto_bad = 0;
    reg pm_aw = 0, pm_w = 0, ps_b = 0; reg [31:0] pm_awaddr; reg [7:0] pm_awlen; reg [DW-1:0] pm_wdata; reg pm_wlast; reg [1:0] ps_bresp;
    always @(posedge clk) if (!rst) begin
        if (busy && !cur_cross) begin
            n_wire_cyc = n_wire_cyc + 1;
            // READY 只在对应的 VALID 为 1 时比(VALID 为 0 时 READY 不决定任何握手;直通笔在途时本模块不收下一笔 AW)
            if (m_awvalid !== s_awvalid || (s_awvalid && s_awready !== m_awready) || m_wvalid !== s_wvalid || (s_wvalid && s_wready !== m_wready) ||
                s_bvalid !== m_bvalid || (m_bvalid && m_bready !== s_bready) ||
                (s_awvalid && (m_awaddr !== s_awaddr || m_awlen !== s_awlen || m_awid !== s_awid)) ||
                (s_wvalid && (m_wdata !== s_wdata || m_wlast !== s_wlast)) ||
                (m_bvalid && (s_bresp !== m_bresp || s_bid !== m_bid))) begin
                n_wire_bad = n_wire_bad + 1;
                if (n_wire_bad <= 5) $display("WIRE MISMATCH t=%0t burst %0d st=%0d aw %b%b/%b%b w %b%b/%b%b b %b%b/%b%b", $time, sent, dut.st, s_awvalid, s_awready, m_awvalid, m_awready, s_wvalid, s_wready, m_wvalid, m_wready, s_bvalid, s_bready, m_bvalid, m_bready);
            end
        end
        if (pm_aw && (!m_awvalid || m_awaddr !== pm_awaddr || m_awlen !== pm_awlen)) n_proto_bad = n_proto_bad + 1;
        if (pm_w && (!m_wvalid || m_wdata !== pm_wdata || m_wlast !== pm_wlast)) n_proto_bad = n_proto_bad + 1;
        if (ps_b && (!s_bvalid || s_bresp !== ps_bresp)) n_proto_bad = n_proto_bad + 1;
        pm_aw = m_awvalid && !m_awready; pm_awaddr = m_awaddr; pm_awlen = m_awlen;
        pm_w = m_wvalid && !m_wready; pm_wdata = m_wdata; pm_wlast = m_wlast;
        ps_b = s_bvalid && !s_bready; ps_bresp = s_bresp;
    end

    // ---- 结束
    integer idle = 0, last_done = -1, n_mem_bad;
    always @(posedge clk) if (!rst) begin
        if (bdone != last_done) begin last_done = bdone; idle = 0; end else idle = idle + 1;
        if (bdone == nb || idle > 20000) begin
            n_mem_bad = 0;
            for (i = 0; i < MEMB; i = i + 1) if (slv_mem[i] !== ref_mem[i]) n_mem_bad = n_mem_bad + 1;
            $display("lean_wsplit: seed=%0d stall=%0d maxlen=%0d: 上游 %0d 笔(跨 4KB 的 %0d 笔),下游 %0d 段;下游跨 4KB %0d 段,WLAST 错 %0d,拍数超 %0d;B:多出来的 %0d,BRESP 错 %0d,BID 错 %0d;内存不同 %0d 字节;直通 %0d 笔 %0d 拍、和线不同 %0d 拍;握手规矩错 %0d%s",
                     seed0, stall, maxlen, bdone, n_cross, n_seg, n_seg_cross, n_last_bad, n_len_bad, n_extra_b, n_bresp_bad, n_bid_bad, n_mem_bad, n_pass, n_wire_cyc, n_wire_bad, n_proto_bad,
                     (bdone == nb) ? "" : "  ★卡住");
            if (bdone == nb && n_seg_cross == 0 && n_last_bad == 0 && n_len_bad == 0 && n_extra_b == 0 && n_bresp_bad == 0 && n_bid_bad == 0 && n_mem_bad == 0 && n_wire_bad == 0 && n_proto_bad == 0 && n_pass > 0)
                $display("LEAN-COSIM wsplit: PASS");
            else $display("LEAN-COSIM wsplit: FAIL");
            $finish;
        end
    end
endmodule
