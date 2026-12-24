`timescale 1ns/1ps
`include "CONV_defines.vh"
//=================================================================
// tb_dw_acc -- dw_shell 端到端对拍:通过 AXI-Lite 配置+启动,数据走真 AXI 到 dram128,
//   最后从内存读回逐字节比。这是"算子能不能用"的判据(前两个 tb 只验到引擎内部)。
//   跑法:bash src/operator/ops/dw/tb/run_dw_acc.sh
//=================================================================
module tb_dw_acc;

`ifndef TB_WIN
  `define TB_WIN 8
`endif
`ifndef TB_BOFF
  `define TB_BOFF 0
`endif
`ifndef TB_HOUT
  `define TB_HOUT 6
`endif
`ifndef TB_S
  `define TB_S 1
`endif
`ifndef TB_PX
  `define TB_PX 0
`endif
`ifndef TB_PY
  `define TB_PY 0
`endif

    localparam LANES  = `I8_AXI_DAT_WIDTH / 8;
    localparam K = 3, KK = K * K;
    localparam AXI_DW = `I8_AXI_DAT_WIDTH;
    localparam MEMW   = AXI_DW / 8;
    localparam MULT_DW = 18, BIAS_DW = 16;
    // 以 WIN 为输入、按标准公式推 WOUT —— 和 models/fw_specs/mobilenetv2.json 的层表同一套算法
    //   (反过来由 WOUT 推 WIN 的话,stride-2 时会推出 111 而不是板上真实的 112)。
    localparam S = `TB_S, WIN = `TB_WIN, HOUT = `TB_HOUT, PX = `TB_PX;
    localparam PY          = `TB_PY;
    localparam WOUT        = (WIN + 2 * PX - K) / S + 1;
    localparam HIN         = (HOUT - 1) * S + K;  // PY=0:纵向边界行已含在这 HIN 行里
    localparam HIN_R       = HIN - 2 * PY;        // PY=1:真实输入行数(算子自己补边界)
    localparam PARAM_BEATS = ((LANES * (MULT_DW + BIAS_DW + 5)) + AXI_DW - 1) / AXI_DW;

    // TB_BOFF 把 base 推离 4KB 边界,逼算子真的去切 burst(AXI4 不许 burst 跨 4KB 页)
    localparam IN_BASE = 32'h80100000 + `TB_BOFF, WT_BASE = 32'h80300000 + `TB_BOFF,
               PAR_BASE = 32'h80400000 + `TB_BOFF, OUT_BASE = 32'h80500000 + `TB_BOFF;

    reg clk = 0, rst_n = 0;  always #5 clk = ~clk;

    // ---- AXI-Lite ----
    reg         S_AWVALID, S_WVALID, S_BREADY, S_ARVALID, S_RREADY;
    reg  [31:0] S_AWADDR, S_WDATA, S_ARADDR;
    wire        S_AWREADY, S_WREADY, S_BVALID, S_ARREADY, S_RVALID;
    wire [31:0] S_RDATA;
    wire [1:0]  S_BRESP, S_RRESP;

    // ---- AXI4 主口 ----
    wire [3:0]                     M_AWID, M_ARID, M_BID, M_RID;
    wire [31:0]                    M_AWADDR, M_ARADDR;
    wire [`log2_AXI_BURST_LEN-1:0] M_AWLEN, M_ARLEN;
    wire [2:0]                     M_AWSIZE, M_ARSIZE, M_AWPROT, M_ARPROT;
    wire [1:0]                     M_AWBURST, M_ARBURST, M_BRESP, M_RRESP;
    wire [3:0]                     M_AWCACHE, M_ARCACHE, M_AWQOS, M_ARQOS;
    wire                           M_AWLOCK, M_ARLOCK, M_AWVALID, M_AWREADY, M_ARVALID, M_ARREADY;
    wire [AXI_DW-1:0]              M_WDATA, M_RDATA;
    wire [AXI_DW/8-1:0]            M_WSTRB;
    wire                           M_WLAST, M_WVALID, M_WREADY, M_BVALID, M_BREADY, M_RLAST, M_RVALID, M_RREADY;
    wire                           done_o;

    dw_shell #(.M_AXI_ID_WIDTH(4), .M_AXI_DATA_WIDTH(AXI_DW), .DW_K(K)) dut (
        .clk           (clk),
        .rst_n         (rst_n),
        .S_AXI_AWVALID (S_AWVALID),
        .S_AXI_AWREADY (S_AWREADY),
        .S_AXI_AWADDR  (S_AWADDR),
        .S_AXI_WDATA   (S_WDATA),
        .S_AXI_WVALID  (S_WVALID),
        .S_AXI_WREADY  (S_WREADY),
        .S_AXI_WSTRB   (4'hF),
        .S_AXI_BRESP   (S_BRESP),
        .S_AXI_BVALID  (S_BVALID),
        .S_AXI_BREADY  (S_BREADY),
        .S_AXI_ARVALID (S_ARVALID),
        .S_AXI_ARREADY (S_ARREADY),
        .S_AXI_ARADDR  (S_ARADDR),
        .S_AXI_RDATA   (S_RDATA),
        .S_AXI_RRESP   (S_RRESP),
        .S_AXI_RVALID  (S_RVALID),
        .S_AXI_RREADY  (S_RREADY),
        .M_AXI_AWID    (M_AWID),
        .M_AXI_AWADDR  (M_AWADDR),
        .M_AXI_AWLEN   (M_AWLEN),
        .M_AXI_AWSIZE  (M_AWSIZE),
        .M_AXI_AWBURST (M_AWBURST),
        .M_AXI_AWLOCK  (M_AWLOCK),
        .M_AXI_AWCACHE (M_AWCACHE),
        .M_AXI_AWPROT  (M_AWPROT),
        .M_AXI_AWQOS   (M_AWQOS),
        .M_AXI_AWVALID (M_AWVALID),
        .M_AXI_AWREADY (M_AWREADY),
        .M_AXI_WDATA   (M_WDATA),
        .M_AXI_WSTRB   (M_WSTRB),
        .M_AXI_WLAST   (M_WLAST),
        .M_AXI_WVALID  (M_WVALID),
        .M_AXI_WREADY  (M_WREADY),
        .M_AXI_BID     (M_BID),
        .M_AXI_BRESP   (M_BRESP),
        .M_AXI_BVALID  (M_BVALID),
        .M_AXI_BREADY  (M_BREADY),
        .M_AXI_ARID    (M_ARID),
        .M_AXI_ARADDR  (M_ARADDR),
        .M_AXI_ARLEN   (M_ARLEN),
        .M_AXI_ARSIZE  (M_ARSIZE),
        .M_AXI_ARBURST (M_ARBURST),
        .M_AXI_ARLOCK  (M_ARLOCK),
        .M_AXI_ARCACHE (M_ARCACHE),
        .M_AXI_ARPROT  (M_ARPROT),
        .M_AXI_ARQOS   (M_ARQOS),
        .M_AXI_ARVALID (M_ARVALID),
        .M_AXI_ARREADY (M_ARREADY),
        .M_AXI_RID     (M_RID),
        .M_AXI_RDATA   (M_RDATA),
        .M_AXI_RRESP   (M_RRESP),
        .M_AXI_RLAST   (M_RLAST),
        .M_AXI_RVALID  (M_RVALID),
        .M_AXI_RREADY  (M_RREADY),
        .done_o(done_o));

    dram128 #(.MEM_BASE(32'h80000000), .MEM_BYTES(32'h00800000), .DW(AXI_DW)) u_dram (
        .clk     (clk),
        .rst_n   (rst_n),
        .awid    (M_AWID),
        .awaddr  (M_AWADDR),
        .awlen   (M_AWLEN),
        .awvalid (M_AWVALID),
        .awready (M_AWREADY),
        .wdata   (M_WDATA),
        .wstrb   (M_WSTRB),
        .wlast   (M_WLAST),
        .wvalid  (M_WVALID),
        .wready  (M_WREADY),
        .bid     (M_BID),
        .bresp   (M_BRESP),
        .bvalid  (M_BVALID),
        .bready  (M_BREADY),
        .arid    (M_ARID),
        .araddr  (M_ARADDR),
        .arlen   (M_ARLEN),
        .arvalid (M_ARVALID),
        .arready (M_ARREADY),
        .rid     (M_RID),
        .rdata   (M_RDATA),
        .rresp   (M_RRESP),
        .rlast   (M_RLAST),
        .rvalid  (M_RVALID),
        .rready  (M_RREADY));

    // ---- AXI-Lite 写/读任务 ----
    // BREADY/RREADY 常拉高:末尾拉低会在 BVALID 还挂着时把它锁死,下一次写被 ~BVALID 条件挡住 → 死锁。
    // 寄存器偏移(B4:生成的 dw_csr.v,布局见 docs/csr/dw_csr.md)
    localparam [31:0] D_CTRL = 32'h00, D_STATUS = 32'h04,
                      D_IN_BASE = 32'h40, D_OUT_BASE = 32'h44, D_WT_BASE = 32'h48, D_PARAM_BASE = 32'h4C,
                      D_IN_LINE_STRIDE = 32'h50, D_OUT_LINE_STRIDE = 32'h54,
                      D_WIN = 32'h80, D_WOUT = 32'h84, D_HOUT = 32'h88, D_HIN = 32'h8C, D_STRIDE_PAD = 32'h90,
                      D_ACT = 32'hC0;
    task cw; input [31:0] a; input [31:0] d;
        begin
            @(posedge clk); #1 S_AWADDR = a; S_WDATA = d; S_AWVALID = 1; S_WVALID = 1;
            @(posedge clk); while (!(S_AWREADY & S_WREADY)) @(posedge clk);
            #1 S_AWVALID = 0; S_WVALID = 0;
            // 算子的 AW 握手与 B 分两拍,所以这里等 B 再走 ——
            //   「AWREADY&WREADY 时握手已成立」不等于写已完成。
            @(posedge clk); while (!S_BVALID) @(posedge clk);
            @(posedge clk);
        end
    endtask
    task cr; input [31:0] a; output [31:0] d;
        begin
            @(posedge clk); #1 S_ARADDR = a; S_ARVALID = 1;
            @(posedge clk); while (!S_ARREADY) @(posedge clk);
            #1 S_ARVALID = 0;
            // 同上:RVALID 在 AR 握手之后才来,这里等 RVALID 再取数,
            //   和真实 AXI master 的做法一致(也顺带验证了那一拍的错开确实生效)。
            @(posedge clk); while (!S_RVALID) @(posedge clk);
            d = S_RDATA;
        end
    endtask

    //=== 把 common_axi_lite_xbar_1ton 的隐含约定变成断言 ==================================
    // 约定:地址握手和响应握手不能同拍(ARREADY&RVALID / AWREADY&BVALID 不可同时高)。
    // 违反了互联的 r_busy/b_busy 锁存器会漏掉一次握手,换窗口后 CPU 永远等不到响应。
    // 本 tb 直接驱动算子的 AXI-Lite、没有那个互联,所以【只能靠这条断言】守住;
    // 同拍拉 ARREADY/RVALID 的寄存器前端在直连的 tb 里不出错,接上互联才卡死。
    integer n_axil_viol; initial n_axil_viol = 0;
    always @(posedge clk) if (rst_n) begin
        if (S_ARREADY && S_RVALID) begin
            if (n_axil_viol < 3)
                $display("##### AXI-LITE 约定违规: ARREADY 与 RVALID 同拍 @%0t #####", $time);
            n_axil_viol = n_axil_viol + 1;
        end
        if (S_AWREADY && S_BVALID) begin
            if (n_axil_viol < 3)
                $display("##### AXI-LITE 约定违规: AWREADY 与 BVALID 同拍 @%0t #####", $time);
            n_axil_viol = n_axil_viol + 1;
        end
    end

    // ---- golden ----
    integer gin[0:HIN*WIN*LANES-1], gwt[0:KK*LANES-1];
    integer gm[0:LANES-1], gb[0:LANES-1], gs[0:LANES-1];
    integer gold[0:HOUT*WOUT*LANES-1];
    function integer s8; input integer v; integer t;
        begin t = v & 8'hFF; if (t >= 128) t = t - 256; s8 = t; end endfunction
    function integer rq; input integer acc; input integer m; input integer b; input integer sh_;
        integer prod, rbv, x; begin prod = acc * m; rbv = (sh_ == 0) ? 0 : (1 <<< (sh_ - 1));
        x = ((prod + rbv) >>> sh_) + b; if (x > 127) rq = 127; else if (x < -128) rq = -128; else rq = x; end endfunction

    integer h, w, c, k, kx, ky, a, errs, i;
    reg [31:0]                   seed, rdv;
    reg [PARAM_BEATS*AXI_DW-1:0] prow;

    initial begin
        seed = 32'hBEEF;
        S_AWVALID = 0; S_WVALID = 0; S_BREADY = 1; S_ARVALID = 0; S_RREADY = 1; S_AWADDR = 0; S_WDATA = 0; S_ARADDR = 0;

        // PY=1 时内存里【只放真实行】,上下两行由算子自己补零;PY=0 时边界行在数据里
        for (h = 0; h < HIN_R; h = h + 1) for (w = 0; w < WIN; w = w + 1) for (c = 0; c < LANES; c = c + 1) begin
            a = s8($random(seed)); gin[(h*WIN+w)*LANES+c] = a;
            u_dram.wr_byte(IN_BASE + (h * WIN + w) * MEMW + c, a[7:0]);
        end
        for (k = 0; k < KK; k = k + 1) for (c = 0; c < LANES; c = c + 1) begin
            a = s8($random(seed)) >>> 3; gwt[k*LANES+c] = a;
            u_dram.wr_byte(WT_BASE + k * MEMW + c, a[7:0]);
        end
        prow = 0;
        for (c = 0; c < LANES; c = c + 1) begin
            gm[c] = 170 + (c % 20) * 3; gs[c] = 15 + (c % 3); gb[c] = (c % 7) - 3;
            prow[5*c +: 5] = gs[c]; prow[LANES*5+16*c +: BIAS_DW] = gb[c];
            prow[LANES*21+18*c +: MULT_DW] = gm[c];
        end
        for (i = 0; i < PARAM_BEATS * MEMW; i = i + 1) u_dram.wr_byte(PAR_BASE + i, prow[i*8 +: 8]);
        for (h = 0; h < HOUT; h = h + 1) for (w = 0; w < WOUT; w = w + 1) for (c = 0; c < LANES; c = c + 1) begin
            a = 0;
            for (ky = 0; ky < K; ky = ky + 1) for (kx = 0; kx < K; kx = kx + 1) begin
                i = w * S + kx - PX;          // 列坐标,越界补零(纵向边界在数据里)
                if (i >= 0 && i < WIN)
                    if (h * S + ky - PY >= 0 && h * S + ky - PY < HIN_R)
                        a = a + gin[((h*S+ky-PY)*WIN+i)*LANES+c] * gwt[(ky*K+kx)*LANES+c];
            end
            gold[(h*WOUT+w)*LANES+c] = rq(a, gm[c], gb[c], gs[c]);
        end

        repeat (8) @(posedge clk); rst_n = 1; repeat (4) @(posedge clk);

        // 配置顺序:CTRL.start 最后写 —— CSR 是序列不是集合
        cw(D_IN_BASE, IN_BASE); cw(D_OUT_BASE, OUT_BASE); cw(D_WT_BASE, WT_BASE); cw(D_PARAM_BASE, PAR_BASE);
        cw(D_WIN, WIN); cw(D_WOUT, WOUT); cw(D_HOUT, HOUT);
        // STRIDE_PAD 还带 Py(位 23:20),HIN = 真实输入高度。
        //   漏写 HIN 的后果:Hin=0 → 【每一行都被判成纵向 padding】→ 输出全零。
        //   契约加了字段,三个 tb 都要跟上,否则"失败"是 tb 的锅、不是 RTL 的。
        cw(D_STRIDE_PAD, (PY << 20) | (PX << 16) | (S << 8) | S);
        cw(D_ACT, 0); cw(D_IN_LINE_STRIDE, WIN * MEMW); cw(D_OUT_LINE_STRIDE, WOUT * MEMW);
        cw(D_HIN, HIN_R);                   // 真实输入高度(PY=0 时 = HIN,没有行被补零)
        cw(D_CTRL, 1);

        rdv = 0; i = 0;
        while (rdv[0] == 1'b0 && !(rdv[1] && !rdv[2]) && i < 200000) begin cr(D_STATUS, rdv); i = i + 1; end
        if (rdv[3]) $display("[tb] STATUS.berr = 1 (STATUS=%h)", rdv);
        // STATUS[1]=err:配置越界/未对齐时算子拒算(busy = 0),done 永远不来 —— 这里要能分辨"挂了"和"拒算"
        if (rdv[0] !== 1'b1) begin
            $display("##### DW ACC: done 未拉起(轮询 %0d 次,err=%0b)#####", i, rdv[1]);
            $finish;
        end
        repeat (30) @(posedge clk);

        errs = 0;
        for (h = 0; h < HOUT; h = h + 1) for (w = 0; w < WOUT; w = w + 1) for (c = 0; c < LANES; c = c + 1) begin
            a = u_dram.rd_byte(OUT_BASE + (h * WOUT + w) * MEMW + c); if (a >= 128) a = a - 256;
            if (a !== gold[(h*WOUT+w)*LANES+c]) begin
                if(errs<10) $display("[ERR] oy=%0d ox=%0d ch=%0d hw=%0d gold=%0d",
                                      h, w, c, a, gold[(h*WOUT+w)*LANES+c]);
                errs = errs + 1;
            end
        end
        $display("[tb_dwacc] LANES=%0d S=%0d WOUT=%0d HOUT=%0d poll=%0d errors=%0d/%0d",
                 LANES, S, WOUT, HOUT, i, errs, HOUT * WOUT * LANES);
        // 通过条件里必须带上 AXI-Lite 约定:逐位对了但同拍握手,一样是上板必挂
        if (errs == 0 && n_axil_viol == 0)
            $display("===== DEPTHWISE_ACC PASS (%0d/%0d byte-exact over AXI, axil_viol=0) =====",
                     HOUT * WOUT * LANES, HOUT * WOUT * LANES);
        else
            $display("##### DEPTHWISE_ACC FAIL (errors=%0d, axil_viol=%0d) #####", errs, n_axil_viol);
        $finish;
    end

    integer lit; initial lit = 0;
    always @(posedge clk) if (rst_n && lit < 40) begin
        if (S_AWVALID | S_AWREADY | S_BVALID) begin
            $display("[lite] @%0t awv=%b awr=%b wv=%b wr=%b bv=%b br=%b addr=%h data=%h",
                     $time, S_AWVALID, S_AWREADY, S_WVALID, S_WREADY, S_BVALID, S_BREADY, S_AWADDR, S_WDATA);
            lit <= lit + 1;
        end
    end
    integer arn; initial arn = 0;
    // 引擎拆成取数/计算两个 FSM 后,探针要分别看:卡住时得一眼看出是哪一侧停了
    reg [2:0] fstp, cstp;
    always @(posedge clk) if (rst_n) begin
        fstp <= dut.u_eng.fetch_state; cstp <= dut.u_eng.comp_state;
        if (dut.u_eng.fetch_state !== fstp || dut.u_eng.comp_state !== cstp)
            $display("[st] @%0t fetch %0d->%0d  comp %0d->%0d  (fp=%0d base=%0d)", $time,
                     fstp, dut.u_eng.fetch_state, cstp, dut.u_eng.comp_state, dut.u_eng.fetch_row, dut.u_eng.win_base_row);
        if (M_ARVALID & M_ARREADY & arn < 6) begin
            $display("[AR] @%0t addr=%h len=%0d", $time, M_ARADDR, M_ARLEN); arn<=arn+1; end
        if (dut.u_eng.rd_req_vld & dut.u_eng.rd_req_rdy & arn < 6)
            $display("[rdreq] @%0t pkt_len=%0d base=%h off=%h", $time,
                     dut.u_eng.req_len, dut.u_eng.req_base, dut.u_eng.req_off);
    end
    initial begin
        @(posedge rst_n); repeat (200) @(posedge clk);
        $display("[cfg] in=%h out=%h wt=%h par=%h Win=%0d Wout=%0d Hout=%0d Sy=%0d start_seen=%b st=%0d",
                 dut.in_base, dut.out_base, dut.wt_base, dut.param_base,
                 dut.Win, dut.Wout, dut.Hout, dut.Sy, dut.eng_start, dut.u_eng.comp_state);
    end

    initial begin #5000000;
        $display("##### TIMEOUT (done=%0b fst=%0d cst=%0d fp=%0d base=%0d oy=%0d) #####",
                 done_o, dut.u_eng.fetch_state, dut.u_eng.comp_state, dut.u_eng.fetch_row, dut.u_eng.win_base_row, dut.u_eng.oy);
        $finish; end

endmodule
