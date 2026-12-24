`timescale 1ns/1ps
//=================================================================
// lean_mx_monitor —— GEMM 的 MX 档(ops/mx,外壳 mx_shell)的监视器(MxFlow.lean;formal/README.md §2.21)。只读。
//   文件末尾用 bind 挂到每一个 mx_shell 实例上,各层的信号按 monitor_paths.vh 的 MP_MX_REL_* 找过去。
//   对应 formal/AivadoFormal/MxFlow.lean(握手)和 Mx.lean(位宽)。结束时打一行,行首 LEAN-MON mx。
//
//     O1  输出 FIFO 满(4 拍)的时候又压进一拍(溢出;RTL 自己不查这个);O2 FIFO 里超过 3 拍(mxo_cnt_le_3 说最多 3 拍);
//     T1  T_max 的 FIFO 空的时候弹;T2 满 8 项的时候压;
//     T3  数据拍取 T_max 算移位量的那一拍,它要的那一项还没有写进去(mxt_entry_ready);T4 FIFO 里超过 2 项(mxt_occupancy);
//     N1  移位量是负的(T_max 比这一块的 T 小);
//     A1  数据拍读激活缓存 abuf 的某一格时,这一格还没有被【这个 token】的量化写过(读到上一个 token 的或者没初始化的;
//         写和读同一拍也算 —— 同一拍读到的是旧值;mxa_write_before_read);
//     A2  缩放拍读激活的缩放表时,那一块的缩放还没有被这个 token 写过;
//         阵列多行(ROWS > 1)时 A1 / A2 对组里每个 token 各查一遍它自己那一行(第 r 行要是组里第 r 个 token 写的)。
//     B1  数据拍读 tbuf(这一行各块的 T)时,那一格不是这一行的缩放拍写的;
//     C1  done 的时候:读请求申请的拍数 ≠ 收下的读响应拍数;C2 写回的数据拍数 ≠ 压进输出 FIFO 的拍数;
//     W1  累加器(每行)的绝对值到了 2^44(mxAcc_abs 说 K ≤ 8192 时不超过 2^43)。
//     另报:两个 FIFO 里最多几项、累加器最多用到几位、因为信用不够(输出 FIFO 里多于 2 拍)而没有收权重拍的拍数。
//   判据:上面各项全是 0 时 PASS。
//=================================================================
module lean_mx_monitor #(
    parameter ROWS = 1  // 阵列行数(bind 时取 mx_shell 的 ROWS)
) (
    input clk, input rst_n,
    input go, input done, input busy,
    input pk_push, input of_pop, input [2:0] of_cnt, input credit_ok,
    input tm_push, input tm_pop, input [3:0] tm_wp, input [3:0] tm_rp, input use_v, input pre_neg,
    input wt_hs, input is_scl, input cn_hs, input rd_resp_vld, input in_wt, input [15:0] cn_tok, input [7:0] cn_r, input [19:0] row,
    input c_fmt, input [8:0] nblk, input [2:0] sc_s, input dj0, input [6:0] ab_raddr,
    input ab_we, input [7:0] ab_wslot, input [6:0] ab_waddr, input [1:0] ab_wq,
    input sa_we, input [7:0] sa_wslot, input [7:0] ablk,
    input ts1_v, input ts1_p, input [2:0] ts1_s, input d1_v, input d1_p, input [7:0] d1_blk,
    input rq_hs, input [7:0] rq_len, input w_dat_hs,
    input ac_last, input [48*ROWS-1:0] acc
);
    integer O1 = 0, O2 = 0, T1 = 0, T2 = 0, T3 = 0, T4 = 0, N1 = 0, A1 = 0, A2 = 0, B1 = 0, C1 = 0, C2 = 0, W1 = 0;
    integer max_of = 0, max_tm = 0, max_bits = 0, n_blocked = 0, n_calls = 0, n_wt = 0, n_out = 0, n_next = 0;
    integer rq_beats = 0, cn_beats = 0, n_push = 0, n_wdat = 0, first_t = -1, cyc = 0;
    integer ab_tok [0:4*ROWS-1][0:127];  // 第 r 行第 q 个 1/4 行([4r+q])的这一格最后一次是哪个 token(+1)写的;0 = 没写过
    integer sa_tok [0:256*ROWS-1];        // 第 r 行第 b 块([256r+b])的缩放
    integer tb_row [0:15];            // tbuf 的这一格最后一次是哪一行({token, 行} + 1)写的
    integer p_rowid = 0;              // 上一拍收下的那个权重拍属于哪一行
    integer i, q, r, tmn, bits;
    wire [15:0] grp_t0 = cn_tok - {8'd0, cn_r};  // 这一组的第一个 token(组内 cn_tok 和 cn_r 一起加,差不变)
    reg signed [47:0] aabs;
    task hit(inout integer z); begin z = z + 1; if (first_t < 0) first_t = cyc; end endtask
    initial begin
        for (q = 0; q < 4*ROWS; q = q + 1) for (i = 0; i < 128; i = i + 1) ab_tok[q][i] = 0;
        for (i = 0; i < 256*ROWS; i = i + 1) sa_tok[i] = 0;
        for (i = 0; i < 16; i = i + 1) tb_row[i] = 0;
    end

    always @(posedge clk) if (rst_n) begin
        cyc = cyc + 1;
        if (go) begin
            n_calls = n_calls + 1; rq_beats = 0; cn_beats = 0; n_push = 0; n_wdat = 0;
            for (q = 0; q < 4*ROWS; q = q + 1) for (i = 0; i < 128; i = i + 1) ab_tok[q][i] = 0;
            for (i = 0; i < 256*ROWS; i = i + 1) sa_tok[i] = 0;
            for (i = 0; i < 16; i = i + 1) tb_row[i] = 0;
        end
        // ---- 输出 FIFO ----
        if (pk_push && of_cnt == 3'd4) hit(O1);
        if (of_cnt > 3'd3) hit(O2);
        if (of_cnt > max_of) max_of = of_cnt;
        if (pk_push) begin n_push = n_push + 1; n_out = n_out + 1; end
        if (w_dat_hs) n_wdat = n_wdat + 1;
        if (in_wt && rd_resp_vld && !credit_ok) n_blocked = n_blocked + 1;
        // ---- T_max 的 FIFO ----
        tmn = (tm_wp - tm_rp) & 15;
        if (tm_pop && tmn == 0) hit(T1);
        if (tm_push && tmn == 8) hit(T2);
        if (use_v && (tmn < (tm_pop ? 2 : 1))) hit(T3);
        if (use_v && tm_pop) n_next = n_next + 1;          // 取「下一项」的次数(mxt_next_unreachable:当前的流格式下是 0)
        if (tmn > 2) hit(T4);
        if (tmn > max_tm) max_tm = tmn;
        if (pre_neg) hit(N1);
        // ---- 先读后写的核对:先按这一拍开始时的影子查「读」,再记这一拍的「写」----
        //   权重阶段 cn_tok 是组里最后一个 token、cn_r 是它的行号,所以组里第 r 个 token 是 grp_t0 + r(r = 0..cn_r)
        if (wt_hs && !is_scl) begin
            n_wt = n_wt + 1;
            for (r = 0; r <= cn_r; r = r + 1)
                for (q = 0; q < 4; q = q + 1)
                    if (!c_fmt || ((q >> 1) == dj0))
                        if (ab_tok[4*r+q][ab_raddr] != grp_t0 + r + 1) hit(A1);
        end
        if (wt_hs && is_scl)
            for (r = 0; r <= cn_r; r = r + 1)
                for (i = 0; i < 32; i = i + 1)
                    if ({sc_s, i[4:0]} < nblk && sa_tok[256*r + {sc_s, i[4:0]}] != grp_t0 + r + 1) hit(A2);
        if (d1_v && tb_row[{d1_p, d1_blk[7:5]}] != p_rowid) hit(B1);
        //   写:token 号按写的那一行算(元素写比 act_done 晚一拍,那时 cn_tok / cn_r 可能已经换到组里下一个 token)
        if (ab_we) ab_tok[4*ab_wslot + ab_wq][ab_waddr] = grp_t0 + ab_wslot + 1;
        if (sa_we) sa_tok[256*sa_wslot + ablk] = grp_t0 + sa_wslot + 1;
        if (ts1_v) tb_row[{ts1_p, ts1_s}] = p_rowid;
        if (wt_hs) p_rowid = {cn_tok[10:0], row} + 1;
        // ---- 计数 ----
        if (rq_hs) rq_beats = rq_beats + rq_len;
        if (cn_hs) cn_beats = cn_beats + 1;
        if (done) begin
            if (rq_beats != cn_beats) hit(C1);
            if (n_push != n_wdat) hit(C2);
        end
        // ---- 累加器 ----
        if (ac_last)
            for (r = 0; r < ROWS; r = r + 1) begin
                aabs = acc[48*r+47] ? -$signed(acc[48*r +: 48]) : $signed(acc[48*r +: 48]);
                bits = 0;
                for (i = 0; i < 48; i = i + 1) if (aabs[i]) bits = i + 1;
                if (bits > max_bits) max_bits = bits;
                if (bits > 44) hit(W1);
            end
    end

    final if (n_calls > 0) begin
        $display("LEAN-MON mx %m: 调用 %0d 次, 数据拍 %0d, 输出拍 %0d | 输出 FIFO 最多 %0d 拍, 信用挡住 %0d 拍 | T_max FIFO 最多 %0d 项, 取下一项 %0d 次 | 累加器最多 %0d 位 | O1=%0d O2=%0d T1=%0d T2=%0d T3=%0d T4=%0d N1=%0d A1=%0d A2=%0d B1=%0d C1=%0d C2=%0d W1=%0d : %s",
                 n_calls, n_wt, n_out, max_of, n_blocked, max_tm, n_next, max_bits, O1, O2, T1, T2, T3, T4, N1, A1, A2, B1, C1, C2, W1,
                 (O1 + O2 + T1 + T2 + T3 + T4 + N1 + A1 + A2 + B1 + C1 + C2 + W1 == 0) ? "PASS" : "FAIL");
        if (first_t >= 0) $display("LEAN-MON mx %m   第一次违例在复位之后第 %0d 拍", first_t);
    end
endmodule

`ifndef LEAN_MX_NO_BIND
`include "monitor_paths.vh"   // 层次路径都写在那个文件里:改实例名只改它,本文件不动
bind mx_shell lean_mx_monitor #(.ROWS(ROWS)) u_lean_mx (
    .clk(clk), .rst_n(rst_n), .go(`MP_MX_REL_FSM.go), .done(`MP_MX_REL_FSM.done), .busy(`MP_MX_REL_FSM.busy),
    .pk_push(`MP_MX_REL_POST.pk_push), .of_pop(`MP_MX_REL_POST.of_pop), .of_cnt(`MP_MX_REL_POST.of_cnt), .credit_ok(`MP_MX_REL_POST.credit_ok),
    .tm_push(`MP_MX_REL_SCALE.tm_push), .tm_pop(`MP_MX_REL_SCALE.tm_pop), .tm_wp(`MP_MX_REL_SCALE.tm_wp), .tm_rp(`MP_MX_REL_SCALE.tm_rp),
    .use_v(`MP_MX_REL_MAC.sb_v[3]),  // 旁带第 DL-2 级(DL = 5):取 T_max 算移位量的那一拍
    .pre_neg(`MP_MX_REL_MAC.shift_neg),
    .wt_hs(`MP_MX_REL_DMA_RD.wt_hs), .is_scl(`MP_MX_REL_FSM.is_scl), .cn_hs(`MP_MX_REL_DMA_RD.cn_hs), .rd_resp_vld(`MP_MX_REL_DMA_RD.rd_resp_vld),
    .in_wt(`MP_MX_REL_FSM.phase_wt), .cn_tok(`MP_MX_REL_FSM.cn_tok), .cn_r(`MP_MX_REL_FSM.cn_r), .row(`MP_MX_REL_FSM.row),
    .c_fmt(`MP_MX_REL_FSM.cfg_fmt), .nblk(`MP_MX_REL_FSM.nblk), .sc_s(`MP_MX_REL_FSM.scl_idx), .dj0(`MP_MX_REL_FSM.dat_idx[0]),
    .ab_raddr(`MP_MX_REL_MAC.ab_raddr),
    .ab_we(`MP_MX_REL_QUANT.ab_we), .ab_wslot(`MP_MX_REL_QUANT.ab_wslot), .ab_waddr(`MP_MX_REL_QUANT.ab_waddr), .ab_wq(`MP_MX_REL_QUANT.ab_wq),
    .sa_we(`MP_MX_REL_QUANT.sa_we), .sa_wslot(`MP_MX_REL_QUANT.sa_wslot), .ablk(`MP_MX_REL_QUANT.ablk),
    .ts1_v(`MP_MX_REL_SCALE.ts1_v), .ts1_p(`MP_MX_REL_SCALE.ts1_p), .ts1_s(`MP_MX_REL_SCALE.ts1_s),
    .d1_v(`MP_MX_REL_MAC.d1_v), .d1_p(`MP_MX_REL_MAC.d1_p), .d1_blk(`MP_MX_REL_MAC.d1_blk),
    .rq_hs(`MP_MX_REL_DMA_RD.rq_hs), .rq_len(`MP_MX_REL_DMA_RD.rq_len), .w_dat_hs(`MP_MX_REL_POST.of_pop),
    .ac_last(`MP_MX_REL_MAC.row_vld), .acc(`MP_MX_REL_MAC.row_acc)
);
`endif
