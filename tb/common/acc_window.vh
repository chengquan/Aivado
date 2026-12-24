// acc_window.vh —— 加速器访存窗口的拍数(读通路宽度对比用;2026-12-09,tracker 第 27 条)。
//
// 在 tb_soc_<op>.v 里 `reg [63:0] cyc;` 之后 `include,在「driver reports DONE」那一处调 acc_window_report。
// 窗口 = 加速器 DRAM 侧口(u_soc.acc_dma_*,u_dma_wide 之后、DRAM_DW 位宽)上第一笔 AR / AW 成交 → 最后一笔 R / B 成交。
//   CPU 配寄存器、轮询 done、tb 的后门填数都不在这个窗口里,所以不同 DRAM_DW 之间的差只来自加速器的数据通路。
//   R / W 拍数是 DRAM_DW 位宽下的拍数(同一份数据,DRAM_DW 减半拍数加倍)。
// 只打印,不改判据。tb 的 DRAM 模型(axi4_ram_wide)没有访存延迟,比的是「位宽够不够」,不是板上的延迟。
reg [63:0] accw_first = 64'd0, accw_last = 64'd0;
reg        accw_seen  = 1'b0;
reg [31:0] accw_rbeats = 32'd0, accw_wbeats = 32'd0;
always @(posedge clk) if (!rst) begin
    if ((u_dut.u_soc.acc_dma_arvalid_w && u_dut.u_soc.acc_dma_arready_w) ||
        (u_dut.u_soc.acc_dma_awvalid_w && u_dut.u_soc.acc_dma_awready_w)) begin
        if (!accw_seen) begin accw_first <= cyc; accw_seen <= 1'b1; end
    end
    if ((u_dut.u_soc.acc_dma_rvalid_w && u_dut.u_soc.acc_dma_rready_w) ||
        (u_dut.u_soc.acc_dma_bvalid_w && u_dut.u_soc.acc_dma_bready_w))
        accw_last <= cyc;
    if (u_dut.u_soc.acc_dma_rvalid_w && u_dut.u_soc.acc_dma_rready_w) accw_rbeats <= accw_rbeats + 1;
    if (u_dut.u_soc.acc_dma_wvalid_w && u_dut.u_soc.acc_dma_wready_w) accw_wbeats <= accw_wbeats + 1;
end
task acc_window_report;
    $display("[acc-window] first=%0d last=%0d span=%0d rbeats=%0d wbeats=%0d",
             accw_first, accw_last, accw_last - accw_first, accw_rbeats, accw_wbeats);
endtask
