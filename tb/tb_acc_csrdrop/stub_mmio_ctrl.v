// Passive stub for acc_sram256_mmio_ctrl_8mem — the MVM/TRP path reads weights+features from DRAM
// via the DMA master, NOT via these on-chip mems, so a stub that returns 0 is sufficient to
// run the gemm / softmax / ln ... cosim benches (tb_acc_csrdrop, formal/cosim/tb_mvm_lean) without the on-chip SRAM.
module acc_sram256_mmio_ctrl_8mem #(parameter RD_LATENCY=1)
(
     input          clk_i
    ,input          rst_ni
    ,input          S_AXI_AWVALID
    ,output         S_AXI_AWREADY
    ,input  [31:0]  S_AXI_AWADDR
    ,input  [31:0]  S_AXI_WDATA
    ,input          S_AXI_WVALID
    ,output         S_AXI_WREADY
    ,input  [ 3:0]  S_AXI_WSTRB
    ,output [ 1:0]  S_AXI_BRESP
    ,output         S_AXI_BVALID
    ,input          S_AXI_BREADY
    ,input          S_AXI_ARVALID
    ,output         S_AXI_ARREADY
    ,input  [31:0]  S_AXI_ARADDR
    ,output [31:0]  S_AXI_RDATA
    ,output [ 1:0]  S_AXI_RRESP
    ,output         S_AXI_RVALID
    ,input          S_AXI_RREADY
    ,input          mem0_wen ,input [12:0] mem0_waddr ,input [255:0] mem0_wdata ,input mem0_ren ,input [12:0] mem0_raddr ,output [255:0] mem0_rdata
    ,input          mem1_wen ,input [12:0] mem1_waddr ,input [127:0] mem1_wdata ,input mem1_ren ,input [12:0] mem1_raddr ,output [127:0] mem1_rdata
    ,input          mem2_wen ,input [12:0] mem2_waddr ,input [127:0] mem2_wdata ,input mem2_ren ,input [12:0] mem2_raddr ,output [127:0] mem2_rdata
    ,input          mem3_wen ,input [12:0] mem3_waddr ,input [127:0] mem3_wdata ,input mem3_ren ,input [12:0] mem3_raddr ,output [127:0] mem3_rdata
    ,input          mem4_wen ,input [12:0] mem4_waddr ,input [127:0] mem4_wdata ,input mem4_ren ,input [12:0] mem4_raddr ,output [127:0] mem4_rdata
    ,input          mem5_wen ,input [12:0] mem5_waddr ,input [127:0] mem5_wdata ,input mem5_ren ,input [12:0] mem5_raddr ,output [127:0] mem5_rdata
    ,input          mem6_wen ,input [12:0] mem6_waddr ,input [127:0] mem6_wdata ,input mem6_ren ,input [12:0] mem6_raddr ,output [127:0] mem6_rdata
    ,input          mem7_wen ,input [12:0] mem7_waddr ,input [127:0] mem7_wdata ,input mem7_ren ,input [12:0] mem7_raddr ,output [127:0] mem7_rdata
);
    // AXI-Lite: always ready, single-cycle B/R response (drop writes, read 0).
    reg bvalid_q, rvalid_q;
    assign S_AXI_AWREADY = 1'b1;
    assign S_AXI_WREADY  = 1'b1;
    assign S_AXI_BRESP   = 2'b00;
    assign S_AXI_BVALID  = bvalid_q;
    assign S_AXI_ARREADY = 1'b1;
    assign S_AXI_RDATA   = 32'b0;
    assign S_AXI_RRESP   = 2'b00;
    assign S_AXI_RVALID  = rvalid_q;
    always @(posedge clk_i or negedge rst_ni)
    if(~rst_ni) begin bvalid_q<=0; rvalid_q<=0; end
    else begin
        if (S_AXI_AWVALID & S_AXI_WVALID) bvalid_q<=1'b1; else if (S_AXI_BREADY) bvalid_q<=1'b0;
        if (S_AXI_ARVALID)                rvalid_q<=1'b1; else if (S_AXI_RREADY) rvalid_q<=1'b0;
    end
    assign mem0_rdata = 256'b0;
    assign mem1_rdata = 128'b0;
    assign mem2_rdata = 128'b0;
    assign mem3_rdata = 128'b0;
    assign mem4_rdata = 128'b0;
    assign mem5_rdata = 128'b0;
    assign mem6_rdata = 128'b0;
    assign mem7_rdata = 128'b0;
endmodule
