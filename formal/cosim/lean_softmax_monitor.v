`timescale 1ns/1ps
//=================================================================
// lean_softmax_monitor —— Softmax 算子(ops/softmax)的信用监视器:只读,用层次路径接到被测设计内部。
//   Softmax 没有片上缓存和权重,握手只有一处:第 2 趟(归一化)的输出 FIFO 不接 data_in_rdy,靠信用保证不溢出。
//   信用数 = FIFO 深度 = Softmax_delay(5);每趟开始(rdma_start)重装一次,只在第 2 趟扣。
//   对应的定理:AivadoFormal/Credit.lean(深度 ≥ 信用数就不溢出;这里深度正好等于信用数,是那个界的边上)、
//   Mvm.lean 的 creditRunI_eq(重装时安静 ⇒ 与不重装相同)。
//   由 tb_mvm_lean.v 在定义 LEAN_MVM_MON 时例化;有 Softmax 的活动时,结束打印一行 LEAN-MON softmax: PASS / FAIL。
//
//     S1  credit_cnt + 在途 + FIFO 里的 = 5(每拍);
//     S2  输出到达 FIFO 入口时 FIFO 里不到 5 项;
//     S3  FIFO 出队那一拍 credit_cnt ≠ 5;
//     S4  从「扣信用的那一拍」到「输出进 FIFO」的拍数恒定;
//     SQ  每次重装(三趟各一次)时:没有在途的拍、FIFO 空、这一拍没有扣信用。
//=================================================================
`include "monitor_paths.vh"   // 层次路径都写在那个文件里:改实例名只改它,本文件不动
module lean_softmax_monitor (input clk, input rst_n);
`define SMT `MP_SOFTMAX
    localparam integer C = 5;       // Softmax_delay:信用数,也是 FIFO 深度

    wire        start  = `MP_SOFTMAX_DAT2BUF.start;
    wire [31:0] credit = `MP_SOFTMAX_DAT2BUF.credit_cnt;
    wire        dec    = `MP_SOFTMAX_DAT2BUF.credit_cnt_decrease;
    wire        st2    = `MP_SOFTMAX_DAT2BUF.stage2_working;
    wire        pop    = `SMT.credit_vld;
    wire        push   = `SMT.softmax_dat_out_vld;
    wire        want   = `MP_SOFTMAX_DAT2BUF.rd_resp_vld;

    integer infl = 0, fifo = 0, cyc = 0, t;
    integer nS1 = 0, nS2 = 0, nS3 = 0, nSQ = 0;
    integer nstart = 0, ndec = 0, npush = 0, npop = 0;
    integer max_fifo = 0, min_credit = 99, max_infl = 0, blocked = 0;
    integer lat_min = 9999, lat_max = -1;
    integer qg [0:63]; integer qg_h = 0, qg_t = 0;

    always @(posedge clk) if (rst_n) begin
        cyc <= cyc + 1;
        if (credit + infl + fifo != C) begin
            nS1 = nS1 + 1;
            if (nS1 <= 3) $display("LEAN-MON softmax S1 @%0d: credit=%0d inflight=%0d fifo=%0d", cyc, credit, infl, fifo);
        end
        if (start) begin
            nstart = nstart + 1;
            if (infl != 0 || fifo != 0 || dec) begin
                nSQ = nSQ + 1;
                if (nSQ <= 3) $display("LEAN-MON softmax SQ @%0d: reload with inflight=%0d fifo=%0d dec=%0d", cyc, infl, fifo, dec);
            end
        end
        if (push && fifo >= C) nS2 = nS2 + 1;
        if (pop && credit == C) nS3 = nS3 + 1;
        if (dec) begin ndec = ndec + 1; qg[qg_t % 64] = cyc; qg_t = qg_t + 1; end
        if (push) begin
            npush = npush + 1;
            if (qg_h == qg_t) nS1 = nS1 + 1;
            else begin
                t = cyc - qg[qg_h % 64]; qg_h = qg_h + 1;
                if (t < lat_min) lat_min = t;
                if (t > lat_max) lat_max = t;
            end
        end
        if (pop) npop = npop + 1;
        if (st2 && want && credit == 0) blocked = blocked + 1;
        infl = infl + (dec ? 1 : 0) - (push ? 1 : 0);
        fifo = fifo + (push ? 1 : 0) - (pop ? 1 : 0);
        if (fifo > max_fifo) max_fifo = fifo;
        if (infl > max_infl) max_infl = infl;
        if (credit < min_credit) min_credit = credit;
    end

    final if (nstart > 0) begin
        $display("LEAN-MON softmax: reloads=%0d grants=%0d pushes=%0d pops=%0d | C=D=%0d | max fifo=%0d max inflight=%0d min credit=%0d blocked-by-credit beats=%0d | grant->fifo %0d..%0d",
                 nstart, ndec, npush, npop, C, max_fifo, max_infl, min_credit, blocked, lat_min, lat_max);
        $display("LEAN-MON softmax: violations S1=%0d S2=%0d S3=%0d S4=%0d SQ=%0d",
                 nS1, nS2, nS3, (lat_min != lat_max && npush > 0) ? 1 : 0, nSQ);
        if (nS1 == 0 && nS2 == 0 && nS3 == 0 && nSQ == 0 && (lat_min == lat_max) && npush > 0 && npush == ndec)
            $display("LEAN-MON softmax: PASS");
        else
            $display("LEAN-MON softmax: FAIL");
    end
endmodule
