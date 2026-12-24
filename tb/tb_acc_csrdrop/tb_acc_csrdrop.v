// Minimal accelerator-level TB: reproduce the "Matrix CSR write dropped after a TRP op" bug.
// No biriscv/SoC — drive aivado_acc_flat's CSR AXI-Lite slave directly, run TRP / F2W ops back to back
// and check that every op completes (failure mode guarded: an F2W after a TRP hangs).
// gemm has its own window (3) and a generated register file (docs/csr/gemm_csr.md); there is no
// matrix_reg / SIM_CSRDROP probe, so this TB only checks completion.
`timescale 1ns/1ps
`include "TOP_defines.vh"

module tb_acc_csrdrop;
    localparam integer DMA_DW = 128;

    reg clk = 0, rst = 1;
    always #5 clk = ~clk;

    // ---- CSR AXI-Lite ----
    reg         csr_awvalid=0; reg [31:0] csr_awaddr=0;
    reg         csr_wvalid=0;  reg [31:0] csr_wdata=0; reg [3:0] csr_wstrb=4'hF;
    reg         csr_bready=1;
    reg         csr_arvalid=0; reg [31:0] csr_araddr=0;
    reg         csr_rready=1;
    wire        csr_awready, csr_wready, csr_bvalid, csr_arready, csr_rvalid;
    wire [1:0]  csr_bresp, csr_rresp;
    wire [31:0] csr_rdata;

    // ---- DMA master <-> behavioral RAM ----
    wire [3:0]        dma_awid;  wire [31:0] dma_awaddr; wire [7:0] dma_awlen; wire [1:0] dma_awburst;
    wire              dma_awvalid, dma_awready;
    wire [DMA_DW-1:0] dma_wdata; wire [DMA_DW/8-1:0] dma_wstrb; wire dma_wlast, dma_wvalid, dma_wready;
    wire [3:0]        dma_bid;   wire [1:0] dma_bresp; wire dma_bvalid, dma_bready;
    wire [3:0]        dma_arid;  wire [31:0] dma_araddr; wire [7:0] dma_arlen; wire [1:0] dma_arburst;
    wire              dma_arvalid, dma_arready;
    wire [3:0]        dma_rid;   wire [DMA_DW-1:0] dma_rdata; wire [1:0] dma_rresp; wire dma_rlast, dma_rvalid;
    wire              dma_rready;

    aivado_acc_flat #(.M_AXI_ID_WIDTH(4), .M_AXI_DATA_WIDTH(128), .DMA_DW(DMA_DW)) dut (
        .clk_i(clk), .rst_i(rst),
        .csr_awvalid_i(csr_awvalid), .csr_awaddr_i(csr_awaddr),
        .csr_wvalid_i(csr_wvalid), .csr_wdata_i(csr_wdata), .csr_wstrb_i(csr_wstrb),
        .csr_bready_i(csr_bready),
        .csr_arvalid_i(csr_arvalid), .csr_araddr_i(csr_araddr), .csr_rready_i(csr_rready),
        .csr_awready_o(csr_awready), .csr_wready_o(csr_wready), .csr_bvalid_o(csr_bvalid),
        .csr_bresp_o(csr_bresp), .csr_arready_o(csr_arready), .csr_rvalid_o(csr_rvalid),
        .csr_rdata_o(csr_rdata), .csr_rresp_o(csr_rresp),
        // MMIO face tied off
        .mem_awvalid_i(1'b0), .mem_awaddr_i(32'b0), .mem_wvalid_i(1'b0), .mem_wdata_i(32'b0),
        .mem_wstrb_i(4'b0), .mem_bready_i(1'b1), .mem_arvalid_i(1'b0), .mem_araddr_i(32'b0),
        .mem_rready_i(1'b1),
        .mem_awready_o(), .mem_wready_o(), .mem_bvalid_o(), .mem_bresp_o(),
        .mem_arready_o(), .mem_rvalid_o(), .mem_rdata_o(), .mem_rresp_o(),
        // DMA master
        .dma_awid_o(dma_awid), .dma_awaddr_o(dma_awaddr), .dma_awlen_o(dma_awlen), .dma_awburst_o(dma_awburst),
        .dma_awvalid_o(dma_awvalid), .dma_awready_i(dma_awready),
        .dma_wdata_o(dma_wdata), .dma_wstrb_o(dma_wstrb), .dma_wlast_o(dma_wlast),
        .dma_wvalid_o(dma_wvalid), .dma_wready_i(dma_wready),
        .dma_bid_i(dma_bid), .dma_bresp_i(dma_bresp), .dma_bvalid_i(dma_bvalid), .dma_bready_o(dma_bready),
        .dma_arid_o(dma_arid), .dma_araddr_o(dma_araddr), .dma_arlen_o(dma_arlen), .dma_arburst_o(dma_arburst),
        .dma_arvalid_o(dma_arvalid), .dma_arready_i(dma_arready),
        .dma_rid_i(dma_rid), .dma_rdata_i(dma_rdata), .dma_rresp_i(dma_rresp), .dma_rlast_i(dma_rlast),
        .dma_rvalid_i(dma_rvalid), .dma_rready_o(dma_rready),
        .intr_o()
    );

    axi4_ram_wide #(.DATA_WIDTH(DMA_DW), .MEM_BASE(32'h80000000), .MEM_SIZE(32'h04800000)) u_ram (
        .clk_i(clk), .rst_i(rst),
        .awvalid_i(dma_awvalid), .awaddr_i(dma_awaddr), .awid_i(dma_awid), .awlen_i(dma_awlen), .awburst_i(dma_awburst),
        .wvalid_i(dma_wvalid), .wdata_i(dma_wdata), .wstrb_i(dma_wstrb), .wlast_i(dma_wlast), .bready_i(dma_bready),
        .arvalid_i(dma_arvalid), .araddr_i(dma_araddr), .arid_i(dma_arid), .arlen_i(dma_arlen), .arburst_i(dma_arburst),
        .rready_i(dma_rready),
        .awready_o(dma_awready), .wready_o(dma_wready), .bvalid_o(dma_bvalid), .bresp_o(dma_bresp), .bid_o(dma_bid),
        .arready_o(dma_arready), .rvalid_o(dma_rvalid), .rdata_o(dma_rdata), .rresp_o(dma_rresp), .rid_o(dma_rid),
        .rlast_o(dma_rlast)
    );

    // ---- DMA write-channel monitor (does the F2W-after-TRP write reach DRAM + get a B response?) ----
    reg [31:0] _mc=0; integer _wbeat=0;
    always @(posedge clk) begin
        _mc <= _mc+1;
        if (dma_arvalid & dma_arready) $display("[DMA-AR @%0d] addr=0x%08x len=%0d id=%0d", _mc, dma_araddr, dma_arlen, dma_arid);
        if (dma_rvalid  & dma_rready & dma_rlast) $display("[DMA-Rlast @%0d] id=%0d", _mc, dma_rid);
        if (dma_awvalid & dma_awready) $display("[DMA-AW @%0d] addr=0x%08x len=%0d id=%0d", _mc, dma_awaddr, dma_awlen, dma_awid);
        if (dma_wvalid  & dma_wready) begin _wbeat=_wbeat+1; if (dma_wlast) $display("[DMA-Wlast @%0d] (total W beats so far=%0d)", _mc, _wbeat); end
        if (dma_bvalid  & dma_bready ) $display("[DMA-B  @%0d] id=%0d resp=%0d", _mc, dma_bid, dma_bresp);
    end

    // ---- CSR: gemm window = addr[21:18] == 3; register offsets from the generated gemm_csr ----
    localparam [31:0] GEMM = 32'd3 << 18;
    localparam [31:0] G_CTRL = 32'h00, G_STATUS = 32'h04, G_FMT = 32'h10,
                      G_WT_BASE = 32'h40, G_IN_BASE = 32'h44, G_IN_SURFACE_STRIDE = 32'h48, G_IN_LINE_STRIDE = 32'h4C,
                      G_OUT_BASE = 32'h50, G_OUT_SURFACE_STRIDE = 32'h54, G_OUT_LINE_STRIDE = 32'h58,
                      G_WT_HEAD_STRIDE = 32'h5C, G_WT_LINE_STRIDE = 32'h60, G_BIAS_BASE = 32'h64,
                      G_CH = 32'h80, G_WEIGHT_WIN = 32'h84, G_FEATURE_WIN = 32'h88, G_HEADS = 32'h8C,
                      G_SCALE = 32'hC0, G_POST = 32'hC4;
    localparam [31:0] FMT_FP16 = 32'h222;   // act / wt / out = FP16 (format code 2)

    task csr_wr; input [31:0] off; input [31:0] data; begin
        @(posedge clk);
        csr_awaddr <= GEMM | off; csr_wdata <= data; csr_awvalid <= 1; csr_wvalid <= 1;
        // wait for AW+W accept
        while (!(csr_awready && csr_wready)) @(posedge clk);
        @(posedge clk); csr_awvalid <= 0; csr_wvalid <= 0;
        // wait B
        while (!csr_bvalid) @(posedge clk);
        @(posedge clk);
    end endtask

    task csr_rd; input [31:0] off; output [31:0] data; begin
        @(posedge clk);
        csr_araddr <= GEMM | off; csr_arvalid <= 1;
        while (!csr_arready) @(posedge clk);
        @(posedge clk); csr_arvalid <= 0;
        while (!csr_rvalid) @(posedge clk);
        data = csr_rdata;
        @(posedge clk);
    end endtask

    integer to, done, nfail; reg [31:0] rb;   // nfail = ops that did not complete

    // config one gemm op. subfunc 1 = TRP, 0 = F2W. weights at wt_base.
    task cfg_op; input [31:0] wt_base; input [3:0] subfunc; begin
        csr_wr(G_FMT,      FMT_FP16);
        csr_wr(G_WT_BASE,  wt_base);        // weight base
        csr_wr(G_IN_BASE,  32'h80100000);   // dat_in base
        csr_wr(G_IN_SURFACE_STRIDE, 32'h00000100);
        csr_wr(G_IN_LINE_STRIDE,    32'h00000020);
        csr_wr(G_OUT_BASE, 32'h80500000);   // dat_out base
        csr_wr(G_OUT_SURFACE_STRIDE, 32'h00000100);
        csr_wr(G_OUT_LINE_STRIDE,    32'h00000020);
        csr_wr(G_WT_HEAD_STRIDE, 32'h00000200);
        csr_wr(G_WT_LINE_STRIDE, 32'h00000020);
        csr_wr(G_CH,          32'd8);       // CHin
        csr_wr(G_WEIGHT_WIN,  32'd16);      // token / weight_win
        csr_wr(G_FEATURE_WIN, 32'd16);      // feature_win
        csr_wr(G_SCALE, 32'h00030000);      // fp20 scale (approx)
        csr_wr(G_HEADS, 32'h00000001);      // weight_head = 1, head_ratio_minus1 = 0
        csr_wr(G_POST,  32'd0);
        csr_wr(G_BIAS_BASE, 32'd0);
        csr_wr(G_CTRL, {24'b0, subfunc, 4'b0001});   // start | subfunc << 4
    end endtask

    // poll STATUS.done; a refused start (err, not busy) ends the wait too
    task wait_done; begin
        to = 0; done = 0; rb = 0;
        while (!done && to < 4000 && !(rb[1] && !rb[2])) begin csr_rd(G_STATUS, rb); done = rb[0]; to = to + 1; end
    end endtask

    initial begin
        $dumpfile("tb_acc_csrdrop.vcd");
        // (dump only on demand: keep it light)
        repeat (20) @(posedge clk); rst = 0; repeat (10) @(posedge clk);

        // ---- control: does a bare F2W complete on its own? ----
        $display("\n======== [0] baseline F2W (subfunc F2W), no preceding TRP ========");
        nfail = 0;
        cfg_op(32'h80300000, 4'd0);
        wait_done; if (!done) nfail = nfail + 1;
        $display(">>> baseline F2W done=%0d (STATUS=0x%08x, polls=%0d)%s", done, rb, to, done?"":"  <<< F2W HANGS EVEN WITHOUT TRP");

        $display("\n======== [1] run a TRP op (subfunc TRP) ========");
        cfg_op(32'h80300000, 4'd1);
        wait_done; if (!done) nfail = nfail + 1;
        $display(">>> TRP done=%0d (STATUS=0x%08x, polls=%0d)", done, rb, to);

        // ---- THE decisive test: does an F2W AFTER a TRP fire its MAC / complete? ----
        $display("\n======== [2] F2W (subfunc F2W) AFTER the TRP -- memory says this HANGS (caccOutVld=0) ========");
        cfg_op(32'h80300000, 4'd0);
        wait_done; if (!done) nfail = nfail + 1;
        if (done) $display(">>> F2W-after-TRP COMPLETED (STATUS=0x%08x, polls=%0d) -- bug NOT reproduced in acc-only sim", rb, to);
        else      $display(">>> !!! F2W-after-TRP HUNG (polls=%0d) -- BUG REPRODUCED IN SIM !!!", to);

        // ---- multi-head robustness: DeiT is TRP->F2W repeated; verify NO orphan accumulation / wedge ----
        begin : multihead
          integer h; integer okc;
          okc = 0;
          for (h=0; h<6; h=h+1) begin
            cfg_op(32'h80300000, 4'd1);   // TRP (QK)
            wait_done;
            if(!done) begin nfail = nfail + 1; $display(">>> head %0d: TRP HUNG", h); end
            cfg_op(32'h80300000, 4'd0);   // F2W (AV)
            wait_done;
            if(done) begin okc=okc+1; $display(">>> head %0d: TRP+F2W ok (F2W %0d polls)", h, to); end
            else     begin nfail = nfail + 1; $display(">>> head %0d: !!! F2W WEDGED after %0d heads ok !!!", h, okc); end
          end
          $display(">>> MULTIHEAD RESULT: %0d/6 TRP+F2W pairs completed", okc);
        end

        $display("CSRDROP: %0s (%0d of 15 ops did not complete)", nfail == 0 ? "PASS" : "FAIL", nfail);
        $display("\n======== DONE ========");
        $finish;
    end

    initial begin #50000000; $display("[TB TIMEOUT]"); $finish; end
endmodule
