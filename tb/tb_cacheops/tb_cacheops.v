`timescale 1ns/1ps
//-----------------------------------------------------------------
// tb_cacheops —— 只有 CPU 的小台:biriscv 的 D-cache 维护命令(CSR 0x3a0 / 0x3a1 / 0x3a2)到底作用在哪一行。
//
//   DUT:riscv_top,参数和交付 SoC(src/soc/biriscv_soc.v)一样 —— SUPER + MMU + 额外译码级 + 双发射。
//   周边全是行为模型:
//     0x8000_0000..  DRAM(16 MB,地址只取 [23:2];0x85xx_xxxx 是同一块内存的不可缓存别名,固件拿它看 DRAM 里的真值)
//     0x8400_0000    写这里 = 结束仿真(sdk/baremetal/bm.h 的 sim_exit)
//     0x9200_0004/8  UART 发送 / 状态(状态恒为「发送空」)
//     0x9604_0000..  假卷积窗口(ACC_WIN_CONVI8):写 CTRL 起跑,DONE_LAT 拍后 STATUS.done = 1,
//                    同时「加速器」往 DRAM 0x8020_0040 写 0x22222222(绕过 CPU 缓存);0x14..0x20 读出 11 / 22 / 33 / 44
//   读写延迟随机(+SEED / +LAT / +MLAT),写通道默认等 AW 握手之后才收 W(AXI 允许从机这样等);
//   +WFIRST 时从机也可能先收 W、后收 AW(AXI 同样允许;交付 SoC 里没有这样的从机,见 RTL 可疑之处清单 C3),
//   结束时打出「W 先于 AW 被收下」的次数。
//   +TRACE 打出 LSU 发出的维护命令、D-cache 收到的每一笔请求和应答、INVALIDATE 那一拍命中的是不是脏行。
//
// 为什么有这个台:VGG-16 测时固件里,刚写进全局变量的计数在 `csrw 0x3a2, zero` 之后没了。
//   在这个台上看到:LSU 发出的作废地址是 0,到 dcache_core 变成了上一条 store 的地址 —— biriscv_mmu.v 给
//   非读写请求送的是「上一次 load/store 的地址」。修法和仿真对照见 docs/性能优化与问题定位-台账.md §2。
//-----------------------------------------------------------------
module tb_cacheops;
reg clk = 0, rst = 1;
always #5 clk = ~clk;

integer seed, lat_dram, lat_mmio, done_lat, trace, wfirst;
integer n_wfirst = 0, n_wfirst_burst = 0;   // D 口上「W 先于 AW 被收下」的拍数(AW 在等、W 握手)/ 其中突发(写回一行)的
initial begin
    if (!$value$plusargs("LAT=%d", lat_dram))  lat_dram = 30;    // DRAM 读 / 写响应的延迟中值(拍)
    if (!$value$plusargs("MLAT=%d", lat_mmio)) lat_mmio = 4;     // MMIO 的延迟上限
    if (!$value$plusargs("DONE=%d", done_lat)) done_lat = 300;   // 假加速器多少拍之后 done
    if ($value$plusargs("SEED=%d", seed)) seed = $urandom(seed);                // 给随机延迟换种子
    trace = $test$plusargs("TRACE");
    wfirst = $test$plusargs("WFIRST");                                         // 从机可以先收 W
end

reg [31:0] mem [0:(1<<22)-1];
initial begin : load
    integer i; reg [1023:0] f;
    for (i = 0; i < (1<<22); i = i + 1) mem[i] = 32'h0;
    if (!$value$plusargs("IMAGE=%s", f)) begin $display("[tb] 缺 +IMAGE=<hex>"); $finish; end
    $readmemh(f, mem);
end

//---------------- CPU ----------------
wire        i_arvalid, i_rready, d_awvalid, d_wvalid, d_bready, d_arvalid, d_rready, d_wlast;
wire [31:0] i_araddr, d_awaddr, d_wdata, d_araddr;
wire [3:0]  i_arid, d_awid, d_arid, d_wstrb;
wire [7:0]  i_arlen, d_awlen, d_arlen;
reg         i_arready, i_rvalid, i_rlast; reg [31:0] i_rdata; reg [3:0] i_rid;
reg         d_awready, d_wready, d_bvalid, d_arready, d_rvalid, d_rlast;
reg  [31:0] d_rdata; reg [3:0] d_rid, d_bid;

riscv_top #(.SUPPORT_SUPER(1), .SUPPORT_MMU(1), .EXTRA_DECODE_STAGE(1),
            .ICACHE_AXI_ID(4'd8), .DCACHE_AXI_ID(4'd4)) u_cpu (
     .clk_i(clk), .rst_i(rst)
    ,.axi_i_awready_i(1'b0), .axi_i_wready_i(1'b0), .axi_i_bvalid_i(1'b0), .axi_i_bresp_i(2'b0), .axi_i_bid_i(4'b0)
    ,.axi_i_arready_i(i_arready), .axi_i_rvalid_i(i_rvalid), .axi_i_rdata_i(i_rdata), .axi_i_rresp_i(2'b0)
    ,.axi_i_rid_i(i_rid), .axi_i_rlast_i(i_rlast)
    ,.axi_d_awready_i(d_awready), .axi_d_wready_i(d_wready), .axi_d_bvalid_i(d_bvalid), .axi_d_bresp_i(2'b0)
    ,.axi_d_bid_i(d_bid), .axi_d_arready_i(d_arready), .axi_d_rvalid_i(d_rvalid), .axi_d_rdata_i(d_rdata)
    ,.axi_d_rresp_i(2'b0), .axi_d_rid_i(d_rid), .axi_d_rlast_i(d_rlast)
    ,.intr_i(1'b0), .reset_vector_i(32'h80000000)
    ,.axi_i_awvalid_o(), .axi_i_awaddr_o(), .axi_i_awid_o(), .axi_i_awlen_o(), .axi_i_awburst_o()
    ,.axi_i_wvalid_o(), .axi_i_wdata_o(), .axi_i_wstrb_o(), .axi_i_wlast_o(), .axi_i_bready_o()
    ,.axi_i_arvalid_o(i_arvalid), .axi_i_araddr_o(i_araddr), .axi_i_arid_o(i_arid), .axi_i_arlen_o(i_arlen)
    ,.axi_i_arburst_o(), .axi_i_rready_o(i_rready)
    ,.axi_d_awvalid_o(d_awvalid), .axi_d_awaddr_o(d_awaddr), .axi_d_awid_o(d_awid), .axi_d_awlen_o(d_awlen)
    ,.axi_d_awburst_o(), .axi_d_wvalid_o(d_wvalid), .axi_d_wdata_o(d_wdata), .axi_d_wstrb_o(d_wstrb)
    ,.axi_d_wlast_o(d_wlast), .axi_d_bready_o(d_bready), .axi_d_arvalid_o(d_arvalid), .axi_d_araddr_o(d_araddr)
    ,.axi_d_arid_o(d_arid), .axi_d_arlen_o(d_arlen), .axi_d_arburst_o(), .axi_d_rready_o(d_rready)
    ,.dbg_halt_i(1'b0), .dbg_pc_o(), .dbg_fetch_ready_o(), .dbg_reg_idx_i(5'd0), .dbg_reg_rdata_o()
    ,.dbg_reg_we_i(1'b0), .dbg_reg_wdata_i(32'd0), .dbg_step_i(1'b0), .dbg_issued_o()
    ,.dbg_ebreakm_i(1'b0), .dbg_ebreak_o(), .dbg_ebreak_pc_o(), .dbg_redirect_i(1'b0), .dbg_redirect_pc_i(32'd0)
);

//---------------- 假外设 ----------------
integer acc_busy; reg acc_started;
function [31:0] dev_rd(input [31:0] a);
    begin
        dev_rd = 32'h0;
        if (a[31:28] == 4'h8)       dev_rd = mem[a[23:2]];
        else if (a == 32'h92000008) dev_rd = 32'h4;                                  // UART 状态:发送空
        else if (a == 32'h96040004) dev_rd = {31'b0, acc_started && acc_busy == 0};  // STATUS.done
        else if (a == 32'h96040014) dev_rd = acc_started ? 32'd11 : 32'd0;           // 四个活动计数器
        else if (a == 32'h96040018) dev_rd = acc_started ? 32'd22 : 32'd0;
        else if (a == 32'h9604001c) dev_rd = acc_started ? 32'd33 : 32'd0;
        else if (a == 32'h96040020) dev_rd = acc_started ? 32'd44 : 32'd0;
    end
endfunction
task dev_wr(input [31:0] a, input [31:0] d, input [3:0] s);
    begin
        if (a[31:28] == 4'h8 && a < 32'h84000000) begin
            if (s[0]) mem[a[23:2]][7:0]   = d[7:0];
            if (s[1]) mem[a[23:2]][15:8]  = d[15:8];
            if (s[2]) mem[a[23:2]][23:16] = d[23:16];
            if (s[3]) mem[a[23:2]][31:24] = d[31:24];
        end
        else if (a == 32'h84000000) begin
            $display("\n[tb] sim_exit code=%0d (W 先于 AW 被收下 %0d 次,其中突发 %0d 次)", d[15:0], n_wfirst, n_wfirst_burst); $finish;
        end
        else if (a == 32'h92000004) $write("%c", d[7:0]);
        else if (a == 32'h96040000 && d[0]) begin                                  // 起跑:「加速器」绕过缓存写 DRAM
            acc_started = 1; acc_busy = done_lat;
            mem[(32'h80200040 >> 2) & 32'h3fffff] = 32'h22222222;
        end
    end
endtask
always @(posedge clk) if (acc_busy > 0) acc_busy <= acc_busy - 1;

function integer rlat(input [31:0] a);
    rlat = (a[31:28] == 4'h8) ? (lat_dram/2 + ($urandom % (lat_dram+1))) : (1 + ($urandom % (lat_mmio+1)));
endfunction

//---------------- I 口(只读) ----------------
reg [31:0] i_addr; reg [7:0] i_left; integer i_wait; reg i_busy;
always @(posedge clk) begin
    if (rst) begin i_arready <= 0; i_rvalid <= 0; i_rlast <= 0; i_busy <= 0; end
    else begin
        i_arready <= 0;
        if (!i_busy && i_arvalid && !i_arready) begin
            i_arready <= 1; i_busy <= 1; i_addr <= i_araddr; i_left <= i_arlen; i_rid <= i_arid; i_wait <= rlat(i_araddr);
        end
        else if (i_busy) begin
            if (i_rvalid && i_rready) begin
                if (i_rlast) begin i_busy <= 0; i_rvalid <= 0; end
                else begin i_addr <= i_addr + 4; i_left <= i_left - 1;
                           i_rdata <= mem[(i_addr + 4) >> 2 & 22'h3fffff]; i_rlast <= (i_left == 1); end
            end
            else if (!i_rvalid) begin
                if (i_wait > 0) i_wait <= i_wait - 1;
                else begin i_rvalid <= 1; i_rdata <= mem[i_addr[23:2]]; i_rlast <= (i_left == 0); end
            end
        end
    end
end

//---------------- D 口:读 ----------------
reg [31:0] dr_addr; reg [7:0] dr_left; integer dr_wait; reg dr_busy;
always @(posedge clk) begin
    if (rst) begin d_arready <= 0; d_rvalid <= 0; d_rlast <= 0; dr_busy <= 0; end
    else begin
        d_arready <= 0;
        if (!dr_busy && d_arvalid && !d_arready) begin
            d_arready <= 1; dr_busy <= 1; dr_addr <= d_araddr; dr_left <= d_arlen; d_rid <= d_arid; dr_wait <= rlat(d_araddr);
            if (trace) $display("%0t AXI-AR  %08x len=%0d", $time, d_araddr, d_arlen);
        end
        else if (dr_busy) begin
            if (d_rvalid && d_rready) begin
                if (d_rlast) begin dr_busy <= 0; d_rvalid <= 0; end
                else begin dr_addr <= dr_addr + 4; dr_left <= dr_left - 1;
                           d_rdata <= dev_rd(dr_addr + 4); d_rlast <= (dr_left == 1); end
            end
            else if (!d_rvalid) begin
                if (dr_wait > 0) dr_wait <= dr_wait - 1;
                else begin d_rvalid <= 1; d_rdata <= dev_rd(dr_addr); d_rlast <= (dr_left == 0); end
            end
        end
    end
end

//---------------- D 口:写(默认 AW 握手之后才收 W;+WFIRST 时 W 可以先收) ----------------
reg aw_have, w_done; reg [31:0] aw_addr; reg [3:0] aw_id; reg [7:0] aw_len;
reg [31:0] wbuf [0:15]; reg [3:0] sbuf [0:15]; integer wcnt, b_wait;
always @(posedge clk) begin : wr
    integer k;
    if (rst) begin d_awready <= 0; d_wready <= 0; d_bvalid <= 0; aw_have <= 0; w_done <= 0; wcnt = 0; b_wait <= -1; end
    else begin
        d_awready <= !aw_have && d_awvalid && !d_awready && (wfirst ? ($urandom % 4 == 0) : ($urandom % 3 != 0));
        if (d_awvalid && d_awready) begin
            aw_have <= 1; aw_addr <= d_awaddr; aw_id <= d_awid; aw_len <= d_awlen; d_awready <= 0;
        end
        d_wready <= (aw_have || wfirst) && !w_done && ($urandom % 4 != 0);
        if (d_awvalid && !d_awready && d_wvalid && d_wready) begin
            n_wfirst <= n_wfirst + 1; if (d_awlen != 0) n_wfirst_burst <= n_wfirst_burst + 1;
        end
        if (d_wvalid && d_wready) begin
            wbuf[wcnt] = d_wdata; sbuf[wcnt] = d_wstrb; wcnt = wcnt + 1;
            if (d_wlast) begin w_done <= 1; d_wready <= 0; end
        end
        if (aw_have && w_done && !d_bvalid && b_wait < 0) b_wait <= rlat(aw_addr);
        else if (aw_have && w_done && !d_bvalid && b_wait == 0) begin
            for (k = 0; k < wcnt; k = k + 1) dev_wr(aw_addr + 4*k, wbuf[k], sbuf[k]);
            if (trace && aw_addr[31:28] == 4'h8) begin
                $write("%0t AXI-AW  %08x len=%0d data:", $time, aw_addr, aw_len);
                for (k = 0; k < wcnt; k = k + 1) $write(" %08x", wbuf[k]);
                $write("\n");
            end
            d_bvalid <= 1; d_bid <= aw_id;
        end
        else if (b_wait > 0) b_wait <= b_wait - 1;
        if (d_bvalid && d_bready) begin d_bvalid <= 0; aw_have <= 0; w_done <= 0; wcnt = 0; b_wait <= -1; end
    end
end

//---------------- +TRACE ----------------
`define LSU u_cpu.u_core.u_lsu
`define DCC u_cpu.u_dcache.u_core
`define UNC u_cpu.u_dcache.u_uncached
always @(posedge clk) if (trace && !rst) begin
    // LSU 发出的维护命令:地址是 rs1
    if (`LSU.opcode_valid_i && (`LSU.dcache_invalidate_w || `LSU.dcache_writeback_w || `LSU.dcache_flush_w))
        $display("%0t LSU  %s pc=%08x rs1=%08x", $time,
            `LSU.dcache_flush_w ? "FLUSH" : `LSU.dcache_invalidate_w ? "INVAL" : "WB", `LSU.opcode_pc_i, `LSU.opcode_ra_operand_i);
    // D-cache 收到的请求(地址是 dcache_core 看到的)和应答
    if (`DCC.mem_accept_o && (`DCC.mem_rd_i || |`DCC.mem_wr_i || `DCC.mem_flush_i || `DCC.mem_invalidate_i || `DCC.mem_writeback_i))
        $display("%0t DC   %s addr=%08x wdata=%08x", $time,
            `DCC.mem_flush_i ? "FLUSH" : `DCC.mem_invalidate_i ? "INVAL" : `DCC.mem_writeback_i ? "WB" : |`DCC.mem_wr_i ? "ST" : "LD",
            `DCC.mem_addr_i, `DCC.mem_data_wr_i);
    if (`DCC.mem_ack_o) $display("%0t DC   ack rdata=%08x", $time, `DCC.mem_data_rd_o);
    // INVALIDATE 那一拍:命中的那一路脏不脏(脏 = 这一行的写没写回就丢了)
    if (`DCC.state_q == 4'd9)
        $display("%0t DC   INVALIDATE line=%02x way0 hit=%b dirty=%b | way1 hit=%b dirty=%b  -> dirty line dropped: %b",
            $time, `DCC.tag_addr_m_r, `DCC.tag0_hit_m_w, `DCC.tag0_dirty_m_w, `DCC.tag1_hit_m_w, `DCC.tag1_dirty_m_w,
            (`DCC.tag0_hit_m_w & `DCC.tag0_dirty_m_w) | (`DCC.tag1_hit_m_w & `DCC.tag1_dirty_m_w));
    if (`UNC.mem_accept_o && (`UNC.mem_rd_i || |`UNC.mem_wr_i))
        $display("%0t UNC  %s addr=%08x", $time, |`UNC.mem_wr_i ? "ST" : "LD", `UNC.mem_addr_i);
end

integer maxc;
initial begin
    if (!$value$plusargs("MAX=%d", maxc)) maxc = 3000000;
    acc_started = 0; acc_busy = 0;
    repeat (10) @(posedge clk);
    rst = 0;
    repeat (maxc) @(posedge clk);
    $display("\n[tb] TIMEOUT (W 先于 AW 被收下 %0d 次,其中突发 %0d 次)", n_wfirst, n_wfirst_burst); $finish;
end
endmodule
