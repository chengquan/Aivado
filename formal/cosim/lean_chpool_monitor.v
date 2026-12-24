`timescale 1ns/1ps
//=================================================================
// lean_chpool_monitor —— 通道池化(ops/chpool)的监视器:只读,用层次路径接到被测设计内部。
//   这个算子没有信用也没有结果 FIFO:一段(≤ 16 个位置)的均值收进一个寄存器,最后一个位置到了之后置「待写」标志,等写回取走这一拍。
//   由 tb_mvm_lean.v 在定义 LEAN_MVM_MON 时例化;有通道池化的活动时,结束打印一行 LEAN-MON chpool: PASS / FAIL。
//
//     C1  每一段启动时:待写标志是 0,累加级处在「从 0 起头」的状态(start 不清这两样,靠上一段正常结束);
//     C2  每一段写出去的那一拍之前,正好到了本段位置数那么多个均值;
//     C3  均值按位置号 0, 1, 2 … 的次序到;
//     C4  待写标志为 1 期间没有新的均值到(否则那一拍还没写就被改了)。
//=================================================================
`include "monitor_paths.vh"   // 层次路径都写在那个文件里:改实例名只改它,本文件不动
module lean_chpool_monitor (input clk, input rst_n);
`define CPT `MP_CHPOOL
    wire        start   = `CPT.start;
    wire        pending = `CPT.out_dat_pending;
    wire        mvld    = `CPT.pixel_mean_vld;
    wire [3:0]  maddr   = `CPT.pixel_mean_addr;
    wire [15:0] win     = `CPT.seg_m;
    wire        wr      = `CPT.out_dat_vld & `CPT.out_dat_rdy;
    wire        lnew    = `MP_CHPOOL_MEAN_ACC.load_new_data;

    integer cnt = 0, nstart = 0, nwr = 0, nmean = 0;
    integer nC1 = 0, nC2 = 0, nC3 = 0, nC4 = 0;

    always @(posedge clk) if (rst_n) begin
        if (start) begin
            nstart = nstart + 1;
            if (pending || !lnew) nC1 = nC1 + 1;
            cnt = 0;
        end
        if (mvld) begin
            nmean = nmean + 1;
            if (maddr != cnt[3:0]) nC3 = nC3 + 1;
            if (pending) nC4 = nC4 + 1;
            cnt = cnt + 1;
        end
        if (wr) begin
            nwr = nwr + 1;
            if (cnt != win) nC2 = nC2 + 1;
        end
    end

    final if (nstart > 0) begin
        $display("LEAN-MON chpool: segments=%0d means=%0d beats-written=%0d | violations C1=%0d C2=%0d C3=%0d C4=%0d",
                 nstart, nmean, nwr, nC1, nC2, nC3, nC4);
        if (nC1 == 0 && nC2 == 0 && nC3 == 0 && nC4 == 0 && nwr == nstart)
             $display("LEAN-MON chpool: PASS");
        else $display("LEAN-MON chpool: FAIL");
    end
endmodule
