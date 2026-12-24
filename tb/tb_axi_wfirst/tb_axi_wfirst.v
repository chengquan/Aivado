`timescale 1ns/1ps
//-----------------------------------------------------------------
// tb_axi_wfirst —— CPU 写通路在「从机先收 W、后收 AW」时会不会丢写 / 挂死(RTL 可疑之处清单 C3)。
//
//   AXI 允许从机在 AW 握手之前就收下 W。交付 SoC 里 CPU 写通路下游的从机都不这样做(理由见
//   docs/rtl-cleanup/2026-12-07-cache-fix.md),但上游两个模块必须容忍这种从机。若假设从机不这样做,会出这两种错:
//     dcache_axi_axi(D-cache 的 AXI 主口):单拍写的 W 先被收下时整笔出队,AW 再也不发,下一笔写挂死;
//     axi4_arb(SoC 里 CPU 前面的写仲裁):末拍 W 先被收下时,AW 握手后进入数据相、去等一个已经过去的 WLAST,
//                                         把这个口下一笔写的 W 当成它放过去,随后重新仲裁,另一个口的 AW
//                                         和这个 W 在从机那里配成一笔(写错地址);下一笔是突发时挂死。
//
//   结构和交付 SoC 的 u_soc.u_arb 一样:
//     inport1 = dcache_axi(D-cache 的 AXI 部分,AXI ID 4),前面是一个照 dcache_core 发请求的激励:
//               单拍写(非缓存 store,随机字节选通)、8 拍写回一行(首拍 len=7、后 7 拍 len=0)、单拍读、8 拍读一行;
//               每笔等应答再发下一笔,读回来的数逐拍和参考模型比
//     inport0 = 一个简单的写主机(照 dm_axi_master:AW、W 同拍给,各自握手,等 B):A 做的时候一直写,A 做完以后再写 NB 笔
//     outport = 存储器从机:读写延迟随机;默认 W 可以先于 AW 收下(+NOWFIRST 时等 AW 之后才收 W)
//   结束时比两块区域的存储器和参考模型。判据行「AXI_WFIRST PASS」/「AXI_WFIRST FAIL ...」。
//
//   +SEED=<n>  +NA=<A 的笔数,默认 3000>  +NB=<A 做完以后 B 再写几笔,默认 50>  +NOWFIRST  +MAX=<拍数上限>
//-----------------------------------------------------------------
module tb_axi_wfirst;
reg clk = 0, rst = 1;
always #5 clk = ~clk;

integer seed, na, nb, wfirst, maxc;
initial begin
    if ($value$plusargs("SEED=%d", seed)) seed = $urandom(seed);
    if (!$value$plusargs("NA=%d", na)) na = 3000;
    if (!$value$plusargs("NB=%d", nb)) nb = 50;
    if (!$value$plusargs("MAX=%d", maxc)) maxc = 2000000;
    wfirst = !$test$plusargs("NOWFIRST");
end

// 存储器(按字,地址 [15:2]):A 用 0x0000..0x7fff,B 用 0x8000..0xffff
reg [31:0] mem   [0:16383];
reg [31:0] ref_m [0:16383];
integer i0;
initial for (i0 = 0; i0 < 16384; i0 = i0 + 1) begin mem[i0] = 32'h0; ref_m[i0] = 32'h0; end

//================= 主机 A:dcache_axi + 照 dcache_core 发请求的激励 =================
reg  [3:0]  a_wr;  reg a_rd;  reg [7:0] a_len;  reg [31:0] a_addr, a_wdata;
wire        a_accept, a_ack, a_err;  wire [31:0] a_rdata;

wire        a_awvalid, a_wvalid, a_wlast, a_bready, a_arvalid, a_rready;
wire [31:0] a_awaddr, a_wdata_o, a_araddr;  wire [3:0] a_awid, a_wstrb, a_arid;
wire [7:0]  a_awlen, a_arlen;  wire [1:0] a_awburst, a_arburst;
wire        a_awready, a_wready, a_bvalid, a_arready, a_rvalid, a_rlast;
wire [1:0]  a_bresp, a_rresp;  wire [3:0] a_bid, a_rid;  wire [31:0] a_rdata_axi;

dcache_axi #(.AXI_ID(4)) u_a (
     .clk_i(clk), .rst_i(rst)
    ,.inport_wr_i(a_wr), .inport_rd_i(a_rd), .inport_len_i(a_len), .inport_addr_i(a_addr), .inport_write_data_i(a_wdata)
    ,.inport_accept_o(a_accept), .inport_ack_o(a_ack), .inport_error_o(a_err), .inport_read_data_o(a_rdata)
    ,.outport_awvalid_o(a_awvalid), .outport_awaddr_o(a_awaddr), .outport_awid_o(a_awid), .outport_awlen_o(a_awlen)
    ,.outport_awburst_o(a_awburst), .outport_wvalid_o(a_wvalid), .outport_wdata_o(a_wdata_o), .outport_wstrb_o(a_wstrb)
    ,.outport_wlast_o(a_wlast), .outport_bready_o(a_bready), .outport_arvalid_o(a_arvalid), .outport_araddr_o(a_araddr)
    ,.outport_arid_o(a_arid), .outport_arlen_o(a_arlen), .outport_arburst_o(a_arburst), .outport_rready_o(a_rready)
    ,.outport_awready_i(a_awready), .outport_wready_i(a_wready), .outport_bvalid_i(a_bvalid), .outport_bresp_i(a_bresp)
    ,.outport_bid_i(a_bid), .outport_arready_i(a_arready), .outport_rvalid_i(a_rvalid), .outport_rdata_i(a_rdata_axi)
    ,.outport_rresp_i(a_rresp), .outport_rid_i(a_rid), .outport_rlast_i(a_rlast)
);

// 激励:每笔 = 若干拍请求(写回一行是 8 拍)+ 等应答;读的数逐拍比参考模型
integer a_done = 0, a_beats_left, a_acks_left, a_rd_idx, a_errs = 0;
reg     a_busy, a_is_rd;
reg [31:0] a_base;
reg [3:0]  a_strb;
always @(posedge clk) begin : gen_a
    integer op, k;
    if (rst) begin a_wr <= 0; a_rd <= 0; a_len <= 0; a_busy <= 0; end
    else begin
        // 请求被收下:推进到下一拍
        if ((a_rd || a_wr != 0) && a_accept) begin
            if (a_rd) a_rd <= 0;
            else if (a_beats_left > 1) begin
                a_beats_left = a_beats_left - 1;
                a_addr <= a_addr + 4; a_len <= 8'd0;
                a_wdata <= $urandom; a_wr <= 4'hf;
            end
            else a_wr <= 0;
            if (!a_rd) begin                                  // 写:收下即记进参考模型(每笔等应答,不会和读交错)
                for (k = 0; k < 4; k = k + 1)
                    if (a_wr[k]) ref_m[a_addr[15:2]][8*k +: 8] = a_wdata[8*k +: 8];
            end
        end
        // 应答
        if (a_ack) begin
            if (a_is_rd) begin
                if (a_rdata !== ref_m[(a_base[15:2] + a_rd_idx) & 14'h3fff]) begin
                    a_errs = a_errs + 1;
                    if (a_errs <= 5) $display("[tb] A 读 %08x 得 %08x,应为 %08x", a_base + 4*a_rd_idx, a_rdata,
                                               ref_m[(a_base[15:2] + a_rd_idx) & 14'h3fff]);
                end
                a_rd_idx = a_rd_idx + 1;
            end
            a_acks_left = a_acks_left - 1;
            if (a_acks_left == 0) begin a_busy <= 0; a_done = a_done + 1; end
        end
        // 发下一笔
        if (!a_busy && a_done < na) begin
            op = (a_done == na - 1) ? 0 : ($urandom % 4);  // 最后一笔固定是单拍写:A 之后不再写,看仲裁器放不放手
            a_busy <= 1;
            case (op)
            0: begin                                          // 单拍写(非缓存 store)
                a_base = $urandom & 32'h7ffc;
                a_strb = $urandom % 15 + 1;
                a_addr <= a_base; a_len <= 0; a_wr <= a_strb; a_wdata <= $urandom;
                a_beats_left = 1; a_acks_left = 1; a_is_rd <= 0;
               end
            1: begin                                          // 写回一行:首拍 len=7,后 7 拍 len=0
                a_base = $urandom & 32'h7fe0;
                a_addr <= a_base; a_len <= 7; a_wr <= 4'hf; a_wdata <= $urandom;
                a_beats_left = 8; a_acks_left = 1; a_is_rd <= 0;
               end
            2: begin                                          // 单拍读
                a_base = $urandom & 32'h7ffc;
                a_addr <= a_base; a_len <= 0; a_rd <= 1;
                a_acks_left = 1; a_rd_idx = 0; a_is_rd <= 1;
               end
            default: begin                                    // 读一行
                a_base = $urandom & 32'h7fe0;
                a_addr <= a_base; a_len <= 7; a_rd <= 1;
                a_acks_left = 8; a_rd_idx = 0; a_is_rd <= 1;
               end
            endcase
        end
    end
end

//================= 主机 B:简单写主机(AW、W 同拍给,各自握手,等 B)=================
reg         b_awvalid, b_wvalid;  reg [31:0] b_addr, b_data;  reg [3:0] b_strb;
wire        b_awready, b_wready, b_bvalid;  wire [1:0] b_bresp;  wire [3:0] b_bid;
integer     b_done = 0, b_post = 0, b_gap = 0;  reg b_wait_b;   // b_post:A 做完以后写完的笔数
always @(posedge clk) begin : gen_b
    integer k;
    if (rst) begin b_awvalid <= 0; b_wvalid <= 0; b_wait_b <= 0; end
    else begin
        if (b_awvalid && b_awready) b_awvalid <= 0;
        if (b_wvalid  && b_wready)  b_wvalid  <= 0;
        if ((b_awvalid && !b_awready) == 0 && (b_wvalid && !b_wready) == 0 && (b_awvalid || b_wvalid)) b_wait_b <= 1;
        if (b_wait_b && b_bvalid) begin
            b_wait_b <= 0; b_done = b_done + 1; b_gap = $urandom % 40;
            if (a_done >= na) b_post = b_post + 1;
        end
        else if (!b_wait_b && !b_awvalid && !b_wvalid && (a_done < na || b_post < nb)) begin
            if (b_gap > 0) b_gap = b_gap - 1;
            else begin
                b_addr = 32'h8000 | ($urandom & 32'h7ffc);
                b_data = $urandom; b_strb = $urandom % 15 + 1;
                for (k = 0; k < 4; k = k + 1) if (b_strb[k]) ref_m[b_addr[15:2]][8*k +: 8] = b_data[8*k +: 8];
                b_awvalid <= 1; b_wvalid <= 1;
            end
        end
    end
end

//================= 写仲裁:和交付 SoC 的 u_soc.u_arb 一样,inport0 = B,inport1 = A =================
wire        s_awvalid, s_wvalid, s_wlast, s_bready, s_arvalid, s_rready;
wire [31:0] s_awaddr, s_wdata, s_araddr;  wire [3:0] s_awid, s_wstrb, s_arid;
wire [7:0]  s_awlen, s_arlen;  wire [1:0] s_awburst, s_arburst;
reg         s_awready, s_wready, s_bvalid, s_arready, s_rvalid, s_rlast;
reg  [3:0]  s_bid, s_rid;  reg [31:0] s_rdata;

axi4_arb u_arb (
     .clk_i(clk), .rst_i(rst)
    ,.inport0_awvalid_i(b_awvalid), .inport0_awaddr_i(b_addr), .inport0_awid_i(4'd0), .inport0_awlen_i(8'd0)
    ,.inport0_awburst_i(2'b01), .inport0_wvalid_i(b_wvalid), .inport0_wdata_i(b_data), .inport0_wstrb_i(b_strb)
    ,.inport0_wlast_i(1'b1), .inport0_bready_i(1'b1), .inport0_arvalid_i(1'b0), .inport0_araddr_i(32'd0)
    ,.inport0_arid_i(4'd0), .inport0_arlen_i(8'd0), .inport0_arburst_i(2'b01), .inport0_rready_i(1'b1)
    ,.inport0_awready_o(b_awready), .inport0_wready_o(b_wready), .inport0_bvalid_o(b_bvalid), .inport0_bresp_o(b_bresp)
    ,.inport0_bid_o(b_bid), .inport0_arready_o(), .inport0_rvalid_o(), .inport0_rdata_o(), .inport0_rresp_o()
    ,.inport0_rid_o(), .inport0_rlast_o()
    ,.inport1_awvalid_i(a_awvalid), .inport1_awaddr_i(a_awaddr), .inport1_awid_i(a_awid), .inport1_awlen_i(a_awlen)
    ,.inport1_awburst_i(a_awburst), .inport1_wvalid_i(a_wvalid), .inport1_wdata_i(a_wdata_o), .inport1_wstrb_i(a_wstrb)
    ,.inport1_wlast_i(a_wlast), .inport1_bready_i(a_bready), .inport1_arvalid_i(a_arvalid), .inport1_araddr_i(a_araddr)
    ,.inport1_arid_i(a_arid), .inport1_arlen_i(a_arlen), .inport1_arburst_i(a_arburst), .inport1_rready_i(a_rready)
    ,.inport1_awready_o(a_awready), .inport1_wready_o(a_wready), .inport1_bvalid_o(a_bvalid), .inport1_bresp_o(a_bresp)
    ,.inport1_bid_o(a_bid), .inport1_arready_o(a_arready), .inport1_rvalid_o(a_rvalid), .inport1_rdata_o(a_rdata_axi)
    ,.inport1_rresp_o(a_rresp), .inport1_rid_o(a_rid), .inport1_rlast_o(a_rlast)
    ,.inport2_awvalid_i(1'b0), .inport2_awaddr_i(32'd0), .inport2_awid_i(4'd0), .inport2_awlen_i(8'd0)
    ,.inport2_awburst_i(2'b0), .inport2_wvalid_i(1'b0), .inport2_wdata_i(32'd0), .inport2_wstrb_i(4'd0)
    ,.inport2_wlast_i(1'b0), .inport2_bready_i(1'b1), .inport2_arvalid_i(1'b0), .inport2_araddr_i(32'd0)
    ,.inport2_arid_i(4'd0), .inport2_arlen_i(8'd0), .inport2_arburst_i(2'b0), .inport2_rready_i(1'b1)
    ,.inport2_awready_o(), .inport2_wready_o(), .inport2_bvalid_o(), .inport2_bresp_o(), .inport2_bid_o()
    ,.inport2_arready_o(), .inport2_rvalid_o(), .inport2_rdata_o(), .inport2_rresp_o(), .inport2_rid_o(), .inport2_rlast_o()
    ,.inport3_awvalid_i(1'b0), .inport3_awaddr_i(32'd0), .inport3_awid_i(4'd0), .inport3_awlen_i(8'd0)
    ,.inport3_awburst_i(2'b0), .inport3_wvalid_i(1'b0), .inport3_wdata_i(32'd0), .inport3_wstrb_i(4'd0)
    ,.inport3_wlast_i(1'b0), .inport3_bready_i(1'b1), .inport3_arvalid_i(1'b0), .inport3_araddr_i(32'd0)
    ,.inport3_arid_i(4'd0), .inport3_arlen_i(8'd0), .inport3_arburst_i(2'b0), .inport3_rready_i(1'b1)
    ,.inport3_awready_o(), .inport3_wready_o(), .inport3_bvalid_o(), .inport3_bresp_o(), .inport3_bid_o()
    ,.inport3_arready_o(), .inport3_rvalid_o(), .inport3_rdata_o(), .inport3_rresp_o(), .inport3_rid_o(), .inport3_rlast_o()
    ,.outport_awvalid_o(s_awvalid), .outport_awaddr_o(s_awaddr), .outport_awid_o(s_awid), .outport_awlen_o(s_awlen)
    ,.outport_awburst_o(s_awburst), .outport_wvalid_o(s_wvalid), .outport_wdata_o(s_wdata), .outport_wstrb_o(s_wstrb)
    ,.outport_wlast_o(s_wlast), .outport_bready_o(s_bready), .outport_arvalid_o(s_arvalid), .outport_araddr_o(s_araddr)
    ,.outport_arid_o(s_arid), .outport_arlen_o(s_arlen), .outport_arburst_o(s_arburst), .outport_rready_o(s_rready)
    ,.outport_awready_i(s_awready), .outport_wready_i(s_wready), .outport_bvalid_i(s_bvalid), .outport_bresp_i(2'b00)
    ,.outport_bid_i(s_bid), .outport_arready_i(s_arready), .outport_rvalid_i(s_rvalid), .outport_rdata_i(s_rdata)
    ,.outport_rresp_i(2'b00), .outport_rid_i(s_rid), .outport_rlast_i(s_rlast)
);

//================= 存储器从机:一次一笔写;W 可以先于 AW 收下(+NOWFIRST 时不) =================
reg aw_have, w_done; reg [31:0] aw_addr; reg [3:0] aw_id;
reg [31:0] wbuf [0:15]; reg [3:0] sbuf [0:15]; integer wcnt, b_wait;
always @(posedge clk) begin : wr
    integer k, j;
    if (rst) begin s_awready <= 0; s_wready <= 0; s_bvalid <= 0; aw_have <= 0; w_done <= 0; wcnt = 0; b_wait = -1; end
    else begin
        s_awready <= !aw_have && s_awvalid && !s_awready && (wfirst ? ($urandom % 4 == 0) : ($urandom % 3 != 0));
        if (s_awvalid && s_awready) begin aw_have <= 1; aw_addr <= s_awaddr; aw_id <= s_awid; s_awready <= 0; end
        s_wready <= (aw_have || wfirst) && !w_done && ($urandom % 4 != 0);
        if (s_wvalid && s_wready) begin
            if (wcnt < 16) begin wbuf[wcnt] = s_wdata; sbuf[wcnt] = s_wstrb; end
            wcnt = wcnt + 1;
            if (s_wlast) begin w_done <= 1; s_wready <= 0; end
        end
        if (aw_have && w_done && !s_bvalid && b_wait < 0) b_wait = $urandom % 12;
        else if (aw_have && w_done && !s_bvalid && b_wait == 0) begin
            for (k = 0; k < wcnt && k < 16; k = k + 1)
                for (j = 0; j < 4; j = j + 1)
                    if (sbuf[k][j]) mem[(aw_addr[15:2] + k) & 14'h3fff][8*j +: 8] = wbuf[k][8*j +: 8];
            s_bvalid <= 1; s_bid <= aw_id; b_wait = -1;
        end
        else if (b_wait > 0) b_wait = b_wait - 1;
        if (s_bvalid && s_bready) begin s_bvalid <= 0; aw_have <= 0; w_done <= 0; wcnt = 0; end
    end
end

reg [31:0] r_addr; reg [7:0] r_left; integer r_wait; reg r_busy;
always @(posedge clk) begin
    if (rst) begin s_arready <= 0; s_rvalid <= 0; s_rlast <= 0; r_busy <= 0; end
    else begin
        s_arready <= 0;
        if (!r_busy && s_arvalid && !s_arready && ($urandom % 2 == 0)) begin
            s_arready <= 1; r_busy <= 1; r_addr <= s_araddr; r_left <= s_arlen; s_rid <= s_arid; r_wait <= $urandom % 10;
        end
        else if (r_busy) begin
            if (s_rvalid && s_rready) begin
                if (s_rlast) begin r_busy <= 0; s_rvalid <= 0; end
                else begin r_addr <= r_addr + 4; r_left <= r_left - 1; s_rvalid <= 0; r_wait <= $urandom % 3; end
            end
            else if (!s_rvalid) begin
                if (r_wait > 0) r_wait <= r_wait - 1;
                else begin s_rvalid <= 1; s_rdata <= mem[r_addr[15:2]]; s_rlast <= (r_left == 0); end
            end
        end
    end
end

//================= 计数与判据 =================
integer n_wf_a = 0, n_wf_s = 0;   // 「W 先于 AW 被收下」的拍数:A 的口上 / 从机口上
always @(posedge clk) if (!rst) begin
    if (a_awvalid && !a_awready && a_wvalid && a_wready) n_wf_a <= n_wf_a + 1;
    if (s_awvalid && !s_awready && s_wvalid && s_wready) n_wf_s <= n_wf_s + 1;
end

task finish_check(input timeout);
    integer k, bad;
    begin
        bad = 0;
        for (k = 0; k < 16384; k = k + 1)
            if (mem[k] !== ref_m[k]) begin
                bad = bad + 1;
                if (bad <= 5) $display("[tb] 存储器 %08x = %08x,应为 %08x", 4*k, mem[k], ref_m[k]);
            end
        $display("[tb] A 做完 %0d / %0d 笔;B 写完 %0d 笔,其中 A 做完以后 %0d / %0d 笔;W 先于 AW 被收下:A 口 %0d 拍,从机口 %0d 拍",
                 a_done, na, b_done, b_post, nb, n_wf_a, n_wf_s);
        if (timeout || bad != 0 || a_errs != 0)
            $display("AXI_WFIRST FAIL (%0s 存储器不符 %0d 字,读不符 %0d 次)", timeout ? "超时;" : "", bad, a_errs);
        else
            $display("AXI_WFIRST PASS");
        $finish;
    end
endtask

initial begin
    repeat (10) @(posedge clk);
    rst = 0;
    fork
        begin wait (a_done >= na && b_post >= nb); repeat (20) @(posedge clk); finish_check(0); end
        begin repeat (maxc) @(posedge clk); finish_check(1); end
    join
end
endmodule
