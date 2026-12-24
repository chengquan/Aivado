`timescale 1ns/1ps
//=================================================================
// lean_cpu_traffic —— 一个很小的 AXI4 主口,扮演「CPU 那一侧」:在 DRAM 的一块草稿区里随机地写一小笔、过一会儿读回来比。
//   tb_mvm_lean.v 夹上 SoC 的宽位仲裁器(编译宏 LEAN_SOC_FABRIC)时接在仲裁器的 inport0 上,和加速器抢同一条 DRAM 总线,
//   看的是:仲裁器在加速器有多笔读在途的时候,把读数据 / 写响应还给了对的那一方没有。
//
//   +cpu=<0..127>  每拍开始一笔新操作的概率(/128);默认 0 = 不发(端口全静默)。+seed=<n> 换随机序列。
//   草稿区:BASE 起 64 个槽,每个槽 4 KB,一笔最多 4 拍,从槽头写(不会跨 4 KB)。写过的槽才会被读。
//   给仲裁器的信号在时钟下降沿更新;握手在上升沿记下、紧接着的下降沿结算。
//   结束时打一行 LEAN-CPU: …;读回来的数和自己记的不一样 → mismatches。
//=================================================================
module lean_cpu_traffic #(parameter integer DW = 256, parameter [31:0] BASE = 32'h8400_0000)
(
    input clk, input rst_n,
    output reg awvalid, output reg [31:0] awaddr, output reg [3:0] awid, output reg [7:0] awlen, input awready,
    output reg wvalid, output reg [DW-1:0] wdata, output reg wlast, input wready,
    input bvalid, output reg bready,
    output reg arvalid, output reg [31:0] araddr, output reg [3:0] arid, output reg [7:0] arlen, input arready,
    input rvalid, input [DW-1:0] rdata, input rlast, output reg rready
);
    localparam integer NS = 64;
    reg [DW-1:0] shadow [0:NS*4-1];
    reg [2:0]    slen [0:NS-1];          // 这个槽写过几拍(0 = 还没写过)
    integer lvl, seed, k;
    reg [31:0] lfsr;
    integer st = 0;                      // 0 空闲 1 等 AW 2 发 W 3 等 B 4 等 AR 5 收 R
    integer slot = 0, nbeat = 0, beat = 0;
    integer n_wr = 0, n_rd = 0, n_bad = 0, n_rbeats = 0;
    reg ev_aw = 0, ev_w = 0, ev_b = 0, ev_ar = 0, ev_r = 0, ev_rlast = 0; reg [DW-1:0] ev_rdata = 0;

    initial begin
        if (!$value$plusargs("cpu=%d", lvl)) lvl = 0;
        if (!$value$plusargs("seed=%d", seed)) seed = 1;
        lfsr = 32'h0bad_cafe ^ (seed * 32'h9E37_79B9); if (lfsr == 0) lfsr = 32'h1;
        awvalid = 0; awaddr = 0; awid = 0; awlen = 0; wvalid = 0; wdata = 0; wlast = 0; bready = 0;
        arvalid = 0; araddr = 0; arid = 0; arlen = 0; rready = 0;
        for (k = 0; k < NS; k = k + 1) slen[k] = 0;
    end
    task step; begin for (k = 0; k < 17; k = k + 1) lfsr = {lfsr[30:0], lfsr[31] ^ lfsr[21] ^ lfsr[1] ^ lfsr[0]}; end endtask
    function [DW-1:0] rnd; input [31:0] s; integer i; reg [31:0] x; begin
        x = s; for (i = 0; i < DW / 32; i = i + 1) begin x = x * 32'd1664525 + 32'd1013904223; rnd[i * 32 +: 32] = x; end
    end endfunction

    always @(posedge clk) begin
        ev_aw = awvalid && awready; ev_w = wvalid && wready; ev_b = bvalid && bready;
        ev_ar = arvalid && arready; ev_r = rvalid && rready; ev_rlast = rlast; ev_rdata = rdata;
    end

    always @(negedge clk) begin
        if (!rst_n) begin
            st = 0; awvalid = 0; wvalid = 0; bready = 0; arvalid = 0; rready = 0;
        end else begin
            step;
            case (st)
            0: if (lvl > 0 && {25'd0, lfsr[6:0]} < lvl) begin
                   slot = lfsr[13:8] % NS;
                   if (slen[slot] != 0 && lfsr[14]) begin             // 读回一个写过的槽
                       nbeat = slen[slot]; beat = 0;
                       araddr = BASE + slot * 4096; arlen = nbeat - 1; arid = 4'd0; arvalid = 1; st = 4;
                   end else begin                                     // 写这个槽
                       nbeat = 1 + lfsr[16:15]; beat = 0;
                       awaddr = BASE + slot * 4096; awlen = nbeat - 1; awid = 4'd0; awvalid = 1; st = 1;
                   end
               end
            1: if (ev_aw) begin
                   awvalid = 0; wdata = rnd(lfsr ^ beat); shadow[slot * 4 + 0] = wdata; wlast = (nbeat == 1); wvalid = 1; st = 2;
               end
            2: if (ev_w) begin
                   beat = beat + 1;
                   if (beat == nbeat) begin wvalid = 0; wlast = 0; bready = 1; st = 3; end
                   else begin wdata = rnd(lfsr ^ beat); shadow[slot * 4 + beat] = wdata; wlast = (beat == nbeat - 1); end
               end
            3: if (ev_b) begin bready = 0; slen[slot] = nbeat[2:0]; n_wr = n_wr + 1; st = 0; end
            4: if (ev_ar) begin arvalid = 0; rready = 1; st = 5; end
            5: if (ev_r) begin
                   n_rbeats = n_rbeats + 1;
                   if (ev_rdata !== shadow[slot * 4 + beat] || ev_rlast != (beat == nbeat - 1)) n_bad = n_bad + 1;
                   beat = beat + 1;
                   if (beat == nbeat) begin rready = 0; n_rd = n_rd + 1; st = 0; end
               end
            default: st = 0;
            endcase
        end
    end

    final if (lvl > 0) $display("LEAN-CPU: writes=%0d reads=%0d (%0d beats) mismatches=%0d%0s", n_wr, n_rd, n_rbeats, n_bad,
                                (st != 0) ? "  (an operation was still in progress at the end)" : "");
endmodule
