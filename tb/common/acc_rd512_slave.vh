// acc_rd512_slave.vh —— 平台 512 位读口(biriscv_soc 的 memx_*,`ifdef ACC_RD512 才有)在 tb 里的行为级从机。
//
// 板上这组口出 SoC 之后由 zcu102_top_psonly.v 的 axi_rd_2path 拆成两条 256 位链进 PS 的 HP2 / HP3;tb 没有这一段,
//   所以不接的话口悬空:ARREADY 恒 0,用这条读口的算子(矩阵组 GEMM 的宽装载 ACC_GEMM_WT_RD512、MX 的 512 位读口
//   ACC_MX_RD512、卷积的 512 位权重装载 ACC_CONV_WT_RD512)一发读命令就挂住。这里接一个只读从机,读的是 u_dram 同一块存储
//   (和 mem_* 主口看到的是同一份数据),没有访存延迟:验的是「这条读口的数据对不对」,不是板上那两条链的时序。
//   axi_rd_2path 自己的对拍在 formal/cosim(run_rd2path.sh)。
//
// 用法(tb_soc_<op>.v):在 DUT 例化之前 `include 本文件(要用 clk / rst;u_dram 例化在后面没关系,按层次名引用),
//   DUT 的端口表末尾写一行 `TB_ACC_RD512_PORTS。没开 ACC_RD512 时这个宏是空的,本文件一行电路都不产生。
//   协议:一次只接一笔突发(INCR,一拍 64 字节,地址按 64 字节对齐,由算子侧保证);RRESP 恒 OKAY;超出 u_dram 的地址读回 0。
`include "acc_rd512.vh"     // ACC_GEMM_WT_RD512 / ACC_MX_RD512 / ACC_CONV_WT_RD512 → ACC_RD512(tb 排在 RTL 前面编译,要自己先读)
`ifdef ACC_RD512
wire [3:0]   memx_arid;
wire [31:0]  memx_araddr;
wire [7:0]   memx_arlen;
wire         memx_arvalid, memx_rready;
reg          memx_busy = 1'b0;
reg  [31:0]  memx_addr = 32'd0;
reg  [7:0]   memx_left = 8'd0;
reg  [31:0]  memx_bursts = 32'd0, memx_beats = 32'd0;   // 统计:这条读口上成交了几笔突发、几拍(= 0 说明这次仿真没走到它)
wire         memx_arready = !memx_busy;
wire         memx_rvalid  = memx_busy;
wire         memx_rlast   = memx_busy && (memx_left == 8'd0);
reg  [511:0] memx_rdata;
integer      memx_k;
reg  [31:0]  memx_widx;
always @(*) begin
    memx_rdata = 512'd0;
    memx_widx  = (memx_addr - 32'h80000000) >> 2;
    for (memx_k = 0; memx_k < 16; memx_k = memx_k + 1)
        if (memx_addr >= 32'h80000000 && (memx_widx + memx_k) < u_dram.MEM_WORDS)
            memx_rdata[memx_k*32 +: 32] = u_dram.mem[memx_widx + memx_k];
end
always @(posedge clk) begin
    if (rst) memx_busy <= 1'b0;
    else if (!memx_busy) begin
        if (memx_arvalid) begin
            memx_busy <= 1'b1;  memx_addr <= memx_araddr;  memx_left <= memx_arlen;
            memx_bursts <= memx_bursts + 1;
            //   只在第一笔时印一行:日志里有这行 = 这次仿真真的走了 512 位读口(scripts/check_flow_smoke.py 拿它当判据之一)
            if (memx_bursts == 32'd0)
                $display("[tb] 512 位读口(memx_*)第一笔读突发:araddr = 0x%08x,arlen = %0d", memx_araddr, memx_arlen);
        end
    end else if (memx_rready) begin
        memx_addr  <= memx_addr + 32'd64;
        memx_beats <= memx_beats + 1;
        if (memx_left == 8'd0) memx_busy <= 1'b0;
        else                   memx_left <= memx_left - 8'd1;
    end
end
`define TB_ACC_RD512_PORTS \
    ,.memx_arid_o(memx_arid) ,.memx_araddr_o(memx_araddr) ,.memx_arlen_o(memx_arlen) \
    ,.memx_arvalid_o(memx_arvalid) ,.memx_arready_i(memx_arready) \
    ,.memx_rdata_i(memx_rdata) ,.memx_rresp_i(2'b00) ,.memx_rlast_i(memx_rlast) \
    ,.memx_rvalid_i(memx_rvalid) ,.memx_rready_o(memx_rready)
`else
`define TB_ACC_RD512_PORTS
`endif
