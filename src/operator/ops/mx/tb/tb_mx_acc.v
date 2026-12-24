`timescale 1ns/1ps
//=================================================================
// tb_mx_acc -- mx_shell 单元台:AXI-Lite 配置 + 刁钻的 AXI4 内存模型 + 输出区读回。
//
// 输入(由 models/mx/mx_tb_gen.py 生成,放在 +dir= 指定的目录):
//   mem.hex  内存镜像,32 位字,$readmemh 格式(带 @字地址)
//   cfg.hex  配置:act_base wt_base out_base K N fmt NT act_gstride act_tstride out_gstride out_tstride
//            out_lo out_words(读回区间)expect_err out_scale
//            fmt:0 = MXFP4,1 = MXINT8,2 = NVFP4(这时把 out_scale 写进 OUT_SCALE;DUT 要用编进 NVFP4 的掩码编),
//                3 = MXFP6 E2M3(DUT 要用编进 MXFP6 的掩码编)
// 输出:out.hex(读回区间,一行一个 32 位字),stdout 上的 MXTB 行(拍数、错误)。
// 内存模型(+hostile=1 时):AR / AW / W 的 ready 随机;读延迟 RLAT..RLAT+RJIT 拍随机;R 拍之间随机空拍;
//   最多 MAXOUT 个读突发在途;W 只在它那笔 AW 握手之后才收(mcif_wr_1w 的前提 (D));B 在最后一拍 W 后随机延迟回。
//   +hostile=0:ready 恒 1、读延迟固定 RLAT、不插空拍 —— 用来量满速下的拍数。
// 读口宽 TDW = 宏 MX_RD_DW(缺省 256;512 时一拍 64 字节,读地址要 64 字节对齐,mem.hex 按 mx_tb_gen.py 的 MX_DW=512 布局)。
//=================================================================
module tb_mx_acc;
`ifdef MX_RD_DW
    localparam TDW = `MX_RD_DW;
`else
    localparam TDW = 256;
