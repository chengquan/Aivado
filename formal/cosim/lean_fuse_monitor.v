`timescale 1ns/1ps
//=================================================================
// lean_fuse_monitor —— 融合壳 convdw_shell(ops/convdw)的监视器:只读,用层次路径接到仓库自带的台
//   src/operator/ops/convdw/tb/tb_convdw_fuse.v 里的被测设计(u_dut)上。不改那个台:本文件末尾用 bind 把
//   自己和 lean_dw_monitor(深度可分卷积引擎的监视器,formal/README.md §2.15)挂进去。跑法 formal/cosim/run_fuseq.sh。
//
//     F1  融合时壳「就地吞掉」conv 的写:conv 的 AW 握手与壳自己造的 B 握手落在同一拍的次数。
//         壳里的计数器是 if(AW) +1 else if(B) −1,同拍只加不减(RTL 注释里的 ⚠:同拍是否出现由这一项实测);
//     F2  每次 dw 结束(dw_done)那一拍,以及仿真结束时,「已吞掉、还没回 B 的写」的个数(应当回到 0);
//     F3  流:fo_vld & fo_rdy 成交的拍数,与引擎在流模式下落进行缓冲的拍数相等(一拍不多、一拍不少);
//     F4  流成交的那一拍,引擎确实在灌行(fetch_dest = 行缓冲)而且不是 pad_adv 那一拍(RTL 注释里说过这一拍不能收)。
//   结束时打 LEAN-MON fuse: PASS / FAIL(只有融合过才打)。
//=================================================================
`include "monitor_paths.vh"   // 层次路径都写在那个文件里:改实例名只改它,本文件不动
module lean_fuse_monitor (input clk, input rst_n);
`define FD `MP_FUSE
    wire        fuse_en = `FD.fuse_en;
    wire        c_aw    = `FD.c_AWVALID & `FD.c_AWREADY;
    wire        c_b     = `FD.c_BVALID & `FD.c_BREADY;
    wire [7:0]  pend    = `FD.fuse_sink_b_pending;
    wire        fo      = `FD.fo_vld & `FD.fo_rdy;
    wire        dw_done = `FD.dw_done;

    integer nF1 = 0, nF2 = 0, nF3 = 0, nF4 = 0;
    integer n_aw = 0, n_b = 0, n_fo = 0, n_take = 0, n_done = 0, max_pend = 0, pend_at_done_max = 0, n_fuse_calls = 0;
    always @(posedge clk) if (rst_n) begin
        if (fuse_en && c_aw) n_aw = n_aw + 1;
        if (fuse_en && c_b && pend != 0) n_b = n_b + 1;
        if (fuse_en && c_aw && c_b && pend != 0) nF1 = nF1 + 1;
        if (pend > max_pend) max_pend = pend;
        if (fuse_en && fo) begin
            n_fo = n_fo + 1;
            if (`MP_FUSE_DW_ENG.fetch_dest != 2'd2 || `MP_FUSE_DW_ENG.pad_adv) nF4 = nF4 + 1;
        end
        if (fuse_en && `MP_FUSE_DW_ENG.lb_take && `MP_FUSE_DW_ENG.fetch_dest == 2'd2) n_take = n_take + 1;
        if (dw_done) begin
            n_done = n_done + 1;
            if (fuse_en) begin
                n_fuse_calls = n_fuse_calls + 1;
                if (pend > pend_at_done_max) pend_at_done_max = pend;
            end
        end
    end

    final if (n_fuse_calls > 0) begin
        if (n_fo != n_take) nF3 = 1;
        if (pend != 0) nF2 = 1;
        $display("LEAN-MON fuse: fused calls=%0d | stream beats=%0d landed=%0d | swallowed conv writes: AW=%0d B=%0d, most pending %0d, pending at dw_done (max) %0d, pending at end %0d | AW and B in the same cycle: %0d",
                 n_fuse_calls, n_fo, n_take, n_aw, n_b, max_pend, pend_at_done_max, pend, nF1);
        if (nF2 == 0 && nF3 == 0 && nF4 == 0 && n_aw == n_b) $display("LEAN-MON fuse: PASS");
        else $display("LEAN-MON fuse: FAIL (F2=%0d F3=%0d F4=%0d, AW=%0d B=%0d)", nF2, nF3, nF4, n_aw, n_b);
    end
endmodule

bind tb_convdw_fuse lean_dw_monitor   u_lean_dmon (.clk(clk), .rst_n(rst_n));
bind tb_convdw_fuse lean_fuse_monitor u_lean_fmon (.clk(clk), .rst_n(rst_n));
