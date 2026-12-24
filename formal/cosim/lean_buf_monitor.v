//=================================================================
// lean_buf_monitor —— 在真正的 RTL 仿真里逐拍核对 formal/AivadoFormal/BufReady.lean 的结论:
//   搬运和取数重叠时,放行的读请求读到的是不是「这次搬进来的、它要的那一个字」。
//   只读不写:所有端口都是输入,由测试台用层次路径接到 DUT 内部的信号上。
//   被 tb_convint8_pc.v 例化(只在编译时定义了 LEAN_FLOW_MON 才例化),和 lean_flow_monitor 并排。
//
//   做法:监视器自己给两块 SRAM 各记一张影子表 —— 每个地址「这次搬运里写过没有、写进去的是哪个坐标的字」。
//   坐标由监视器用搬运侧的计数器(组、行、段、段内第几拍)自己算,不用 RTL 累加出来的那三个偏移。
//   影子表在搬运启动(conv_dma_dat2buf / conv_dma_wt2buf 的 start)那一拍清空,所以「写过」指的是这一次搬运里写过。
//
//   D. 激活(conv_dma_dat2buf → 激活 SRAM → conv_buf_dat_ack → conv_buf_dat_ctrl)
//      D1 放行的(不是 padding 的)读请求:它要的地址这次搬运里已经写过,写进去的就是它要的那个坐标
//      D2 两拍之后真正读 SRAM:读地址 = 那次请求的坐标算出来的地址(截到地址位宽),那个地址里仍然是那个坐标的字
//      D3 一次搬运里同一个地址不写第二次(写了第二次 = 地址绕回,C·H·W 超过了可寻址的项数)
//      D4 每个收下的「Tin 组最后一片」的拍,下一拍恰好写一次 SRAM,写地址 = 坐标公式的值(截到地址位宽)
//      D5 报「第 h 行搬完」的那一拍:第 h 行所有 Tin 组、所有列都已经在 SRAM 里;行号按 0,1,2,… 的次序报
//      D6 搬完时一共写了 C·H·W 个字
//   E. 权重(conv_dma_wt2buf → 权重 SRAM → conv_buf_wt_ack → conv_buf_wt_ctrl)
//      E1 放行的读请求:它要的那一行这次搬运里已经写过
//      E2 两拍之后真正读 SRAM:读的就是那一行,而且那一行写过
//      E3 写使能那一拍报上去的最高行地址 = 写地址 + 一组的行数 − 1;一次搬运里同一行不写第二次
//   仿真结束时打印一行:LEAN-COSIM buf: PASS / FAIL,以及量到的数。
//=================================================================
module lean_buf_monitor #
(
    parameter SHN = 1 << 16    // 影子表的项数(大于两块 SRAM 的深度)
)
(
    input        clk,
    input        rst_n,

    // 激活:这次 op 的几何
    input [15:0] Win,              // 输入宽度
    input [15:0] Hin,              // 输入高度
    input [31:0] Hin_x_Win,        // CSR 给的 Hin·Win
    input [15:0] CHin_div_Tin,     // Tin 组数
    input [7:0]  dat_aw,           // 激活 SRAM 的地址位宽(LOG2_DAT_BRAM_DEPTH)
    input [7:0]  h_bits,           // 行号位宽(读坐标比它多 1 位当符号位)
    input [7:0]  w_bits,           // 列号位宽
    input [15:0] burst_len,        // AXI_BURST_LEN

    // 激活:conv_dma_dat2buf
    input        buf_init,         // 清进度的脉冲(只用来计数)
    input        dat_start,        // start:一次搬运开始
    input        dat_beat_wr,      // mem_rd_en:这一拍收下的是 Tin 组的最后一片,下一拍写 SRAM
    input [15:0] d_chin,           // 收这一拍时的 chin
    input [15:0] d_hin,            // hin
    input [15:0] d_wburst,         // w_burst_cnt
    input [15:0] d_len,            // len_cnt
    input        dat_done,         // dma_dat_done

    // 激活:SRAM 写口、行上报、读请求、SRAM 读口
    input        dat_wr_en,        // dma2buf_DAT_wr_en
    input [31:0] dat_wr_addr,      // dma2buf_DAT_wr_addr
    input        row_updt,         // wr_dat_hin_num_updt
    input [15:0] row_num,          // wr_dat_hin_num
    input        dat_hs,           // rd_feature_data_vld & rd_feature_data_rdy
    input [16:0] rd_hin,           // rd_feature_hin(含符号位)
    input [16:0] rd_win,           // rd_feature_win(含符号位)
    input [15:0] rd_chin,          // rd_feature_chin
    input        dat_blk,          // 有读请求、dat_ch_go = 1 却没给 rdy:被「行还没搬到」卡住的一拍(只用来计数)
    input        sram_rd_en,       // DAT_buf_rd_en
    input [31:0] sram_rd_addr,     // DAT_buf_rd_addr

    // 权重
    input        wt_start,         // conv_dma_wt2buf 的 start
    input        wt_done,          // conv_dma_wt2buf 的 done
    input        wt_wr_en,         // dma2buf_WT_wr_en
    input [31:0] wt_wr_addr,       // dma2buf_WT_wr_addr(这一组第一行)
    input [15:0] wt_num,           // WT_BRAM_NUM(一组几行)
    input [31:0] wt_addr_dma,      // wr_wt_addr_dma
    input        wt_hs,            // rd_wt_addr_vld & rd_wt_addr_rdy
    input [31:0] rd_wt_addr,       // rd_wt_addr
    input        wt_blk,           // 有读请求、wt_ch_go = 1 却没给 rdy:被「地址还没写到」卡住的一拍(只用来计数)
    input [15:0] wt_sram_rd_en,    // WT_buf_rd_en(每块一位)
    input [31:0] wt_sram_rd_addr   // WT_buf_rd_addr(块内地址)
);