`endif
    localparam TBB = TDW / 8;  // 读口一拍的字节数
    reg clk = 0, rst_n = 0;
    always #5 clk = ~clk;

    localparam MEMW = 1 << 20;  // 4 MB,32 位字
    reg [31:0]   mem [0:MEMW-1];
    reg [31:0]   cfg [0:15];
    reg [1023:0] dir;
    integer hostile, seed, rlat, rjit, maxout;

    // ---------------- DUT ----------------
    reg         s_awvalid = 0, s_wvalid = 0, s_bready = 1, s_arvalid = 0, s_rready = 1;
    reg  [31:0] s_awaddr = 0, s_wdata = 0, s_araddr = 0;
    wire        s_awready, s_wready, s_bvalid, s_arready, s_rvalid;
    wire [31:0] s_rdata;
    wire [1:0]  s_bresp, s_rresp;

    wire [3:0]   awid, arid;
    wire [31:0]  awaddr, araddr;
    wire [7:0]   awlen, arlen;
    wire [2:0]   awsize, arsize, awprot, arprot;
    wire [1:0]   awburst, arburst;
    wire         awlock, arlock;
    wire [3:0]   awcache, arcache, awqos, arqos;
    wire         awvalid, wvalid, wlast, bready, arvalid, rready;
    reg          awready = 0, wready = 0, bvalid = 0, arready = 0, rvalid = 0, rlast = 0;
    wire [255:0] wdata;
    wire [31:0]  wstrb;
    reg  [TDW-1:0] rdata = 0;
    wire         done_o;

    // 直连模式的响应出错注入(STATUS.berr 的对拍用;缺省 0 = 不注入):+drerr_beat=N 第 N 次读数据握手(从 1 数)回 SLVERR,
    //   +berr_resp=N 第 N 次写响应握手回 SLVERR。拆路模式的读错误用 tb_mx_rdpath 的 +rerr_path / +rerr_beat。
    integer inj_drerr, inj_berr, inj_nr, inj_nb, exp_berr;
    reg     berr_acc = 1'b0;   // 连调几次时每次 start 都清 berr:+expect_berr 时起跑前先读上一次的(和固件 acc_csr_start 一样),最后再并上末次的
    initial begin
        if (!$value$plusargs("drerr_beat=%d", inj_drerr)) inj_drerr = 0;
        if (!$value$plusargs("berr_resp=%d", inj_berr)) inj_berr = 0;
        if (!$value$plusargs("expect_berr=%d", exp_berr)) exp_berr = 0;
        inj_nr = 0; inj_nb = 0;
    end
    always @(posedge clk) begin
        // 非阻塞:同一个沿上被测设计还要采这一拍的 RRESP / BRESP,计数先变就把注入的那一拍改回 OKAY 了
        if (rvalid && rready) inj_nr <= inj_nr + 1;
        if (bvalid && bready) inj_nb <= inj_nb + 1;
    end
    wire [1:0] d_rresp = (inj_drerr != 0 && inj_nr + 1 == inj_drerr) ? 2'b10 : 2'b00;
    wire [1:0] d_bresp = (inj_berr  != 0 && inj_nb + 1 == inj_berr ) ? 2'b10 : 2'b00;
    wire [1:0] p_rresp;   // 拆路模块给上游的 RRESP(下面拆路那一段驱动)

    mx_shell dut (
        .clk           (clk),
        .rst_n         (rst_n),
        .S_AXI_AWVALID (s_awvalid),
        .S_AXI_AWREADY (s_awready),
        .S_AXI_AWADDR  (s_awaddr),
        .S_AXI_WDATA   (s_wdata),
        .S_AXI_WVALID  (s_wvalid),
        .S_AXI_WREADY  (s_wready),
        .S_AXI_WSTRB   (4'hF),
        .S_AXI_BRESP   (s_bresp),
        .S_AXI_BVALID  (s_bvalid),
        .S_AXI_BREADY  (s_bready),
        .S_AXI_ARVALID (s_arvalid),
        .S_AXI_ARREADY (s_arready),
        .S_AXI_ARADDR  (s_araddr),
        .S_AXI_RDATA   (s_rdata),
        .S_AXI_RRESP   (s_rresp),
        .S_AXI_RVALID  (s_rvalid),
        .S_AXI_RREADY  (s_rready),
        .M_AXI_AWID    (awid),
        .M_AXI_AWADDR  (awaddr),
        .M_AXI_AWLEN   (awlen),
        .M_AXI_AWSIZE  (awsize),
        .M_AXI_AWBURST (awburst),
        .M_AXI_AWLOCK  (awlock),
        .M_AXI_AWCACHE (awcache),
        .M_AXI_AWPROT  (awprot),
        .M_AXI_AWQOS   (awqos),
        .M_AXI_AWVALID (awvalid),
        .M_AXI_AWREADY (awready),
        .M_AXI_WDATA   (wdata),
        .M_AXI_WSTRB   (wstrb),
        .M_AXI_WLAST   (wlast),
        .M_AXI_WVALID  (wvalid),
        .M_AXI_WREADY  (wready),
        .M_AXI_BID     (4'd0),
        .M_AXI_BRESP   (d_bresp),
        .M_AXI_BVALID  (bvalid),
        .M_AXI_BREADY  (bready),
        .M_AXI_ARID    (arid),
        .M_AXI_ARADDR  (araddr),
        .M_AXI_ARLEN   (arlen),
        .M_AXI_ARSIZE  (arsize),
        .M_AXI_ARBURST (arburst),
        .M_AXI_ARLOCK  (arlock),
        .M_AXI_ARCACHE (arcache),
        .M_AXI_ARPROT  (arprot),
        .M_AXI_ARQOS   (arqos),
`ifdef MX_TB_2PATH
        .M_AXI_ARVALID (p_arvalid),
        .M_AXI_ARREADY (p_arready),
        .M_AXI_RID     (4'd0),
        .M_AXI_RDATA   (p_rdata),
        .M_AXI_RRESP   (p_rresp),
        .M_AXI_RLAST   (p_rlast),
        .M_AXI_RVALID  (p_rvalid),
        .M_AXI_RREADY  (p_rready),
`else
        .M_AXI_ARVALID (arvalid),
        .M_AXI_ARREADY (arready),
        .M_AXI_RID     (4'd0),
        .M_AXI_RDATA   (rdata),
        .M_AXI_RRESP   (d_rresp),
        .M_AXI_RLAST   (rlast),
        .M_AXI_RVALID  (rvalid),
        .M_AXI_RREADY  (rready),
`endif
        .done_o(done_o));

