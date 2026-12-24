`timescale 1ns/1ps
//=================================================================
// lean_mvm_monitor —— 矩阵乘算子(ops/gemm)的握手监视器:只读,用层次路径接到被测设计内部,
//   把 Lean 模型里的量(在途拍数、FIFO 里的项数、权重 tile 和激活遍的序号)跟着真信号算出来,每一拍核对。
//   对应的定理:AivadoFormal/Credit.lean(守恒、不溢出)、Mvm.lean(creditRunI_eq:重装时安静 ⇒ 与不重装相同)、
//   WtSwitch.lean(pairing_correct:每一拍激活乘的是它那一遍的权重)。
//   由 tb_mvm_lean.v 在定义 LEAN_MVM_MON 时例化;结束时打印一行 LEAN-MON mvm: PASS / FAIL。
//
//   A 组(信用):
//     A1  credit_cnt + 在途 + FIFO 里的 = 信用总数(每拍);
//     A2  输出到达 FIFO 入口时 FIFO 不满;
//     A3  FIFO 出队那一拍 credit_cnt ≠ 信用总数;
//     A4  从「扣信用的读握手」到「输出进 FIFO」的拍数恒定;
//     Q1  每次 start(= buf_init,重装信用)时:没有在途的拍、FIFO 空、这一拍没有扣信用的读握手。
//   B 组(权重和激活的配对):
//     B1  权重读、激活读从握手到进阵列的拍数各自恒定,而且相等;
//     B3  两个 2 位计数器(gemm_buf_pace 的 wt_blk_ahead、阵列的 wt_load_cnt)不到 3;
//     B4  每一拍激活进阵列的那个沿之后,生效级 wt_reg2 里装的是第 k 块 tile,k = 这一拍激活所在的遍的序号
//         (两个读循环都是「n 组 → m 块 → k 组」的次序,所以第 k 遍用第 k 块)。
//   C 组(读循环的次序和地址,对 GemmSched.lean)见文件末尾那段。
//   没有核对的:第 n 列组的权重晚 n 拍换入那一层(wt_to_mac);tile 里每一行的内容。
//=================================================================
`include "monitor_paths.vh"   // 层次路径都写在那个文件里:改实例名只改它,本文件不动
module lean_mvm_monitor (input clk, input rst_n);
`define MT `MP_GEMM
`define MS `MP_GEMM_BUF_PACE
`define MC `MP_GEMM_SYS_CTRL

    // 跟着全局的档位宏(写死 Tout16 的 17 / 28 的话换档时 A1 全报)
    //   C = S_FSM_CREDIT_NUM = TOUT + 1;D = S_CACC_OUT_DEP = C + 阵列延迟 (log2 TOUT + 2 + DSP + 2) + 累加延迟 = TOUT + log2 TOUT + 8
`ifdef TOUT_T32
    localparam integer C = 33;
    localparam integer D = 45;
`elsif TOUT_T16
    localparam integer C = 17;
    localparam integer D = 28;
