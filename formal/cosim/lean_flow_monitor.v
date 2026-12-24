//=================================================================
// lean_flow_monitor —— 在真正的 RTL 仿真里逐拍核对 formal/AivadoFormal/Credit.lean、WtSwitch.lean、ParamAlign.lean 的结论。
//   只读不写:所有端口都是输入,由测试台用层次路径接到 DUT 内部的信号上。
//   被 tb_convint8_pc.v 例化(只在编译时定义了 LEAN_FLOW_MON 才例化)。
//
//   为什么要它:Lean 里的模型是人照着 RTL 写的。这里把模型里的「幽灵量」(在途拍数、每行权重属于第几套、
//   每拍激活属于第几个 tap)在仿真里跟着真信号算出来,每一拍检查定理说的那几件事在真 RTL 上是否成立。
//
//   A. 信用(Credit.lean)
//      A1 守恒        credit_cnt + 在途拍数 + FIFO 里的项数 == C(C = 复位时 credit_cnt 的值)
//      A2 不丢        FIFO 入口有效的那一拍,FIFO 不满(data_in_rdy 没接,满了就是丢)
//      A3 保护不起作用 出队那一拍 credit_cnt != C
//      A4 固定延迟    每一次放行之后恰好 LAT 拍写 FIFO(LAT 是量出来的,要求全程不变)
//   B. 权重 / 激活配对(WtSwitch.lean)
//      B1 两条读通路延迟各自恒定,而且相等(量出来的)
//      B2 到 MAC 的行号、「条内第一个像素」标志,和请求侧发出时一致
//      B3 两个 2 位计数器(wt_group_ahead_cnt、wt_load_cnt)不到 3
//      B4 每一拍激活到达的那个沿之后,生效级 wt_reg2 里这一套的每一行都属于这拍激活的 tap
//   C. 逐通道参数(ParamAlign.lean,只在 pc_mode = 1 时检查)
//      C1 出结果的每一拍到 MAC 入口时,参数表的读索引 = 这一拍自己的组号 × TOUT
//      C2 每一拍到累加模块时,同时到的参数行 = 它到 MAC 入口那一拍读出的那一行(两条延迟线一样长)
//      C3 出结果的每一拍读参数表时,它那一组的行在这次 op 里已经写过
//   仿真结束时打印一行:LEAN-COSIM flow: PASS / FAIL,以及量到的数。
//
//   反向对照(确认监视器真的会报,平时不用):
//     -DLEAN_NEG_PAIR       监视器把 wt_load_reg2 当成晚了一拍(应当报 B4;被测设计不变,数值仍然对)
//=================================================================
module lean_flow_monitor #
(
    parameter TOUT      = 8,             // 输出通道并行度(wt_reg1 的行数)
    parameter LOG2_TOUT = $clog2(TOUT),  // 行号位宽
    parameter ROW_DW    = TOUT * 39      // 参数表一行的位宽 = TOUT × (mult 18 + bias 16 + shift 5)
)
(
    input                 clk,
    input                 rst_n,

    // A. 信用环
    input [15:0]          fifo_depth,   // hs_fifo_cacc_out 的 FIFO_DEPTH(只用来打印)
    input [15:0]          credit_cnt,   // conv_buf_pace.credit_cnt
    input                 grant,        // conv_buf_pace.credit_cnt_decrease:放行了一个会出结果的读
    input                 want_out,     // 激活 FSM 有请求,且这一步会出结果(用来数「被信用卡住」的拍数)
    input                 fifo_push,    // u_hs_fifo_cacc_out.data_in_vld
    input                 fifo_in_rdy,  // u_hs_fifo_cacc_out.data_in_rdy(RTL 里没有接出来的那根)
    input                 fifo_pop,     // credit_vld = FIFO 出队握手

    // B. 请求侧
    input [1:0]           ahead_cnt,    // conv_buf_pace.wt_group_ahead_cnt
    input                 wt_hs,        // 权重读请求握手
    input                 wt_last,      // 这次握手是一套的最后一行(rd_wt_last_comb)
    input [LOG2_TOUT-1:0] wt_row,       // 这次握手读的是组内第几行(conv_fsm_wt 的 tout)
    input                 dat_hs,       // 激活读请求握手
    input                 dat_first,    // 这次握手是一个 tap 的第一个像素(stripe_pix_loop_start_comb)
    input                 dat_last,     // 这次握手是一个 tap 的最后一个像素(rd_stripe_pix_loop_end_comb)

    // B. MAC 侧(conv_core_array)
    input                 mac_wt_vld,   // wt_vld
    input [LOG2_TOUT-1:0] mac_wt_cnt,   // wt_cnt
    input                 mac_dat_vld,  // dat_vld
    input                 mac_start,    // stripe_pix_loop_start
    input                 mac_copy,     // wt_load_reg2
    input [1:0]           wt_load_cnt,  // wt_load_cnt

    // C. 逐通道参数
    input                 pc_mode,      // reg16[7]:1 = 逐通道重量化
    input                 op_start,     // dma_WT_start:一次 op 开始(参数表从这里重新装)
    input [15:0]          dat_grp,      // 激活 FSM 的组号 chout(请求那一拍)
    input                 dat_max,      // 这次请求处在组内最后一个 tap(会出结果),CHinKyKx_max_now_comb
    input [15:0]          rd_base,      // pc_rd_chout_base:参数表读索引(组首通道号)
    input [ROW_DW-1:0]    rd_row,       // conv_buf_param.rd_row:这一拍按 rd_base 读出的行(寄存之前)
    input                 acc_dat_vld,  // conv_core_top.mac2acc_dat_vld:数据到累加模块
    input [ROW_DW-1:0]    acc_row,      // conv_core_top.params_dly:同时到累加模块的参数行
    input                 pw_vld,       // 参数表写使能
    input [15:0]          pw_group      // 写的是第几组
);

