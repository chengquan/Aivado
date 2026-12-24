`timescale 1ns/1ps
//=================================================================
// lean_convfp_monitor —— 浮点卷积 ops/conv 的 MAC 出口 FIFO(hs_fifo_cacc_out)的监视器(formal/README.md §2.22)。只读。文件末尾用 bind
//   挂到每一个 conv_top 实例上。结束时打一行,行首 LEAN-MON convfp(这个算子一次都没有出过数就不打)。
//
//   累加器的输出没有 rdy,直接写这个 FIFO(data_in_rdy 没有接),不溢出靠 conv_buf_pace 的信用(初值 TOUT + 1)。
//   信用的定理在 Credit.lean(对任意的信用上限 C 和 FIFO 深度 D):fifo_never_overflows 要求 C ≤ D。
//   conv_top.v 的头注记着一条没验证过的担心:FIFO 深度取自头文件的宏(按全局档位算),信用跟的是本实例的 TOUT。
//
//     F0  FIFO 深度 < 信用上限 TOUT + 1(定理的前提不成立;编译出来就能看,不用等跑);
//     F1  FIFO 里已经有「深度」那么多项的时候又写进一项(溢出:那一项丢了);
//     F2  FIFO 里的项数超过了信用上限(fifo_le_credit 说不会)。
//     另报:FIFO 深度、信用上限、FIFO 里最多几项、写进 / 弹出的项数。
//=================================================================
`include "monitor_paths.vh"   // 层次路径都写在那个文件里:改实例名只改它,本文件不动
module lean_convfp_monitor #(parameter integer DEP = 24, parameter integer TOUT = 8) (
    input clk, input rst_n, input push, input pop
);
    integer cnt = 0, max_cnt = 0, n_push = 0, n_pop = 0, F1 = 0, F2 = 0;
    always @(posedge clk) begin
        if (!rst_n) cnt = 0;
        else begin
            if (push && cnt >= DEP && !pop) F1 = F1 + 1;
            if (push) begin cnt = cnt + 1; n_push = n_push + 1; end
            if (pop)  begin cnt = cnt - 1; n_pop = n_pop + 1; end
            if (cnt > max_cnt) max_cnt = cnt;
            if (cnt > TOUT + 1) F2 = F2 + 1;
        end
    end
    final if (n_push > 0) begin
        $display("LEAN-MON convfp %m: FIFO 深 %0d, 信用上限 %0d, FIFO 里最多 %0d 项, 写进 %0d 弹出 %0d | F0=%0d F1=%0d F2=%0d : %s",
                 DEP, TOUT + 1, max_cnt, n_push, n_pop, (DEP < TOUT + 1) ? 1 : 0, F1, F2,
                 (DEP >= TOUT + 1 && F1 == 0 && F2 == 0) ? "PASS" : "FAIL");
    end
endmodule

//=================================================================
// lean_convfp_reuse_monitor —— reuse(CSR reg25)的监视器(ConvFp.lean 的 cfAck* 一组)。只读,挂到每一个 conv_top 上。
//   一次 op 都没有开过 reuse 就不打。行首 LEAN-MON convfp-reuse。
//     R1  沿用特征图(reg25 bit1 = 1)的 op 进行期间,激活 SRAM 被写了(搬运本该被挡掉);
//     R2  沿用权重(bit0 = 1)的 op 进行期间,权重 SRAM 被写了。
//     op 的起止:reg33 的启动脉冲(这里看 fsm_dat_start)到写回完成(wdma_done)。
//     另报(不算错):op 结束时性能计数用的 DMA 忙标志(common_conv_launch 的 dma_dat_busy / dma_wt_busy)还是 1 的次数。
//       reuse 时 start 在 conv_dma 里被挡掉、没有 done;common_conv_launch 在 reuse 时不置忙标志,所以这两个数应当为 0。
//=================================================================
module lean_convfp_reuse_monitor (
    input clk, input rst_n, input start, input done, input reuse_dat, input reuse_wt,
    input dat_wr, input wt_wr, input dat_working, input wt_working
);
    integer n_dat = 0, n_wt = 0, R1 = 0, R2 = 0, w_dat = 0, w_wt = 0;
    reg busy = 0, rd = 0, rw = 0;
    always @(posedge clk) begin
        if (!rst_n) busy <= 0;
        else begin
            if (start) begin
                busy <= 1; rd <= reuse_dat; rw <= reuse_wt;
                if (reuse_dat) n_dat = n_dat + 1;
                if (reuse_wt)  n_wt = n_wt + 1;
            end
            else if (done) begin
                busy <= 0;
                if (rd && dat_working) w_dat = w_dat + 1;
                if (rw && wt_working)  w_wt = w_wt + 1;
            end
            if (busy && rd && dat_wr) R1 = R1 + 1;
            if (busy && rw && wt_wr)  R2 = R2 + 1;
        end
    end
    final if (n_dat + n_wt > 0) begin
        $display("LEAN-MON convfp-reuse %m: 沿用特征图的 op %0d 个, 沿用权重的 op %0d 个 | R1=%0d R2=%0d | op 结束时 Working 还是 1:特征图 %0d 次, 权重 %0d 次 : %s",
                 n_dat, n_wt, R1, R2, w_dat, w_wt, (R1 == 0 && R2 == 0) ? "PASS" : "FAIL");
    end
endmodule

`ifndef LEAN_CONVFP_NO_BIND
bind conv_top lean_convfp_monitor #(.DEP(CACC_OUT_DEP), .TOUT(TOUT)) u_lean_convfp (
    .clk(clk), .rst_n(rst_n), .push(CACC_dat_out_vld), .pop(credit_vld));
bind conv_top lean_convfp_reuse_monitor u_lean_convfp_reuse (
    .clk(clk), .rst_n(rst_n), .start(fsm_dat_start), .done(Activation_AXI_wdma_done),
    .reuse_dat(dma_dat_reuse), .reuse_wt(dma_wt_reuse), .dat_wr(dma2buf_DAT_wr_en), .wt_wr(dma2buf_WT_wr_en),
    .dat_working(`MP_CONVFP_REL_LAUNCH.dma_dat_busy), .wt_working(`MP_CONVFP_REL_LAUNCH.dma_wt_busy));
`endif