localparam QN = 64;            // 读请求 → SRAM 读之间的队列(实际只有 2 拍)

integer errors;
integer cyc;

// ---- D 的影子表和计数 ----
reg        dvalid [0:SHN-1];   // 这次搬运里写过
reg [31:0] dtag   [0:SHN-1];   // 写进去的字的坐标(没有截位的地址)
integer    dtime  [0:SHN-1];   // 哪一拍写的
reg        pend_vld;           // 上一拍收下了一个要写的字
reg [31:0] pend_full;          // 它的坐标
reg [31:0] dq [0:QN-1];        // 已放行、还没读 SRAM 的请求的坐标
integer    dq_w, dq_r;
integer    n_dat_pass, n_dat_wr, n_wr_pass, rows_rep, dat_active, done_cd;
integer    n_dblk, n_wblk, n_init;
integer    n_d1, n_d1_bad, n_pad, n_d2, n_d2_bad, n_d3_bad, n_d5, n_d5_bad, n_early, min_slack;

// ---- E 的影子表和计数 ----
reg        wvalid [0:SHN-1];
reg [31:0] wq [0:QN-1];
integer    wq_w, wq_r;
integer    n_wt_pass, n_wt_wr, wt_active;
integer    n_e1, n_e1_bad, n_e2, n_e2_bad, n_e3_bad, n_wearly;

integer    i, c, w, bad;
reg [31:0] full, a, mask, row;

task fail;
    input [8*88-1:0] msg;
    begin
        errors = errors + 1;
        if (errors <= 20) $display("[lean_buf @%0t] FAIL: %0s", $time, msg);
    end
endtask

initial begin
    errors = 0; cyc = 0; n_dblk = 0; n_wblk = 0; n_init = 0;
    pend_vld = 0; pend_full = 0; dq_w = 0; dq_r = 0;
    n_dat_pass = 0; n_dat_wr = 0; n_wr_pass = 0; rows_rep = 0; dat_active = 0; done_cd = 0;
    n_d1 = 0; n_d1_bad = 0; n_pad = 0; n_d2 = 0; n_d2_bad = 0; n_d3_bad = 0; n_d5 = 0; n_d5_bad = 0;
    n_early = 0; min_slack = 1 << 30;
    wq_w = 0; wq_r = 0; n_wt_pass = 0; n_wt_wr = 0; wt_active = 0;
    n_e1 = 0; n_e1_bad = 0; n_e2 = 0; n_e2_bad = 0; n_e3_bad = 0; n_wearly = 0;
    for (i = 0; i < SHN; i = i + 1) begin dvalid[i] = 0; dtag[i] = 0; dtime[i] = 0; wvalid[i] = 0; end
end

