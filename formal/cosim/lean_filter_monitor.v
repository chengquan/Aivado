`timescale 1ns/1ps
//=================================================================
// lean_filter_monitor —— Filter 算子(ops/filter)的监视器:只读,用层次路径接到被测设计内部。
//   对应的定理在 AivadoFormal/Filter.lean。由 tb_mvm_lean.v 在定义 LEAN_MVM_MON 时例化;
//   有 Filter 的活动时,结束打印一行 LEAN-MON filter: PASS / FAIL。
//
//   S1(一片卷积):
//     F1  两个 fsm 逐拍同步:rd_dat_en = rd_wt_en,读的时候组号相同,两个 credit_cnt 相等
//         (RTL 靠「两份逻辑逐行相同」保证,没有别的机制);
//     W1  带权信用(wc_inv):credit + 已读组数 ≤ 2K + K × 已取走拍数,K = wt_group_num × 16;
//         另外数出「正在读的时候两边不相等」的拍数(应当是 0:那个拿常数 2 比的写法只在不读时起作用);
//     W2  结果 FIFO fifo_in 不溢出:往里写的那一拍它不满(wc_fifo_le;它的 data_in_rdy 没有接);
//     V1  filter_s1_cal 用来当 MAC 输出 valid 的那条延时链,与 MAC 自己的 vld_o(悬空着)逐拍相同
//         (RTL 注释里写的是「假定相同」)。
//   S2(挑滑窗、写索引):
//     O2  索引 FIFO 不溢出(没有信用,靠「最多 390 个滑窗」小于容量);
//     P1  这一次推进索引 FIFO 的拍数 = ⌈命中数 / 16⌉(pk_pushed_fixed;⌊命中数 / 16⌋ + 1 在命中数是 16 的整数倍时多推 1 拍);
//     P2  每次 S2 开始和结束时索引 FIFO 都是空的(否则残留的那一拍记在 pk_residue)。
//   要报告的现象(不算监视器的违例,是 RTL 的行为):
//     R1  S2 结束时索引 FIFO 里还剩几拍(每次 S2 记一次,报最大值和「不为 0」的次数);
//     R2  S2 结束 4 拍之后 u_s2_wdma(common_dma_wr)的 busy 还是 1 的次数(命中数为 0 时它被启动却没有事做);
//     R3  S1 启动时 filter_s1_cal 的打包计数 Tout_cnt 不为 0 的次数(上一片的输出点数不是 16 的整数倍)。
//=================================================================
`include "monitor_paths.vh"   // 层次路径都写在那个文件里:改实例名只改它,本文件不动
module lean_filter_monitor (input clk, input rst_n);
`define FLT `MP_FILTER
`define FS1 `MP_FILTER_S1
`define FS2 `MP_FILTER_S2
    // 一拍几个 FP16:跟着全局的档位宏(写死 16 的话换档时 R1 / P1 的判据不对)
`ifdef TOUT_T32
    localparam integer T = 32;
`elsif TOUT_T16
    localparam integer T = 16;
