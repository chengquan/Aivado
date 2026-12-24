//=================================================================
// lean_axi_rd_shadow.v —— 第二个读口(ACC_WT_HP3:矩阵组的权重口单独出去)在仿真里的「DRAM」。
//
// 只读的 AXI4 从机,数据从测试台主内存 u_ram.mem(32 位一字,和 axi4_ram_wide / lean_axi_qram 同一种排法)用层次引用读出来,
//   所以它和主口看到的是同一份内存:前一个 op 经主口写进去的东西(例如注意力里当权重用的 K),这个口紧接着就能读到。
// 时序:AR 进一个 16 深队列;队头的读在入队 rlat 拍之后才开始回数据(+rlat2=<拍>,默认 32),一拍一个,中间不空拍;
//   同时最多 16 笔在途。RID 原样还,RRESP 是 OKAY;+wrerr_beat=N 时第 N 个读数据拍(从 1 数)回 SLVERR(STATUS.berr 的注入,
//   数据不改)。不拆 4 KB(板上这条路在 SoC 里有自己的拆分器)。
// 参数:DATA_WIDTH(一拍位宽)、MEM_BASE(内存首地址)。MEMPATH 宏给主内存的层次路径(默认 tb_mvm_lean.u_ram.mem)。
//=================================================================
`ifndef LEAN_SHADOW_MEMPATH
  `define LEAN_SHADOW_MEMPATH tb_mvm_lean.u_ram.mem
`endif
module lean_axi_rd_shadow #(
    parameter integer DATA_WIDTH = 256,
    parameter [31:0]  MEM_BASE   = 32'h80000000
)(
    input                       clk,
    input                       rst,
    input  [3:0]                arid_i,
    input  [31:0]               araddr_i,
    input  [7:0]                arlen_i,
    input                       arvalid_i,
    output                      arready_o,
    output reg [3:0]            rid_o,
    output reg [DATA_WIDTH-1:0] rdata_o,
    output [1:0]                rresp_o,
    output reg                  rlast_o,
    output reg                  rvalid_o,
    input                       rready_i
);
    localparam integer BEAT_BYTES = DATA_WIDTH / 8;
    integer rlat, cyc, k, rerr_beat;
    reg [31:0] q_addr [0:15]; reg [7:0] q_len [0:15]; reg [3:0] q_id [0:15]; integer q_t [0:15];
    reg [4:0]  wp, rp;                       // 队列指针,多一位区分满 / 空
    reg [31:0] cur_addr; reg [7:0] cur_left; reg busy;
    integer    nbeats, nbursts;
    initial begin
        if (!$value$plusargs("rlat2=%d", rlat)) rlat = 32;
        if (!$value$plusargs("wrerr_beat=%d", rerr_beat)) rerr_beat = 0;
        cyc = 0; wp = 0; rp = 0; busy = 0; rvalid_o = 0; rlast_o = 0; rid_o = 0; rdata_o = 0; nbeats = 0; nbursts = 0;
    end
    wire full = (wp[3:0] == rp[3:0]) && (wp[4] != rp[4]);
    wire empty = (wp == rp);
    assign arready_o = ~full & ~rst;
    assign rresp_o = (rerr_beat != 0 && rvalid_o && nbeats + 1 == rerr_beat) ? 2'b10 : 2'b00;   // nbeats = 已收下的拍数
    always @(posedge clk) begin
        cyc <= cyc + 1;
        if (rst) begin
            wp <= 0; rp <= 0; busy <= 0; rvalid_o <= 0; rlast_o <= 0;
        end else begin
            if (arvalid_i && arready_o) begin
                q_addr[wp[3:0]] <= araddr_i & ~(BEAT_BYTES - 1); q_len[wp[3:0]] <= arlen_i; q_id[wp[3:0]] <= arid_i; q_t[wp[3:0]] <= cyc;
                wp <= wp + 1; nbursts <= nbursts + 1;
            end
            // 当前拍被收下(或还没有数据)时准备下一拍
            if (!rvalid_o || rready_i) begin
                if (rvalid_o && rready_i) nbeats <= nbeats + 1;
                if (busy) begin
                    for (k = 0; k < DATA_WIDTH / 32; k = k + 1) rdata_o[k * 32 +: 32] <= `LEAN_SHADOW_MEMPATH[((cur_addr - MEM_BASE) >> 2) + k];
                    rvalid_o <= 1'b1; rlast_o <= (cur_left == 0);
                    cur_addr <= cur_addr + BEAT_BYTES;
                    if (cur_left == 0) busy <= 1'b0; else cur_left <= cur_left - 1;
                end else if (!empty && (cyc - q_t[rp[3:0]]) >= rlat) begin
                    for (k = 0; k < DATA_WIDTH / 32; k = k + 1) rdata_o[k * 32 +: 32] <= `LEAN_SHADOW_MEMPATH[((q_addr[rp[3:0]] - MEM_BASE) >> 2) + k];
                    rid_o <= q_id[rp[3:0]]; rvalid_o <= 1'b1; rlast_o <= (q_len[rp[3:0]] == 0);
                    cur_addr <= q_addr[rp[3:0]] + BEAT_BYTES; cur_left <= q_len[rp[3:0]] - 1; busy <= (q_len[rp[3:0]] != 0);
                    rp <= rp + 1;
                end else begin
                    rvalid_o <= 1'b0; rlast_o <= 1'b0;
                end
            end
        end
    end
    final $display("LEAN-SHADOW wt-port: bursts=%0d beats=%0d", nbursts, nbeats);
endmodule