// 反向对照 LEAN_NEG_PAIR:监视器看到的 wt_load_reg2 晚一拍
reg  mac_copy_d;
always @(posedge clk) mac_copy_d <= mac_copy;
`ifdef LEAN_NEG_PAIR
wire mac_copy_eff = mac_copy_d;
`else
wire mac_copy_eff = mac_copy;
`endif

localparam QN   = 1024;        // 在途队列的容量(远大于任何一条延迟线)
localparam SETN = 1 << 20;     // 记「每套有几行」的表的大小

integer errors;
integer cyc;

// ---- A 的幽灵量 ----
reg [15:0] C;                  // 复位时的 credit_cnt
integer inflight;              // 已放行、还没写进 FIFO 的拍数
integer occ;                   // FIFO 里的项数
integer lat;                   // 放行 → 写 FIFO 的拍数(-1 = 还没量到)
integer gq [0:QN-1];           // 每次放行的时刻
integer gq_w, gq_r;
integer n_grant, n_push, n_pop, n_blocked, n_want;
integer max_occ, min_credit, max_inflight;

// ---- B 的幽灵量 ----
integer S, T;                  // 请求侧:已经整套请求完的权重套数 / 已经扫完的 tap 数
integer rows_of [0:SETN-1];    // 第 j 套有几行
integer wq_t [0:QN-1], wq_set [0:QN-1], wq_row [0:QN-1];
integer wq_w, wq_r;
integer aq_t [0:QN-1], aq_tap [0:QN-1], aq_first [0:QN-1], aq_grp [0:QN-1], aq_max [0:QN-1];
integer aq_w, aq_r;
integer lw, ld;                // 量到的权重 / 激活读延迟(-1 = 还没量到)
integer g1 [0:TOUT-1];         // wt_reg1[i] 里是第几套的行(-1 = 还没写过)
integer g2 [0:TOUT-1];         // wt_reg2 的第 i 行是第几套的
integer n_copy_new, n_copy_start, n_copy_both, n_ahead2, n_chk;

// ---- C 的幽灵量 ----
reg [ROW_DW-1:0] rq [0:QN-1];  // 每一拍到 MAC 入口时读出的参数行
integer rq_w, rq_r;
reg [1023:0] written;          // 这次 op 里哪些组的参数行已经写过
integer n_c1, n_c1_bad, n_c2, n_c2_bad, n_c3_bad;

integer i, d, wset, wrow, atap, afirst, agrp, amax;

task fail;
    input [8*72-1:0] msg;
    begin
        errors = errors + 1;
        if (errors <= 20) $display("[lean_mon @%0t] FAIL: %0s", $time, msg);
    end
endtask

task clear;
    begin
        errors = 0; cyc = 0;
        inflight = 0; occ = 0; lat = -1; gq_w = 0; gq_r = 0;
        n_grant = 0; n_push = 0; n_pop = 0; n_blocked = 0; n_want = 0;
        max_occ = 0; min_credit = 65535; max_inflight = 0;
        S = 0; T = 0; wq_w = 0; wq_r = 0; aq_w = 0; aq_r = 0; lw = -1; ld = -1;
        n_copy_new = 0; n_copy_start = 0; n_copy_both = 0; n_ahead2 = 0; n_chk = 0;
        rq_w = 0; rq_r = 0; written = 0;
        n_c1 = 0; n_c1_bad = 0; n_c2 = 0; n_c2_bad = 0; n_c3_bad = 0;
        for (i = 0; i < TOUT; i = i + 1) begin g1[i] = -1; g2[i] = -1; end
    end
endtask

initial clear;

always @(posedge clk) begin
    if (!rst_n) begin
        C <= credit_cnt;
    end
    else begin
        cyc = cyc + 1;

        //================ A. 信用 ================
        if (credit_cnt + inflight + occ != C)  fail("A1 credit + inflight + fifo != C");
        if (fifo_push && !fifo_in_rdy)         fail("A2 push into a full FIFO: one beat lost");
        if (fifo_pop && credit_cnt == C)       fail("A3 pop while credit == C");
        if (grant && credit_cnt == 0)          fail("A  grant while credit == 0");
        if (credit_cnt < min_credit) min_credit = credit_cnt;
        if (want_out) n_want = n_want + 1;
        if (want_out && credit_cnt == 0) n_blocked = n_blocked + 1;

        if (fifo_push) begin
            if (gq_r == gq_w) fail("A4 push without a grant");
            else begin
                d = cyc - gq[gq_r % QN];
                gq_r = gq_r + 1;
                if (lat < 0) lat = d;
                else if (d != lat) fail("A4 grant-to-push latency is not constant");
            end
            inflight = inflight - 1;
            occ = occ + 1;
            n_push = n_push + 1;
        end
        if (grant) begin
            gq[gq_w % QN] = cyc;
            gq_w = gq_w + 1;
            inflight = inflight + 1;
            n_grant = n_grant + 1;
        end
        if (fifo_pop) begin
            occ = occ - 1;
            n_pop = n_pop + 1;
        end
        if (occ > max_occ) max_occ = occ;
        if (inflight > max_inflight) max_inflight = inflight;
        if (gq_w - gq_r >= QN) fail("monitor queue overflow (grant)");

        //================ B. 配对 ================
        if (ahead_cnt == 2'd3)   fail("B3 wt_group_ahead_cnt reached 3 (wrapped)");
        if (wt_load_cnt == 2'd3) fail("B3 wt_load_cnt reached 3 (wrapped)");
        if (ahead_cnt == 2'd2) n_ahead2 = n_ahead2 + 1;

        // 到达 MAC 的权重行:对上它是请求侧哪一次握手
        wset = -1; wrow = -1;
        if (mac_wt_vld) begin
            if (wq_r == wq_w) fail("B1 weight row arrives without a request");
            else begin
                d = cyc - wq_t[wq_r % QN]; wset = wq_set[wq_r % QN]; wrow = wq_row[wq_r % QN];
                wq_r = wq_r + 1;
                if (lw < 0) lw = d;
                else if (d != lw) fail("B1 weight read latency is not constant");
                if (wrow != mac_wt_cnt) fail("B2 wt_cnt at MAC differs from the requested row");
            end
        end
        // 到达 MAC 的激活拍
        atap = -1; afirst = 0; agrp = 0; amax = 0;
        if (mac_dat_vld) begin
            if (aq_r == aq_w) fail("B1 activation arrives without a request");
            else begin
                d = cyc - aq_t[aq_r % QN]; atap = aq_tap[aq_r % QN]; afirst = aq_first[aq_r % QN];
                agrp = aq_grp[aq_r % QN]; amax = aq_max[aq_r % QN];
                aq_r = aq_r + 1;
                if (ld < 0) ld = d;
                else if (d != ld) fail("B1 activation read latency is not constant");
                if ((afirst != 0) != mac_start) fail("B2 stripe_pix_loop_start at MAC differs from the request");
            end
        end
        else if (mac_start) fail("B2 stripe_pix_loop_start without dat_vld");

        // 这个沿:wt_reg2 <= wt_reg1(拷的是沿之前的 wt_reg1),wt_reg1[wt_cnt] <= 新到的行
        if (mac_copy_eff) begin
            for (i = 0; i < TOUT; i = i + 1) g2[i] = g1[i];
            if (mac_wt_vld && mac_wt_cnt == 0 && mac_start) n_copy_both = n_copy_both + 1;
            else if (mac_start)                              n_copy_start = n_copy_start + 1;
            else                                             n_copy_new = n_copy_new + 1;
        end
        if (mac_wt_vld && wset >= 0) g1[mac_wt_cnt] = wset;

        // B4:这拍激活锁进 dat_to_mac,下一拍和沿之后的 wt_reg2 相乘
        if (mac_dat_vld && atap >= 0) begin
            n_chk = n_chk + 1;
            if (rows_of[atap % SETN] <= 0) fail("B4 activation arrives before its weight set was fully requested");
            for (i = 0; i < rows_of[atap % SETN]; i = i + 1)
                if (g2[i] != atap) fail("B4 activation multiplied with a row of another weight set");
        end

        //================ C. 逐通道参数 ================
        // 到累加模块的这一拍:参数行应当是它到 MAC 入口时读出的那一行
        if (acc_dat_vld) begin
            if (rq_r == rq_w) fail("C2 beat reaches the accumulator without having entered the MAC");
            else begin
                if (pc_mode) begin
                    n_c2 = n_c2 + 1;
                    if (acc_row !== rq[rq_r % QN]) begin
                        n_c2_bad = n_c2_bad + 1;
                        fail("C2 parameter row at the accumulator is not the row read when the beat entered the MAC");
                    end
                end
                rq_r = rq_r + 1;
            end
        end
        // 到 MAC 入口的这一拍:读索引、这一行写过没有
        if (mac_dat_vld && atap >= 0) begin
            rq[rq_w % QN] = rd_row;
            rq_w = rq_w + 1;
            if (pc_mode && amax != 0) begin
                n_c1 = n_c1 + 1;
                if (rd_base != agrp * TOUT) begin
                    n_c1_bad = n_c1_bad + 1;
                    fail("C1 parameter read index is not the group of this output beat");
                end
                if (!written[agrp % 1024]) begin
                    n_c3_bad = n_c3_bad + 1;
                    fail("C3 parameter row read before it was written in this op");
                end
            end
        end
        // 参数表的写(当拍沿写入,下一拍起可读):放在读检查之后
        if (op_start) written = 0;
        if (pw_vld) written[pw_group % 1024] = 1'b1;
        if (rq_w - rq_r >= QN) fail("monitor queue overflow (param row)");

        // 请求侧:这一拍发出的请求进队列(至少 1 拍之后才到 MAC)
        if (wt_hs) begin
            wq_t[wq_w % QN] = cyc; wq_set[wq_w % QN] = S; wq_row[wq_w % QN] = wt_row;
            wq_w = wq_w + 1;
            if (wt_last) begin rows_of[S % SETN] = wt_row + 1; S = S + 1; end
        end
        if (dat_hs) begin
            aq_t[aq_w % QN] = cyc; aq_tap[aq_w % QN] = T; aq_first[aq_w % QN] = dat_first ? 1 : 0;
            aq_grp[aq_w % QN] = dat_grp; aq_max[aq_w % QN] = dat_max ? 1 : 0;
            aq_w = aq_w + 1;
            if (dat_last) T = T + 1;
        end
        if (wq_w - wq_r >= QN || aq_w - aq_r >= QN) fail("monitor queue overflow (wt / dat)");
    end
end

final begin
    if (lw >= 0 && ld >= 0 && lw != ld) fail("B1 weight and activation read latencies differ");
    if (inflight != 0)                  fail("A  beats still in flight at the end");
    if (S != T)                         fail("B  number of weight sets != number of taps");
    if (n_grant == 0 || n_chk == 0)     fail("monitor saw no traffic");
    $display("[lean_mon] credit: C=%0d fifo_depth=%0d latency=%0d grants=%0d pushes=%0d pops=%0d",
             C, fifo_depth, lat, n_grant, n_push, n_pop);
    $display("[lean_mon] credit: max_fifo_occupancy=%0d max_inflight=%0d min_credit=%0d blocked_by_credit=%0d/%0d cycles=%0d",
             max_occ, max_inflight, min_credit, n_blocked, n_want, cyc);
    $display("[lean_mon] pairing: wt_latency=%0d dat_latency=%0d sets=%0d taps=%0d checked_beats=%0d",
             lw, ld, S, T, n_chk);
    $display("[lean_mon] pairing: copy_by_new_set=%0d copy_by_tap_start=%0d copy_by_both=%0d cycles_ahead_eq_2=%0d",
             n_copy_new, n_copy_start, n_copy_both, n_ahead2);
    $display("[lean_mon] params: pc_mode=%0d output_beats_checked=%0d wrong_group=%0d unwritten_row=%0d acc_rows_checked=%0d misaligned=%0d",
             pc_mode, n_c1, n_c1_bad, n_c3_bad, n_c2, n_c2_bad);
    if (errors == 0) $display("LEAN-COSIM flow: PASS");
    else             $display("LEAN-COSIM flow: FAIL (%0d)", errors);
end

endmodule