`else
    localparam integer T = 8;
`endif

    wire        s1_start  = `FS1.start;
    wire        fsm_start = `FS1.dat_fsm_start;
    wire        d_work    = `MP_FILTER_S1_DAT_FSM.working;
    wire        d_en      = `FS1.rd_dat_en;
    wire [8:0]  d_addr    = `FS1.rd_dat_addr;
    wire        w_en      = `FS1.rd_wt_en;
    wire [2:0]  w_addr    = `FS1.rd_wt_addr;
    wire [31:0] d_credit  = `MP_FILTER_S1_DAT_FSM.credit_cnt;
    wire [31:0] w_credit  = `MP_FILTER_S1_WT_FSM.credit_cnt;
    wire        pop1      = `FS1.credit_vld;
    wire        push1     = `FS1.cal_dat_out_vld;
    wire        rdy1      = `MP_FILTER_S1_FIFO_IN.data_in_rdy;
    wire [31:0] G         = `FS1.wt_group_num;
    wire        vld_chain = `MP_FILTER_S1_CAL.mac_out_vld;
    wire        vld_own   = `MP_FILTER_S1_ACC0.vld_o;
    wire [7:0]  tout_cnt  = `MP_FILTER_S1_CAL.Tout_cnt;

    wire        s2_start  = `FS2.start;
    wire        s2_done   = `FS2.done;
    wire        push2     = `FS2.out_index_vld;
    wire        rdy2      = `MP_FILTER_S2_FIFO.data_in_rdy;
    wire        pop2      = `FS2.dat2wdma_vld & `FS2.dat2wdma_rdy;
    wire [31:0] hit_num   = `FS2.hit_num;
    wire        wd_work   = `MP_FILTER_S2_WDMA.busy;

    integer K, R = 0, Dq = 0, armed = 0, occ1 = 0, occ2 = 0, occ2_start = 0, s2_push = 0, chk = 0;
    integer nF1 = 0, nW1 = 0, nW1ne = 0, nW2 = 0, nV1 = 0, nO2 = 0, nP1 = 0, nP2 = 0;
    integer n_s1 = 0, n_s2 = 0, n_rd = 0, n_push1 = 0, n_push2 = 0, n_blocked = 0, n_vld = 0;
    integer max_occ1 = 0, max_occ2 = 0, max_left = 0, n_res = 0, n_stuck = 0, n_tout_nz = 0, hits_mult = 0;

    always @(posedge clk) if (rst_n) begin
        // ---- S1 ----
        if (s1_start) begin
            n_s1 = n_s1 + 1;
            if (tout_cnt != 0) n_tout_nz = n_tout_nz + 1;
        end
        if (d_en !== w_en || (d_en && d_addr[2:0] !== w_addr) || d_credit !== w_credit) nF1 = nF1 + 1;
        if (vld_chain !== vld_own) nV1 = nV1 + 1;
        if (vld_chain) n_vld = n_vld + 1;
        // credit 寄存器此刻的值对应「到上一拍为止」的读 / 取走次数,所以先比、再记这一拍的
        if (armed) begin
            if (d_credit + R > 2 * K + K * Dq) nW1 = nW1 + 1;
            if (d_work && (d_credit + R != 2 * K + K * Dq)) nW1ne = nW1ne + 1;
        end
        if (d_work && d_credit == 0) n_blocked = n_blocked + 1;
        if (fsm_start) begin
            armed = 1; R = 0; Dq = 0; K = G * T;      // 这一拍 credit 被重装成 2K;K 在这里记下(两片之间软件会改写 reg12)
        end else begin
            if (d_en) begin R = R + 1; n_rd = n_rd + 1; end
            if (pop1) Dq = Dq + 1;
        end
        if (push1) begin
            n_push1 = n_push1 + 1;
            if (!rdy1) nW2 = nW2 + 1;
        end
        occ1 = occ1 + (push1 ? 1 : 0) - (pop1 ? 1 : 0);
        if (occ1 > max_occ1) max_occ1 = occ1;
        // ---- S2 ----
        if (s2_start) begin
            n_s2 = n_s2 + 1;
            occ2_start = occ2; s2_push = 0;
        end
        if (push2) begin
            s2_push = s2_push + 1; n_push2 = n_push2 + 1;
            if (!rdy2) nO2 = nO2 + 1;
        end
        occ2 = occ2 + (push2 ? 1 : 0) - (pop2 ? 1 : 0);
        if (occ2 > max_occ2) max_occ2 = occ2;
        if (s2_done) begin
            if (s2_push != (hit_num + T - 1) / T) nP1 = nP1 + 1;
            if (occ2 != 0 || occ2_start != 0) nP2 = nP2 + 1;
            if (hit_num % T == 0) hits_mult = hits_mult + 1;
            if (occ2 != 0) n_res = n_res + 1;
            if (occ2 > max_left) max_left = occ2;
            chk = 4;
        end else if (chk > 0) begin
            chk = chk - 1;
            if (chk == 0 && wd_work) n_stuck = n_stuck + 1;
        end
    end

    final if (n_s1 + n_s2 > 0) begin
        $display("LEAN-MON filter: S1 runs=%0d reads=%0d beats-out=%0d | fifo_in max=%0d (depth 2) | blocked-by-credit=%0d cycles | S2 runs=%0d pushes=%0d | index fifo max=%0d (depth 32)",
                 n_s1, n_rd, n_push1, max_occ1, n_blocked, n_s2, n_push2, max_occ2);
        $display("LEAN-MON filter F1=%0d W1=%0d (credit+R != 2K+K*Dq while reading: %0d) W2=%0d V1=%0d (of %0d valid) O2=%0d P1=%0d P2=%0d",
                 nF1, nW1, nW1ne, nW2, nV1, n_vld, nO2, nP1, nP2);
        $display("LEAN-MON filter R1: S2 runs ending with beats left in the index fifo: %0d of %0d (max left %0d; runs with hits %% 16 == 0: %0d) | R2: wdma_working stuck after S2: %0d | R3: S1 starts with Tout_cnt != 0: %0d",
                 n_res, n_s2, max_left, hits_mult, n_stuck, n_tout_nz);
        if (nF1 == 0 && nW1 == 0 && nW2 == 0 && nV1 == 0 && nO2 == 0 && nP1 == 0 && nP2 == 0)
             $display("LEAN-MON filter: PASS");
        else $display("LEAN-MON filter: FAIL");
    end
endmodule
