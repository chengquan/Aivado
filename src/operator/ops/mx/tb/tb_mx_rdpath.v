//-----------------------------------------------------------------
// tb_mx_rdpath.v —— tb_mx_acc 的 MX_TB_2PATH 模式里,一条 256 位读路的内存模型(multi-hp 研究:读口 512 位经 axi_rd_2path 拆两路)。
//   数据从 tb_mx_acc.mem(32 位一字)后门读,和台里的写回、主内存是同一份。时序和台自带的读模型一样:
//   +hostile=1 时 ARREADY 随机、读延迟 RLAT..RLAT+RJIT 随机、R 拍之间随机空拍;+hostile=0 时满速、固定延迟。
//   检查:ARADDR 32 字节对齐、突发不跨 4 KB(违反就报错结束);RREADY 不许在 RVALID 期间撤(拆路模块保证)。
//   参数 SEED_OFS:两条路的随机序列错开(也是路号)。
//   读错误注入(拆路模块的 RRESP 那一条):+rerr_path=<路号> +rerr_beat=<n> 让这条路上第 n 拍(从 0 数)回 SLVERR,
//   别的拍 OKAY;inj 记注入了几拍(真的握手出去的)。
//-----------------------------------------------------------------
module tb_mx_rdpath #(parameter integer SEED_OFS = 0) (
    input              clk,
    input              rst_n,
    input      [31:0]  araddr,
    input      [7:0]   arlen,
    input              arvalid,
    output reg         arready,
    output reg [255:0] rdata,
    output reg [1:0]   rresp,
    output reg         rlast,
    output reg         rvalid,
    input              rready
);
    integer hostile, rlat, rjit, maxout;
    integer rs, rerr_path, rerr_beat, inj;
    initial begin
        if (!$value$plusargs("hostile=%d", hostile)) hostile = 1;
        if (!$value$plusargs("rlat=%d", rlat)) rlat = 20;
        if (!$value$plusargs("rjit=%d", rjit)) rjit = hostile ? 60 : 0;
        if (!$value$plusargs("maxout=%d", maxout)) maxout = 4;
        if (!$value$plusargs("seed=%d", rs)) rs = 1;
        rs = rs * 7919 + SEED_OFS;
        if (!$value$plusargs("rerr_path=%d", rerr_path)) rerr_path = -1;
        if (!$value$plusargs("rerr_beat=%d", rerr_beat)) rerr_beat = -1;
        inj = 0;
        arready = 0; rvalid = 0; rlast = 0; rdata = 0; rresp = 0;
    end
    function integer rnd; input integer n; begin rnd = (n <= 1) ? 0 : ($unsigned($random(rs)) % n); end endfunction
    reg [31:0] q_addr [0:63];
    reg [7:0]  q_len  [0:63];
    reg [63:0] q_time [0:63];
    integer wp = 0, rp = 0, beat = 0, nb = 0, nbeats = 0, k;
    reg [63:0] now = 0;
    always @(posedge clk) now <= now + 1;
    always @(posedge clk) begin
        if (rst_n) begin
            if (arvalid & arready) begin
                if (araddr % 32 != 0) begin $display("MXTB ERROR: path%0d ARADDR not 32B aligned %h", SEED_OFS, araddr); $finish; end
                if ((araddr[11:0] + (arlen + 1) * 32) > 4096) begin $display("MXTB ERROR: path%0d read burst crosses 4KB %h len %0d", SEED_OFS, araddr, arlen); $finish; end
                q_addr[wp % 64] = araddr; q_len[wp % 64] = arlen; q_time[wp % 64] = now + rlat + rnd(rjit + 1);
                wp = wp + 1; nb = nb + 1;
            end
            arready <= hostile ? ((wp - rp) < maxout) && (rnd(4) != 0) : ((wp - rp) < maxout);
            if (rvalid & rready) begin
                if (rresp != 2'b00) inj = inj + 1;
                nbeats = nbeats + 1; beat = beat + 1;
                if (rlast) begin rp = rp + 1; beat = 0; end
            end
            if (rvalid & ~rready) begin end   // 保持
            else if ((rp < wp) && (now >= q_time[rp % 64]) && (!hostile || rnd(5) != 0)) begin
                rvalid <= 1'b1;
                for (k = 0; k < 8; k = k + 1) rdata[32*k +: 32] <= tb_mx_acc.mem[((q_addr[rp % 64] + beat * 32) >> 2) + k];
                rlast <= (beat == q_len[rp % 64]);
                rresp <= (SEED_OFS == rerr_path && nbeats == rerr_beat) ? 2'b10 : 2'b00;   // nbeats = 这一拍在本路上的序号
            end else begin
                rvalid <= 1'b0; rlast <= 1'b0; rresp <= 2'b00;
            end
        end
    end
    final $display("MXTB path%0d: bursts=%0d beats=%0d injected_err=%0d", SEED_OFS, nb, nbeats, inj);
endmodule
