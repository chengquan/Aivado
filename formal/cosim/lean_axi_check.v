`timescale 1ns/1ps
//=================================================================
// lean_axi_check —— 一个 AXI4 主口的协议检查(只读),接在「谁的主口 → 谁的从口」这一段上都行。
//   本目录的几个行为级 DRAM(lean_axi_qram.v、lean_dram128_q.v、tb_pool_lean.v)各例化一份看自己的从口;
//   tb_mvm_lean.v 夹上 SoC 的互联时在加速器出口再放一份,两边对比。
//
//   检查(每条一个计数器,结束时打一行 LEAN-AXI <名字>: …):
//     X4R / X4W  一笔 INCR 突发跨了 4 KB 页边界(AXI 禁止):起始地址的页内偏移 + 拍数 × 每拍字节数 > 4096;
//     UAR / UAW  起始地址没有按一拍的字节数对齐(读拆分器的前提,见 formal/AivadoFormal/Split4k.lean);
//     SAR / SAW / SW  ARVALID / AWVALID / WVALID 举起之后、握手之前被撤掉,或者这期间地址 / 长度 / 数据 / WLAST 变了;
//     WL   WLAST 的位置和这笔写的 AWLEN 对不上(早了、晚了或者没有);
//     WNA  有写数据握手,而它前面没有对应的 AW(本目录的 DRAM 模型不会在 AW 之前收 W,所以这条只在别的从口上有意义);
//     BX / RX  B / R 多出来了(没有对应的写 / 读在途)。
//   另外报:AR / AW 的笔数、同时在途的读最多几笔、最长的一笔读 / 写是几拍。
//   参数 BB = 每拍字节数。QUIET = 1 时即使全 0 也不打行(给不想刷屏的例化处用)。
//=================================================================
module lean_axi_check #(parameter integer BB = 32, parameter integer DW = 256, parameter integer QUIET = 0, parameter [8*16-1:0] NAME = "dram")
(
    input clk, input rst_n,
    input arvalid, input arready, input [31:0] araddr, input [7:0] arlen,
    input rvalid, input rready, input rlast,
    input awvalid, input awready, input [31:0] awaddr, input [7:0] awlen,
    input wvalid, input wready, input wlast, input [DW-1:0] wdata,
    input bvalid, input bready
);
    integer nAR = 0, nAW = 0, nX4R = 0, nX4W = 0, nSAR = 0, nSAW = 0, nSW = 0, nWL = 0, nWNA = 0, nBX = 0, nRX = 0;
    integer r_out = 0, max_r_out = 0, max_rlen = 0, max_wlen = 0, b_out = 0, nUAR = 0, nUAW = 0;
    // 上一拍的值(用来查「举起之后没握手就变了」)
    reg p_arv = 0, p_arr = 0, p_awv = 0, p_awr = 0, p_wv = 0, p_wr = 0, p_wl = 0;
    reg [31:0] p_araddr = 0, p_awaddr = 0; reg [7:0] p_arlen = 0, p_awlen = 0; reg [DW-1:0] p_wdata = 0;
    // 写:AW 的长度按次序排队,W 数拍
    reg [7:0] awq [0:63]; integer awq_wp = 0, awq_rp = 0, awq_n = 0, wbeat = 0;
    reg [31:0] first_x4w = 0, first_x4r = 0; reg [7:0] first_x4w_len = 0, first_x4r_len = 0;

    always @(posedge clk) begin
        if (!rst_n) begin
            p_arv = 0; p_awv = 0; p_wv = 0; r_out = 0; b_out = 0; awq_wp = 0; awq_rp = 0; awq_n = 0; wbeat = 0;
        end else begin
            // ---- 稳定性 ----
            if (p_arv && !p_arr && (!arvalid || araddr !== p_araddr || arlen !== p_arlen)) nSAR = nSAR + 1;
            if (p_awv && !p_awr && (!awvalid || awaddr !== p_awaddr || awlen !== p_awlen)) nSAW = nSAW + 1;
            if (p_wv  && !p_wr  && (!wvalid  || wdata  !== p_wdata  || wlast !== p_wl))    nSW  = nSW  + 1;
            // ---- AR ----
            if (arvalid && arready) begin
                nAR = nAR + 1;
                if ((araddr % BB) != 0) nUAR = nUAR + 1;
                if ((araddr[11:0] + (arlen + 1) * BB) > 4096) begin
                    if (nX4R == 0) begin first_x4r = araddr; first_x4r_len = arlen; end
                    nX4R = nX4R + 1;
                end
                if (arlen + 1 > max_rlen) max_rlen = arlen + 1;
                r_out = r_out + 1;
                if (r_out > max_r_out) max_r_out = r_out;
            end
            if (rvalid && rready) begin
                if (r_out == 0) nRX = nRX + 1;
                else if (rlast) r_out = r_out - 1;
            end
            // ---- AW / W / B ----
            if (awvalid && awready) begin
                nAW = nAW + 1;
                if ((awaddr % BB) != 0) nUAW = nUAW + 1;
                if ((awaddr[11:0] + (awlen + 1) * BB) > 4096) begin
                    if (nX4W == 0) begin first_x4w = awaddr; first_x4w_len = awlen; end
                    nX4W = nX4W + 1;
                end
                if (awlen + 1 > max_wlen) max_wlen = awlen + 1;
                awq[awq_wp] = awlen; awq_wp = (awq_wp + 1) % 64; awq_n = awq_n + 1;
            end
            if (wvalid && wready) begin
                if (awq_n == 0) begin
                    nWNA = nWNA + 1;
                end else begin
                    if (wlast != (wbeat == awq[awq_rp])) nWL = nWL + 1;
                    if (wlast || wbeat == awq[awq_rp]) begin
                        wbeat = 0; awq_rp = (awq_rp + 1) % 64; awq_n = awq_n - 1; b_out = b_out + 1;
                    end else wbeat = wbeat + 1;
                end
            end
            if (bvalid && bready) begin
                if (b_out == 0) nBX = nBX + 1; else b_out = b_out - 1;
            end
            p_arv = arvalid; p_arr = arready; p_araddr = araddr; p_arlen = arlen;
            p_awv = awvalid; p_awr = awready; p_awaddr = awaddr; p_awlen = awlen;
            p_wv = wvalid; p_wr = wready; p_wdata = wdata; p_wl = wlast;
        end
    end

    final if (!QUIET || nAR + nAW > 0) begin
        $display("LEAN-AXI %0s: AR=%0d AW=%0d | most reads in flight %0d | longest read %0d beats, write %0d beats | X4R=%0d X4W=%0d UAR=%0d UAW=%0d SAR=%0d SAW=%0d SW=%0d WL=%0d WNA=%0d BX=%0d RX=%0d",
                 NAME, nAR, nAW, max_r_out, max_rlen, max_wlen, nX4R, nX4W, nUAR, nUAW, nSAR, nSAW, nSW, nWL, nWNA, nBX, nRX);
        if (nX4R > 0) $display("LEAN-AXI %0s: first read crossing a 4 KB page: addr=%h len=%0d beats", NAME, first_x4r, first_x4r_len + 1);
        if (nX4W > 0) $display("LEAN-AXI %0s: first write crossing a 4 KB page: addr=%h len=%0d beats", NAME, first_x4w, first_x4w_len + 1);
    end
endmodule