always @(posedge clk) begin
    if (rst_n) begin
        cyc = cyc + 1;
        mask = (32'd1 << dat_aw) - 1;

        if (buf_init) n_init = n_init + 1;
        if (dat_blk) n_dblk = n_dblk + 1;
        if (wt_blk)  n_wblk = n_wblk + 1;

        //================ D. 激活 ================
        // D2:真正读 SRAM(读到的是这个沿之前的内容,所以放在这个沿的写之前检查)
        if (sram_rd_en) begin
            if (dq_r == dq_w) fail("D2 activation SRAM read without a granted request");
            else begin
                full = dq[dq_r % QN];
                dq_r = dq_r + 1;
                a = full & mask;
                n_d2 = n_d2 + 1;
                if (sram_rd_addr != a) fail("D2 SRAM read address is not the address of the requested coordinate");
                if (!dvalid[a] || dtag[a] != full) begin
                    n_d2_bad = n_d2_bad + 1;
                    fail("D2 SRAM read returns a word that is not the requested one");
                end
            end
        end

        // D1:放行的读请求
        if (dat_hs) begin
            if (rd_hin[h_bits] || rd_win[w_bits] || (rd_hin & ((17'd1 << h_bits) - 1)) >= Hin ||
                (rd_win & ((17'd1 << w_bits) - 1)) >= Win)
                n_pad = n_pad + 1;
            else begin
                if (rd_chin >= CHin_div_Tin) fail("D1 request of a Tin group outside the transfer");
                full = rd_chin * Hin_x_Win + (rd_hin & ((17'd1 << h_bits) - 1)) * Win + (rd_win & ((17'd1 << w_bits) - 1));
                a = full & mask;
                n_d1 = n_d1 + 1;
                if (dat_active) n_early = n_early + 1;
                if (!dvalid[a] || dtag[a] != full) begin
                    n_d1_bad = n_d1_bad + 1;
                    fail("D1 granted read of a word that this transfer has not written");
                end
                else if (cyc - dtime[a] < min_slack) min_slack = cyc - dtime[a];
                dq[dq_w % QN] = full;
                dq_w = dq_w + 1;
                if (dq_w - dq_r >= QN) fail("monitor queue overflow (dat)");
            end
        end

        // D5:行上报
        if (row_updt) begin
            n_d5 = n_d5 + 1;
            if (row_num != rows_rep) fail("D5 rows are not reported in the order 0,1,2,...");
            rows_rep = rows_rep + 1;
            bad = 0;
            for (c = 0; c < CHin_div_Tin; c = c + 1)
                for (w = 0; w < Win; w = w + 1) begin
                    full = c * Hin_x_Win + row_num * Win + w;
                    a = full & mask;
                    if (!dvalid[a] || dtag[a] != full) bad = 1;
                end
            if (bad) begin
                n_d5_bad = n_d5_bad + 1;
                fail("D5 row reported as done but not every word of it is in the SRAM");
            end
        end

        // D4 / D3:SRAM 写(这个沿写进去)
        if (dat_wr_en != pend_vld) fail("D4 SRAM write does not follow the last-slice beat by exactly one cycle");
        if (dat_wr_en) begin
            a = pend_full & mask;
            if (dat_wr_addr != a) fail("D4 SRAM write address is not the address of the coordinate being received");
            if (dvalid[a]) begin
                n_d3_bad = n_d3_bad + 1;
                fail("D3 address written twice in one transfer (write address wrapped)");
            end
            dvalid[a] = 1'b1; dtag[a] = pend_full; dtime[a] = cyc;
            n_dat_wr = n_dat_wr + 1; n_wr_pass = n_wr_pass + 1;
        end
        pend_vld  = dat_beat_wr;
        pend_full = d_chin * Hin_x_Win + d_hin * Win + d_wburst * burst_len + d_len;

        // D6:搬完后两拍(最后一个字已经写进去)数一下
        if (done_cd > 0) begin
            done_cd = done_cd - 1;
            if (done_cd == 0) begin
                dat_active = 0;
                if (n_wr_pass != CHin_div_Tin * Hin * Win) fail("D6 number of words written != C*H*W");
                if (rows_rep != Hin)                       fail("D6 number of rows reported != H");
            end
        end
        if (dat_done) done_cd = 3;
        if (dat_start) begin
            for (i = 0; i < SHN; i = i + 1) dvalid[i] = 1'b0;
            n_wr_pass = 0; rows_rep = 0; dat_active = 1; n_dat_pass = n_dat_pass + 1;
        end

        //================ E. 权重 ================
        // E2:真正读 SRAM
        for (i = 0; i < 16; i = i + 1)
            if (wt_sram_rd_en[i]) begin
                row = wt_sram_rd_addr * wt_num + i;
                n_e2 = n_e2 + 1;
                if (wq_r == wq_w) fail("E2 weight SRAM read without a granted request");
                else begin
                    if (row != wq[wq_r % QN]) fail("E2 weight SRAM read address is not the requested row");
                    wq_r = wq_r + 1;
                end
                if (row >= SHN || !wvalid[row % SHN]) begin
                    n_e2_bad = n_e2_bad + 1;
                    fail("E2 weight SRAM read of a row that this transfer has not written");
                end
            end

        // E1:放行的读请求
        if (wt_hs) begin
            n_e1 = n_e1 + 1;
            if (wt_active) n_wearly = n_wearly + 1;
            if (rd_wt_addr >= SHN || !wvalid[rd_wt_addr % SHN]) begin
                n_e1_bad = n_e1_bad + 1;
                fail("E1 granted read of a weight row that this transfer has not written");
            end
            wq[wq_w % QN] = rd_wt_addr;
            wq_w = wq_w + 1;
            if (wq_w - wq_r >= QN) fail("monitor queue overflow (wt)");
        end

        // E3:SRAM 写(一次写一组 wt_num 行)
        if (wt_wr_en) begin
            if (wt_addr_dma != wt_wr_addr + wt_num - 1) begin
                n_e3_bad = n_e3_bad + 1;
                fail("E3 reported highest row != write address + rows per group - 1");
            end
            for (i = 0; i < wt_num; i = i + 1) begin
                if (wvalid[(wt_wr_addr + i) % SHN]) begin
                    n_e3_bad = n_e3_bad + 1;
                    fail("E3 weight row written twice in one transfer");
                end
                wvalid[(wt_wr_addr + i) % SHN] = 1'b1;
            end
            n_wt_wr = n_wt_wr + 1;
            // done 是最后一组攒齐的那一拍,写使能在它的下一拍:这一拍写完,这次搬运就结束了
            if (wt_active == 2) wt_active = 0;
        end
        if (wt_done) wt_active = 2;
        if (wt_start) begin
            for (i = 0; i < SHN; i = i + 1) wvalid[i] = 1'b0;
            wt_active = 1; n_wt_pass = n_wt_pass + 1;
        end
    end
end

final begin
    if (n_dat_pass == 0 || n_d1 == 0) fail("monitor saw no activation traffic");
    if (n_wt_pass == 0 || n_e1 == 0)  fail("monitor saw no weight traffic");
    if (dq_r != dq_w)                 fail("D2 granted activation requests that never read the SRAM");
    if (wq_r != wq_w)                 fail("E2 granted weight requests that never read the SRAM");
    $display("[lean_buf] dat: transfers=%0d buf_init_pulses=%0d words_written=%0d addr_bits=%0d C*H*W=%0d rows_reported=%0d",
             n_dat_pass, n_init, n_dat_wr, dat_aw, CHin_div_Tin * Hin * Win, n_d5);
    $display("[lean_buf] dat: granted_reads=%0d (padding=%0d, while_transfer_running=%0d, cycles_held_by_row_gate=%0d) not_written=%0d sram_reads=%0d wrong_word=%0d rewritten=%0d bad_row_reports=%0d min_write_to_grant=%0d",
             n_d1, n_pad, n_early, n_dblk, n_d1_bad, n_d2, n_d2_bad, n_d3_bad, n_d5_bad, min_slack);
    $display("[lean_buf] wt: transfers=%0d group_writes=%0d rows_per_group=%0d granted_reads=%0d (while_transfer_running=%0d, cycles_held_by_addr_gate=%0d) not_written=%0d sram_reads=%0d sram_not_written=%0d write_errors=%0d",
             n_wt_pass, n_wt_wr, wt_num, n_e1, n_wearly, n_wblk, n_e1_bad, n_e2, n_e2_bad, n_e3_bad);
    if (errors == 0) $display("LEAN-COSIM buf: PASS");
    else             $display("LEAN-COSIM buf: FAIL (%0d)", errors);
end

endmodule