`ifdef MX_TB_2PATH
    // ---------------- multi-hp 研究:读口 512 位经 axi_rd_2path 拆成两条 256 位读路(板上是 HP2 / HP3 两条链)----------------
    //   台自带的读模型这时收不到 AR(arvalid 接 0),两条路各用一个 tb_mx_rdpath(同一份 mem、同样的 +hostile / +rlat / +maxout)。
    wire         p_arvalid, p_arready, p_rvalid, p_rlast, p_rready;
    wire [511:0] p_rdata;
    wire [1:0]   q0_rresp, q1_rresp;          // p_rresp 在 dut 之前声明
    wire [31:0]  q0_araddr, q1_araddr;
    wire [7:0]   q0_arlen, q1_arlen;
    wire         q0_arvalid, q0_arready, q0_rvalid, q0_rlast, q0_rready;
    wire         q1_arvalid, q1_arready, q1_rvalid, q1_rlast, q1_rready;
    wire [255:0] q0_rdata, q1_rdata;
    assign arvalid = 1'b0;
    assign rready  = 1'b0;
    axi_rd_2path u_2path (
        .clk_i(clk), .rst_i(~rst_n),
        .s_arid_i(arid), .s_araddr_i(araddr), .s_arlen_i(arlen), .s_arvalid_i(p_arvalid), .s_arready_o(p_arready),
        .s_rid_o(), .s_rdata_o(p_rdata), .s_rresp_o(p_rresp), .s_rlast_o(p_rlast), .s_rvalid_o(p_rvalid), .s_rready_i(p_rready),
        .m0_araddr_o(q0_araddr), .m0_arlen_o(q0_arlen), .m0_arvalid_o(q0_arvalid), .m0_arready_i(q0_arready),
        .m0_rdata_i(q0_rdata), .m0_rresp_i(q0_rresp), .m0_rvalid_i(q0_rvalid), .m0_rready_o(q0_rready),
        .m1_araddr_o(q1_araddr), .m1_arlen_o(q1_arlen), .m1_arvalid_o(q1_arvalid), .m1_arready_i(q1_arready),
        .m1_rdata_i(q1_rdata), .m1_rresp_i(q1_rresp), .m1_rvalid_i(q1_rvalid), .m1_rready_o(q1_rready)
    );
    tb_mx_rdpath #(.SEED_OFS(0)) u_path0 (.clk(clk), .rst_n(rst_n), .araddr(q0_araddr), .arlen(q0_arlen), .arvalid(q0_arvalid), .arready(q0_arready),
        .rdata(q0_rdata), .rresp(q0_rresp), .rlast(q0_rlast), .rvalid(q0_rvalid), .rready(q0_rready));
    tb_mx_rdpath #(.SEED_OFS(1)) u_path1 (.clk(clk), .rst_n(rst_n), .araddr(q1_araddr), .arlen(q1_arlen), .arvalid(q1_arvalid), .arready(q1_arready),
        .rdata(q1_rdata), .rresp(q1_rresp), .rlast(q1_rlast), .rvalid(q1_rvalid), .rready(q1_rready));
    // 读错误要传上来:上游每个 512 位拍的 RRESP 非 OKAY 的拍数 = 注入的拍数(每个注入落在不同的 512 位拍里)。
    //   不一致时报 MXTB ERROR(run_case 判 FAIL);只在 +rerr_path 给了的用例里有意义,没注入时两边都是 0。
    integer up_err = 0;
    always @(posedge clk) if (rst_n && p_rvalid && p_rready && p_rresp != 2'b00) up_err = up_err + 1;
    final if (up_err != u_path0.inj + u_path1.inj)
        $display("MXTB ERROR: RRESP lost: injected %0d read errors downstream, upstream saw %0d", u_path0.inj + u_path1.inj, up_err);
    else if (u_path0.inj + u_path1.inj > 0)
        $display("MXTB rresp: injected %0d, upstream %0d -- propagated", u_path0.inj + u_path1.inj, up_err);
    // 上游 AR 的前提:64 字节对齐(拆路模块按整拍对半分)
    always @(posedge clk) if (rst_n && p_arvalid && p_arready && araddr[5:0] != 0) begin $display("MXTB ERROR: 2path ARADDR not 64B aligned %h", araddr); $finish; end
`endif

    function integer rnd; input integer n; begin rnd = (n <= 1) ? 0 : ($urandom % n); end endfunction

    // ---------------- 读:AR 队列 + 带延迟的 R ----------------
    reg [31:0] arq_addr [0:63];
    reg [7:0]  arq_len  [0:63];
    reg [63:0] arq_time [0:63];
    integer arq_wp = 0, arq_rp = 0;
    reg [63:0] now = 0;
    always @(posedge clk) now <= now + 1;

    integer rbeat = 0;
    integer k;
    always @(posedge clk) begin
        if (rst_n) begin
            // AR
            if (arvalid & arready) begin
                if (araddr % TBB != 0) begin $display("MXTB ERROR: ARADDR not %0dB aligned %h", TBB, araddr); $finish; end
                if ((araddr[11:0] + (arlen + 1) * TBB) > 4096) begin $display("MXTB ERROR: read burst crosses 4KB %h len %0d", araddr, arlen); $finish; end
                arq_addr[arq_wp % 64] = araddr; arq_len[arq_wp % 64] = arlen;
                arq_time[arq_wp % 64] = now + rlat + rnd(rjit + 1);
                arq_wp = arq_wp + 1;
            end
            arready <= hostile ? ((arq_wp - arq_rp) < maxout) && (rnd(4) != 0) : ((arq_wp - arq_rp) < maxout);
            // R
            if (rvalid & rready) begin
                rbeat = rbeat + 1;
                if (rlast) begin arq_rp = arq_rp + 1; rbeat = 0; end
            end
            if (~rvalid | rready) begin
                if ((arq_rp < arq_wp) && (now >= arq_time[arq_rp % 64]) && (!hostile || rnd(5) != 0)) begin
                    rvalid <= 1'b1;
                    for (k = 0; k < TDW / 32; k = k + 1)
                        rdata[32*k +: 32] <= mem[((arq_addr[arq_rp % 64] + rbeat * TBB) >> 2) + k];
                    rlast <= (rbeat == arq_len[arq_rp % 64]);
                end else begin
                    rvalid <= 1'b0; rlast <= 1'b0;
                end
            end
        end
    end
    // 注意:上面 rvalid&rready 握手那拍 rbeat 已加一,下一拍数据按新的 rbeat 取 —— 与 rvalid 同拍更新是对的

    // ---------------- 写:AW 之后才收 W ----------------
    reg [31:0] w_addr;
    reg [7:0]  w_len, w_cnt;
    reg        w_have = 0;
    integer    b_pend = 0, b_wait = 0, nwrites = 0, wslow = 0, wtick = 0;
    always @(posedge clk) begin
        if (rst_n) begin
            if (awvalid & awready) begin w_addr = awaddr; w_len = awlen; w_cnt = 0; w_have = 1;
                if (awaddr[4:0] != 0) begin $display("MXTB ERROR: AWADDR not aligned %h", awaddr); $finish; end end
            if (wvalid & wready) begin
                if (wstrb != 32'hFFFFFFFF) begin $display("MXTB ERROR: partial WSTRB"); $finish; end
                for (k = 0; k < 8; k = k + 1) mem[((w_addr + w_cnt * 32) >> 2) + k] = wdata[32*k +: 32];
                nwrites = nwrites + 1;
                if (wlast != (w_cnt == w_len)) begin $display("MXTB ERROR: WLAST mismatch"); $finish; end
                if (wlast) begin w_have = 0; b_pend = b_pend + 1; end
                w_cnt = w_cnt + 1;
            end
            // +wslow=<n>(默认 0 = 不起作用):每 n 拍才给一次 AWREADY 的机会,把写回压慢,用来把输出 FIFO 顶到信用的上限。
            //   用拍计数而不是随机数,所以不带这个参数时随机序列不受影响(同一 seed 结果可复现)。
            wtick = wtick + 1;
            awready <= ~w_have & ~(awvalid & awready) & (!hostile || rnd(3) != 0) & ((wslow <= 1) || (wtick % wslow == 0));
            wready  <= w_have & ~(wvalid & wready & wlast) & (!hostile || rnd(3) != 0);
            if (bvalid & bready) begin bvalid <= 1'b0; b_pend = b_pend - 1; end
            else if (b_pend > 0 && !bvalid && (!hostile || rnd(4) == 0)) bvalid <= 1'b1;
        end
    end

    // ---------------- AXI-Lite 主 ----------------
    // 寄存器偏移(B4:生成的 mx_csr.v,布局见 docs/csr/mx_csr.md)
    localparam [7:0] R_CTRL = 8'h00, R_STATUS = 8'h04, R_ID = 8'h08, R_CYCLES = 8'h0C, R_FMT = 8'h10, R_ENGINE_ERR = 8'h14,
                     R_ACT_BASE = 8'h40, R_WT_BASE = 8'h44, R_OUT_BASE = 8'h48, R_ACT_GSTRIDE = 8'h4C, R_ACT_TSTRIDE = 8'h50,
                     R_OUT_GSTRIDE = 8'h54, R_OUT_TSTRIDE = 8'h58, R_K = 8'h80, R_N = 8'h84, R_NT = 8'h88, R_OUT_SCALE = 8'hC0;
    localparam [3:0] FMT_FP16 = 4'd2, FMT_MXINT8 = 4'd7, FMT_E2M3 = 4'd11, FMT_MXFP4 = 4'd12, FMT_NVFP4 = 4'd13,   // 格式编号(acc_fmt.vh)
                     FMT_FP8_E4M3 = 4'd4, FMT_MXFP8_E4M3 = 4'd8, FMT_MXFP8_E5M2 = 4'd9;
    task csr_wr; input [7:0] off; input [31:0] v;
        begin
            @(posedge clk); s_awaddr <= {24'b0, off}; s_wdata <= v; s_awvalid <= 1; s_wvalid <= 1;
            @(posedge clk); while (!s_awready) @(posedge clk);
            s_awvalid <= 0; s_wvalid <= 0;
            while (!s_bvalid) @(posedge clk);
            @(posedge clk);
        end
    endtask
    task csr_rd; input [7:0] off; output [31:0] v;
        begin
            @(posedge clk); s_araddr <= {24'b0, off}; s_arvalid <= 1;
            @(posedge clk); while (!s_arready) @(posedge clk);
            s_arvalid <= 0;
            while (!s_rvalid) @(posedge clk);
            v = s_rdata;
            @(posedge clk);
        end
    endtask

    integer fd, i, to, ncalls;
    reg [31:0] st, cyc, eerr;
    initial begin
        if (!$value$plusargs("dir=%s", dir)) dir = ".";
        if (!$value$plusargs("hostile=%d", hostile)) hostile = 1;
        if (!$value$plusargs("seed=%d", seed)) seed = 1;
        if (!$value$plusargs("rlat=%d", rlat)) rlat = 20;
        if (!$value$plusargs("rjit=%d", rjit)) rjit = hostile ? 60 : 0;
        if (!$value$plusargs("maxout=%d", maxout)) maxout = 4;
        if (!$value$plusargs("calls=%d", ncalls)) ncalls = 1;
        if (!$value$plusargs("wslow=%d", wslow)) wslow = 0;
        k = $urandom(seed);
        for (i = 0; i < MEMW; i = i + 1) mem[i] = 32'hDEADBEEF;
        $readmemh({dir, "/mem.hex"}, mem);
        $readmemh({dir, "/cfg.hex"}, cfg);
        repeat (5) @(posedge clk); rst_n = 1; repeat (5) @(posedge clk);

        csr_rd(R_ID, st);   // ID = {格式掩码, 版本 1, 算子编号 10}
        if (st[15:0] != 16'h010A) begin $display("MXTB ERROR: ID reg %h", st); $finish; end
        // 同一组配置连调 ncalls 次(第二次起检查 busy 清掉、done 被 start 清)
        repeat (ncalls) begin
            csr_wr(R_ACT_BASE, cfg[0]); csr_wr(R_WT_BASE, cfg[1]); csr_wr(R_OUT_BASE, cfg[2]); csr_wr(R_K, cfg[3]); csr_wr(R_N, cfg[4]);
            //   cfg[5]:0 MXFP4、1 MXINT8、2 NVFP4、3 MXFP6 E2M3、4 FP8 E4M3 按通道、5 MXFP8 E4M3、6 MXFP8 E5M2(mx_tb_gen.py)
            csr_wr(R_FMT, {20'd0, FMT_FP16, (cfg[5] == 32'd2 ? FMT_NVFP4 : cfg[5] == 32'd3 ? FMT_E2M3 : cfg[5] == 32'd4 ? FMT_FP8_E4M3
                                         : cfg[5] == 32'd5 ? FMT_MXFP8_E4M3 : cfg[5] == 32'd6 ? FMT_MXFP8_E5M2
                                         : cfg[5][0] ? FMT_MXINT8 : FMT_MXFP4), FMT_FP16});
            if (cfg[5] == 32'd2) csr_wr(R_OUT_SCALE, cfg[14]);
            csr_wr(R_NT, cfg[6]); csr_wr(R_ACT_GSTRIDE, cfg[7]); csr_wr(R_ACT_TSTRIDE, cfg[8]); csr_wr(R_OUT_GSTRIDE, cfg[9]);
            csr_wr(R_OUT_TSTRIDE, cfg[10]);
            //   只在注入用例里多读这一次:多一次 CSR 读会挪动起跑时刻,随机读延迟下拍数就和原来的基线对不上了
            if (exp_berr != 0) begin csr_rd(R_STATUS, st); berr_acc = berr_acc | st[3]; end
            csr_wr(R_CTRL, 32'd1);   // start,子功能 0 = gemv
            to = 0; st = 0;
            //   STATUS:bit0 done、bit1 err、bit2 busy。配置不合法时只置 err(done 不会来)
            while (!st[0] && !st[1] && to < 4000000) begin csr_rd(R_STATUS, st); to = to + 1; end
            csr_rd(R_ENGINE_ERR, eerr);   // bit0 fmt_err(配置不合法)、bit1 int_err(引擎内部一致性错,只为调试)
            // ⚠ Verilator 里 $finish 之后同一进程的语句还会接着执行,所以下面都用 if / else 串起来
            if (cfg[13] != 32'd0) begin
                if (st[1] && !st[0]) $display("MXTB PASS-ERR expected config error flagged (STATUS=%h ENGINE_ERR=%h)", st, eerr);
                else $display("MXTB ERROR: expected err, STATUS=%h", st);
                $finish;
            end else if (!st[0]) begin
                $display("MXTB ERROR: TIMEOUT STATUS=%h ENGINE_ERR=%h", st, eerr); $finish;
            end else if (eerr[1]) begin
                $display("MXTB ERROR: engine int_err set ENGINE_ERR=%h", eerr); $finish;
            end else begin
                csr_rd(R_CYCLES, cyc);
                $display("MXTB done STATUS=%h cycles=%0d writes=%0d", st, cyc, nwrites);
            end
        end
        repeat (200) @(posedge clk);   // 让最后的 B 回来
        // STATUS.berr(bit3)在最后的 B 回来之后再读一次:写响应出错可能在 done 之后才到。
        //   +expect_berr=1 时没看到 berr 报 MXTB ERROR;没给时看到 berr 也报(不注入就不该有)
        csr_rd(R_STATUS, st); berr_acc = berr_acc | st[3];
        if (berr_acc) $display("[tb] STATUS.berr = 1 (last STATUS=%h)", st);
        if (berr_acc != (exp_berr != 0)) $display("MXTB ERROR: STATUS.berr = %0d, expected %0d (STATUS=%h)", berr_acc, exp_berr != 0, st);
        fd = $fopen({dir, "/out.hex"}, "w");
        for (i = 0; i < cfg[12]; i = i + 1) $fdisplay(fd, "%08h", mem[(cfg[11] >> 2) + i]);
        $fclose(fd);
        $display("MXTB FINISHED");
        $finish;
    end
endmodule
