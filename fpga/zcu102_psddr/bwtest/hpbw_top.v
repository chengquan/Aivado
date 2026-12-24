// hpbw_top.v —— HP 口带宽实验的顶层(不进交付 bit):PS 的 HP0..HP3 各接一个纯读压测主机(hp_rd_master),
//   全部跑在 pl_clk0(构建脚本设成 300 MHz,和交付 LLM bit 里 HP0 的时钟相同),VIO 控制和读数。
//   四个口读的地址区间互不重叠:HP<i> 从 0x1000_0000 + i × 0x1000_0000 开始。
module hpbw_top ();
    wire clk;
    wire pl_resetn;

    // ---- VIO:控制(输出)和读数(输入)----
    wire        v_start;
    wire [3:0]  v_en;
    wire [4:0]  v_max_out;
    wire [7:0]  v_len;
    wire [4:0]  v_log2;
    wire [31:0] cyc  [0:3];
    wire [31:0] bts  [0:3];
    wire [7:0]  err  [0:3];
    wire [3:0]  dn;
    reg  [15:0] heartbeat = 16'd0;
    always @(posedge clk) heartbeat <= heartbeat + 16'd1;

    vio_bw u_vio (
        .clk        (clk),
        .probe_in0  (cyc[0]), .probe_in1 (cyc[1]), .probe_in2 (cyc[2]), .probe_in3 (cyc[3]),
        .probe_in4  (bts[0]), .probe_in5 (bts[1]), .probe_in6 (bts[2]), .probe_in7 (bts[3]),
        .probe_in8  ({err[3], err[2], err[1], err[0]}),
        .probe_in9  (dn),
        .probe_in10 (heartbeat),
        .probe_out0 (v_start),
        .probe_out1 (v_en),
        .probe_out2 (v_max_out),
        .probe_out3 (v_len),
        .probe_out4 (v_log2)
    );

    // ---- 四个口的 AXI 线 ----
    wire [5:0]  arid    [0:3];
    wire [48:0] araddr  [0:3];
    wire [7:0]  arlen   [0:3];
    wire [2:0]  arsize  [0:3];
    wire [1:0]  arburst [0:3];
    wire        arlock  [0:3];
    wire [3:0]  arcache [0:3];
    wire [2:0]  arprot  [0:3];
    wire [3:0]  arqos   [0:3];
    wire        arvalid [0:3];
    wire        arready [0:3];
    wire [1:0]  rresp   [0:3];
    wire        rlast   [0:3];
    wire        rvalid  [0:3];
    wire        rready  [0:3];

    genvar g;
    generate for (g = 0; g < 4; g = g + 1) begin : g_m
        hp_rd_master #(.BASE(49'h0_1000_0000 + g * 49'h0_1000_0000)) u_m (
            .clk(clk), .start(v_start), .en(v_en[g]), .max_out(v_max_out), .len(v_len), .log2_bursts(v_log2),
            .cycles(cyc[g]), .beats(bts[g]), .errs(err[g]), .done(dn[g]),
            .arid(arid[g]), .araddr(araddr[g]), .arlen(arlen[g]), .arsize(arsize[g]), .arburst(arburst[g]),
            .arlock(arlock[g]), .arcache(arcache[g]), .arprot(arprot[g]), .arqos(arqos[g]),
            .arvalid(arvalid[g]), .arready(arready[g]),
            .rresp(rresp[g]), .rlast(rlast[g]), .rvalid(rvalid[g]), .rready(rready[g])
        );
    end endgenerate

`define HP_PORT(N) \
     .saxihp``N``_fpd_aclk_0      (clk) \
    ,.S_AXI_HP``N``_FPD_0_awid    (6'd0) \
    ,.S_AXI_HP``N``_FPD_0_awaddr  (49'd0) \
    ,.S_AXI_HP``N``_FPD_0_awlen   (8'd0) \
    ,.S_AXI_HP``N``_FPD_0_awsize  (3'b100) \
    ,.S_AXI_HP``N``_FPD_0_awburst (2'b01) \
    ,.S_AXI_HP``N``_FPD_0_awlock  (1'b0) \
    ,.S_AXI_HP``N``_FPD_0_awcache (4'b0011) \
    ,.S_AXI_HP``N``_FPD_0_awprot  (3'b000) \
    ,.S_AXI_HP``N``_FPD_0_awqos   (4'b0000) \
    ,.S_AXI_HP``N``_FPD_0_awuser  (1'b0) \
    ,.S_AXI_HP``N``_FPD_0_awvalid (1'b0) \
    ,.S_AXI_HP``N``_FPD_0_awready () \
    ,.S_AXI_HP``N``_FPD_0_wdata   (128'd0) \
    ,.S_AXI_HP``N``_FPD_0_wstrb   (16'd0) \
    ,.S_AXI_HP``N``_FPD_0_wlast   (1'b0) \
    ,.S_AXI_HP``N``_FPD_0_wvalid  (1'b0) \
    ,.S_AXI_HP``N``_FPD_0_wready  () \
    ,.S_AXI_HP``N``_FPD_0_bid     () \
    ,.S_AXI_HP``N``_FPD_0_bresp   () \
    ,.S_AXI_HP``N``_FPD_0_bvalid  () \
    ,.S_AXI_HP``N``_FPD_0_bready  (1'b1) \
    ,.S_AXI_HP``N``_FPD_0_arid    (arid[N]) \
    ,.S_AXI_HP``N``_FPD_0_araddr  (araddr[N]) \
    ,.S_AXI_HP``N``_FPD_0_arlen   (arlen[N]) \
    ,.S_AXI_HP``N``_FPD_0_arsize  (arsize[N]) \
    ,.S_AXI_HP``N``_FPD_0_arburst (arburst[N]) \
    ,.S_AXI_HP``N``_FPD_0_arlock  (arlock[N]) \
    ,.S_AXI_HP``N``_FPD_0_arcache (arcache[N]) \
    ,.S_AXI_HP``N``_FPD_0_arprot  (arprot[N]) \
    ,.S_AXI_HP``N``_FPD_0_arqos   (arqos[N]) \
    ,.S_AXI_HP``N``_FPD_0_aruser  (1'b0) \
    ,.S_AXI_HP``N``_FPD_0_arvalid (arvalid[N]) \
    ,.S_AXI_HP``N``_FPD_0_arready (arready[N]) \
    ,.S_AXI_HP``N``_FPD_0_rid     () \
    ,.S_AXI_HP``N``_FPD_0_rdata   () \
    ,.S_AXI_HP``N``_FPD_0_rresp   (rresp[N]) \
    ,.S_AXI_HP``N``_FPD_0_rlast   (rlast[N]) \
    ,.S_AXI_HP``N``_FPD_0_rvalid  (rvalid[N]) \
    ,.S_AXI_HP``N``_FPD_0_rready  (rready[N])

    ps_sys_wrapper u_ps (
         .pl_clk0_0    (clk)
        ,.pl_resetn0_0 (pl_resetn)
        ,`HP_PORT(0)
        ,`HP_PORT(1)
        ,`HP_PORT(2)
        ,`HP_PORT(3)
    );
endmodule