`else
    localparam integer C = 9;
    localparam integer D = 19;
`endif

    wire        start    = `MT.start;
    wire [7:0]  credit   = `MS.credit_cnt;
    wire        dec      = `MS.credit_cnt_decrease;
    wire        pop      = `MT.credit_vld;
    wire        push     = `MT.gelu_out_vld;
    wire [1:0]  ahead    = `MS.wt_blk_ahead;
    wire        hs_dat   = `MS.rd_dat_vld & `MS.rd_dat_rdy;
    wire        hs_wt    = `MP_GEMM_BUF_WT_ACK.rd_wt_vld & `MP_GEMM_BUF_WT_ACK.rd_wt_rdy;
    wire        m_dat    = `MC.dat_vld;
    wire        m_start  = `MC.pass_first;
    wire        m_wt     = `MC.wt_vld;
    wire        m_new    = `MC.wt_load_new;
    wire        m_ld2    = `MC.wt_load_reg2;
    wire [1:0]  loadcnt  = `MC.wt_load_cnt;

    integer infl = 0, fifo = 0;
    integer nA1 = 0, nA2 = 0, nA3 = 0, nQ1 = 0, nB1 = 0, nB3 = 0, nB4 = 0;
    integer nstart = 0, ndec = 0, npush = 0, npop = 0, ndat = 0, nwt = 0;
    integer max_fifo = 0, min_credit = 99, max_infl = 0, blocked = 0;
    integer lat_min = 9999, lat_max = -1;        // 扣信用 → 进 FIFO
    integer ld_min = 9999, ld_max = -1;          // 激活读握手 → 进阵列
    integer lw_min = 9999, lw_max = -1;          // 权重读握手 → 进阵列
    integer cyc = 0;

    // 三个时间戳队列(握手的那一拍),深度够用即可
    integer qg [0:255]; integer qg_h = 0, qg_t = 0;
    integer qd [0:255]; integer qd_h = 0, qd_t = 0;
    integer qw [0:255]; integer qw_h = 0, qw_t = 0;

    // 配对:tile 和遍的序号(从复位起一直累计)
    integer tilecnt = 0;      // 已经开始到达的 tile 数
    integer reg2_tile = -1;   // wt_reg2 里是第几块 tile
    integer passcnt = 0;      // 已经开始的遍数
    integer t;

    always @(posedge clk) if (rst_n) begin
        cyc <= cyc + 1;
        // ---- A 组 ----
        if (credit + infl + fifo != C) begin
            nA1 = nA1 + 1;
            if (nA1 <= 3) $display("LEAN-MON mvm A1 @%0d: credit=%0d inflight=%0d fifo=%0d", cyc, credit, infl, fifo);
        end
        if (start) begin
            nstart = nstart + 1;
            if (infl != 0 || fifo != 0 || dec) begin
                nQ1 = nQ1 + 1;
                if (nQ1 <= 3) $display("LEAN-MON mvm Q1 @%0d: start with inflight=%0d fifo=%0d dec=%0d", cyc, infl, fifo, dec);
            end
        end
        if (push && fifo >= D) nA2 = nA2 + 1;
        if (pop && credit == C) nA3 = nA3 + 1;
        if (dec) begin ndec = ndec + 1; qg[qg_t % 256] = cyc; qg_t = qg_t + 1; end
        if (push) begin
            npush = npush + 1;
            if (qg_h == qg_t) nA1 = nA1 + 1;     // 没有放行过却来了输出
            else begin
                t = cyc - qg[qg_h % 256]; qg_h = qg_h + 1;
                if (t < lat_min) lat_min = t;
                if (t > lat_max) lat_max = t;
            end
        end
        if (pop) npop = npop + 1;
        if (`MS.rd_dat_vld && !`MS.rd_dat_rdy && credit == 0) blocked = blocked + 1;
        infl = infl + (dec ? 1 : 0) - (push ? 1 : 0);
        fifo = fifo + (push ? 1 : 0) - (pop ? 1 : 0);
        if (fifo > max_fifo) max_fifo = fifo;
        if (infl > max_infl) max_infl = infl;
        if (credit < min_credit) min_credit = credit;

        // ---- B 组 ----
        if (ahead == 2'd3 || loadcnt == 2'd3) nB3 = nB3 + 1;
        if (hs_dat) begin qd[qd_t % 256] = cyc; qd_t = qd_t + 1; end
        if (hs_wt)  begin qw[qw_t % 256] = cyc; qw_t = qw_t + 1; end
        if (m_dat) begin
            ndat = ndat + 1;
            if (qd_h == qd_t) nB1 = nB1 + 1;
            else begin
                t = cyc - qd[qd_h % 256]; qd_h = qd_h + 1;
                if (t < ld_min) ld_min = t;
                if (t > ld_max) ld_max = t;
            end
        end
        if (m_wt) begin
            nwt = nwt + 1;
            if (qw_h == qw_t) nB1 = nB1 + 1;
            else begin
                t = cyc - qw[qw_h % 256]; qw_h = qw_h + 1;
                if (t < lw_min) lw_min = t;
                if (t > lw_max) lw_max = t;
            end
        end
        // B4:这个沿之后 wt_reg2 里的 tile 序号,和这一拍激活所在的遍的序号
        if (m_dat) begin
            if ((m_ld2 ? tilecnt - 1 : reg2_tile) != (m_start ? passcnt : passcnt - 1)) begin
                nB4 = nB4 + 1;
                if (nB4 <= 3)
                    $display("LEAN-MON mvm B4 @%0d: wt_reg2 holds tile %0d, activation belongs to pass %0d",
                             cyc, (m_ld2 ? tilecnt - 1 : reg2_tile), (m_start ? passcnt : passcnt - 1));
            end
        end
        if (m_ld2) reg2_tile = tilecnt - 1;          // 搬进 wt_reg2 的是这个沿之前 wt_reg1 里的那一块
        if (m_new) tilecnt = tilecnt + 1;
        if (m_dat && m_start) passcnt = passcnt + 1;
    end

    //=== 硬件 bias(reg15 第 25 位;formal/README.md §4 第二十八轮)===================================
    //   bias 只有一拍,排在权重读的最后面,收下的那一拍(bias_beat_fire)才锁进 bias_reg;计算不等它。
    //   这里数:一次 start 之后、这一拍被收下之前,就已经进了 GELU 单元的输出拍 —— 它们加的是上一次留下的 bias(复位后是 0)。
    //   只在开了 bias 的 op 上数;单独出一行判据 LEAN-MON mvm-bias。
    wire g_in   = `MP_GEMM_GELU.in_vld;
    wire g_ben  = `MP_GEMM_GELU.bias_en;
    wire g_fire = `MP_GEMM_DMA_WT.bias_beat_fire;
    reg  bias_seen = 0;
    integer n_bias_ops = 0, n_bias_fire = 0, n_bias_beats = 0, n_bias_early = 0, n_bias_ops_early = 0, bias_gap_max = 0, t_first_in = -1, t_cyc = 0;
    reg  op_early = 0;
    always @(posedge clk) if (rst_n) begin
        t_cyc = t_cyc + 1;
        if (g_in && g_ben) begin
            n_bias_beats = n_bias_beats + 1;
            if (!bias_seen) begin
                n_bias_early = n_bias_early + 1;
                if (!op_early) begin op_early = 1; n_bias_ops_early = n_bias_ops_early + 1; t_first_in = t_cyc; end
            end
        end
        if (start) begin
            bias_seen = 0; op_early = 0;
            if (g_ben) n_bias_ops = n_bias_ops + 1;
        end else if (g_fire) begin
            bias_seen = 1; n_bias_fire = n_bias_fire + 1;
            if (op_early && t_cyc - t_first_in > bias_gap_max) bias_gap_max = t_cyc - t_first_in;
        end
    end
    final if (n_bias_ops > 0) begin
        $display("LEAN-MON mvm-bias: starts with bias on=%0d, bias beats latched=%0d | output beats into GELU with bias on=%0d, of which before this start's bias beat was latched=%0d (in %0d of the starts; bias came at most %0d cycles after the first such beat)",
                 n_bias_ops, n_bias_fire, n_bias_beats, n_bias_early, n_bias_ops_early, bias_gap_max);
        if (n_bias_early == 0 && n_bias_fire == n_bias_ops) $display("LEAN-MON mvm-bias: PASS");
        else $display("LEAN-MON mvm-bias: FAIL");
    end

    final if (nstart > 0) begin     // 这次仿真里没有矩阵乘的 op(例如只跑 Softmax)时不出判据
        if (ld_min != ld_max || lw_min != lw_max || ld_min != lw_min) nB1 = nB1 + 1;
        $display("LEAN-MON mvm: starts=%0d grants=%0d pushes=%0d pops=%0d act_beats=%0d wt_rows=%0d tiles=%0d passes=%0d",
                 nstart, ndec, npush, npop, ndat, nwt, tilecnt, passcnt);
        $display("LEAN-MON mvm: C=%0d D=%0d | max fifo=%0d max inflight=%0d min credit=%0d blocked-by-credit beats=%0d | grant->fifo %0d..%0d | act read %0d..%0d, wt read %0d..%0d",
                 C, D, max_fifo, max_infl, min_credit, blocked, lat_min, lat_max, ld_min, ld_max, lw_min, lw_max);
        $display("LEAN-MON mvm: violations A1=%0d A2=%0d A3=%0d A4=%0d Q1=%0d B1=%0d B3=%0d B4=%0d",
                 nA1, nA2, nA3, (lat_min != lat_max && npush > 0) ? 1 : 0, nQ1, nB1, nB3, nB4);
        if (nA1 == 0 && nA2 == 0 && nA3 == 0 && nQ1 == 0 && nB1 == 0 && nB3 == 0 && nB4 == 0 &&
            (lat_min == lat_max || npush == 0) && npush > 0 && npush == ndec && tilecnt == passcnt)
            $display("LEAN-MON mvm: PASS");
        else
            $display("LEAN-MON mvm: FAIL");
    end
    // ---- C 组:两个读循环的次序和地址 = GemmSched.lean 的 datStep / wtStep ----
    //   C1  每次激活读握手,RTL 给的 (rd_dat_m, rd_dat_k) = 模型状态的 (mt·T + row, k);
    //   C2  每次权重读握手,RTL 给的 rd_wt_addr = 模型的 (n·K + k)·T + row(wt_addr_eq);
    //   C3  RTL 的两个 done 正好出现在模型的最后一次握手(datLast / wtLast)。
    //   模型在每次 start 回到 dInit / wInit,形状取 RTL 那一拍的 M_rows / M_tiles / K_grps / N_grps。
`define MF_D `MT.u_fsm_dat
`define MF_W `MT.u_fsm_wt
    localparam integer T = C - 1;  // = TOUT
    integer d_row = 0, d_k = 0, d_mt = 0, d_n = 0, d_len;
    integer w_row = 0, w_k = 0, w_mt = 0, w_n = 0, w_s;
    reg     w_pair;
    integer sM, sMt, sK, sN;
    integer nC1 = 0, nC2 = 0, nC3 = 0, n_dhs = 0, n_whs = 0;
    always @(posedge clk) if (rst_n) begin
        sM = `MT.M_rows; sMt = `MT.M_tiles; sK = `MF_D.K_grps; sN = `MF_D.N_grps;
        if (`MT.start) begin
            d_row = 0; d_k = 0; d_mt = 0; d_n = 0;
            w_row = 0; w_k = 0; w_mt = 0; w_n = 0;
        end else begin
            if (`MF_D.rd_dat_vld && `MF_D.rd_dat_rdy) begin
                n_dhs = n_dhs + 1;
                d_len = (d_mt + 1 == sMt) ? ((sM - 1) % T + 1) : T;
                if (`MF_D.rd_dat_m != d_mt * T + d_row || `MF_D.rd_dat_k != d_k) begin
                    nC1 = nC1 + 1;
                    if (nC1 <= 3) $display("LEAN-MON mvm C1 @%0d: RTL (m=%0d,k=%0d), model (m=%0d,k=%0d)",
                                           cyc, `MF_D.rd_dat_m, `MF_D.rd_dat_k, d_mt * T + d_row, d_k);
                end
                if ((`MF_D.done != 0) != (d_row + 1 == d_len && d_k + 1 == sK && d_mt + 1 == sMt && d_n + 1 == sN)) nC3 = nC3 + 1;
                if (d_row + 1 != d_len) d_row = d_row + 1;
                else begin
                    d_row = 0;
                    if (d_k + 1 != sK) d_k = d_k + 1;
                    else begin
                        d_k = 0;
                        if (d_mt + 1 != sMt) d_mt = d_mt + 1;
                        else begin d_mt = 0; d_n = (d_n + 1 == sN) ? 0 : d_n + 1; end
                    end
                end
            end
            if (`MF_W.rd_wt_vld && `MF_W.rd_wt_rdy) begin
                // 宽装载(GEMM_WT_RD_DW = 两行,u_fsm_wt.wide_now):一次握手 = 模型的两步(GemmSched.lean 的 wtSched2_flat:
                //   成对读的地址序列摊平就是 wtSched)。地址查第一步(且行号要是偶数),done 查第二步
                w_pair = (`MF_W.wide_now != 0);
                n_whs = n_whs + 1;
                if (`MF_W.rd_wt_addr != (w_n * sK + w_k) * T + w_row || (w_pair && (w_row % 2) != 0)) begin
                    nC2 = nC2 + 1;
                    if (nC2 <= 3) $display("LEAN-MON mvm C2 @%0d: RTL addr %0d, model %0d%0s", cyc, `MF_W.rd_wt_addr, (w_n * sK + w_k) * T + w_row, w_pair ? " (pair)" : "");
                end
                for (w_s = 0; w_s < (w_pair ? 2 : 1); w_s = w_s + 1) begin
                    if (w_s + 1 == (w_pair ? 2 : 1))
                        if ((`MF_W.done != 0) != (w_row + 1 == T && w_k + 1 == sK && w_mt + 1 == sMt && w_n + 1 == sN)) nC3 = nC3 + 1;
                    if (w_row + 1 != T) w_row = w_row + 1;
                    else begin
                        w_row = 0;
                        if (w_k + 1 != sK) w_k = w_k + 1;
                        else begin
                            w_k = 0;
                            if (w_mt + 1 != sMt) w_mt = w_mt + 1;
                            else begin w_mt = 0; w_n = (w_n + 1 == sN) ? 0 : w_n + 1; end
                        end
                    end
                end
            end
        end
    end
    final if (nstart > 0) begin
        $display("LEAN-MON mvm-sched: act reads=%0d wt reads=%0d | violations C1=%0d C2=%0d C3=%0d", n_dhs, n_whs, nC1, nC2, nC3);
        if (nC1 == 0 && nC2 == 0 && nC3 == 0 && n_dhs > 0 && n_whs > 0) $display("LEAN-MON mvm-sched: PASS");
        else $display("LEAN-MON mvm-sched: FAIL");
    end
endmodule
