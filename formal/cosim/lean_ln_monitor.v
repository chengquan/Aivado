`timescale 1ns/1ps
//=================================================================
// lean_ln_monitor —— LayerNorm 算子(ops/ln)的监视器:只读,用层次路径接到被测设计内部。
//   对应的定理:AivadoFormal/Credit.lean(深度 ≥ 信用数就不溢出;这里深度 = 信用数 = LN_credit_cnt = 8,信用从不重装)、
//   LayerNorm.lean(ln2_out:固定拍数的对齐;ln_mask_gap / ln_mask_stale:「超出有效像素数清 0」的标志取的是哪一拍的)。
//   由 tb_mvm_lean.v 在定义 LEAN_MVM_MON 时例化;有 LN 的活动时,结束打印一行 LEAN-MON ln: PASS / FAIL。
//
//   信用:
//     L1  credit_cnt + 在途 + FIFO 里的 = 8(每拍);
//     L2  输出到达 FIFO 入口时 FIFO 里不到 8 项;
//     L3  FIFO 出队那一拍 credit_cnt ≠ 8;
//     L4  从「收下输入的那一拍」到「输出进 FIFO」的拍数恒定(应当是 6);
//     LQ  每一段开始(ln_top 的 start)时:没有在途的拍、FIFO 空(信用不重装,所以这一条只是记录,不算违例)。
//   片上缓存「读的是这一段写进去的」(用影子表):
//     M1  stage2 读 mean / 1/σ 的 SRAM 时,那个像素号这一段的 stage1 已经写过;
//     M2  stage2 读 γ / β 缓存时,那个通道组号这一段的 stage0 已经写过。
//   清 0 标志(LayerNorm.lean 的 ln2_out):
//     K1  每一拍输出写进 dat_out 时用的 cnt_less_than_pixel_dly,等于按这一拍自己的像素号算的值
//         (不是「前一拍也收了数 → 按上一拍的像素号算」;formal/README.md §4 第十轮)。
//     另外数出「RTL 用的标志 ≠ 按自己的像素号算的标志」有几拍(mask-differs),这不算监视器的违例,是要报告的现象。
//=================================================================
`include "monitor_paths.vh"   // 层次路径都写在那个文件里:改实例名只改它,本文件不动
module lean_ln_monitor (input clk, input rst_n);
`define LNT `MP_LN
`define LNC `MP_LN_CTRL
`define LNK `MP_LN_CAL
`define LN0 `MP_LN_STAGE0
    localparam integer C = 8;       // LN_credit_cnt:信用数,也是 FIFO 深度

    wire        start  = `LNT.ln_start;              // 每一段一次
    wire [31:0] credit = `LNC.credit_cnt;
    wire        dec    = `LNC.credit_cnt_decrease;   // = 收下一拍输入
    wire        want   = `LNC.rd_resp_vld;
    wire        pop    = `LNT.credit_vld;
    wire        push   = `LNT.stage2_out_vld;
    wire [15:0] ownpix = `LNC.rd_mean_addr;          // 这一拍自己的像素号(ln_ctrl 的计数器,组合)
    wire [15:0] pixin  = `LNK.seg_m_valid;
    wire        kflag  = `LNK.cnt_less_than_pixel_dly;
    wire        wr_sram = `LNT.recip_deviation_vld;
    wire [6:0]  wr_sram_a = `LNT.wr_mean_addr[6:0];
    wire        rd_sram = `LNT.rd_mean_en;
    wire [6:0]  rd_sram_a = `LNT.rd_mean_addr[6:0];
    wire        wt_wr  = `LN0.wt_wr_en;
    wire        bs_wr  = `LN0.bias_wr_en;
    wire [11:0] w_addr = `LN0.wr_addr;
    wire        wt_rd  = `LNT.rd_wt_en;
    wire [11:0] wt_rd_a = `LNT.rd_wt_addr;
    wire        bs_rd  = `LNT.rd_bias_en;
    wire [11:0] bs_rd_a = `LNT.rd_bias_addr;

    integer infl = 0, fifo = 0, cyc = 0, t, i;
    integer nL1 = 0, nL2 = 0, nL3 = 0, nLQ = 0, nM1 = 0, nM2 = 0, nK1 = 0;
    integer nstart = 0, ndec = 0, npush = 0, npop = 0, nstale = 0, nmaskdiff = 0, nmasked = 0;
    integer max_fifo = 0, min_credit = 99, max_infl = 0, blocked = 0;
    integer lat_min = 9999, lat_max = -1;
    integer qg [0:63]; integer qg_h = 0, qg_t = 0;
    reg sram_seen [0:127];
    reg wt_seen [0:4095];
    reg bs_seen [0:4095];
    // 清 0 标志:收数那一拍记下「定理说的值」和「按自己像素号算的值」,5 拍之后与 RTL 的比
    reg        prev_dec = 0;
    reg [15:0] prev_pix = 0;
    reg [4:0]  sh_v = 0;            // 收数的 valid 延 5 拍
    reg [4:0]  sh_pred = 0;         // 定理说的标志
    reg [4:0]  sh_own = 0;          // 按自己的像素号算的标志
    reg        pred, own;

    initial begin
        for (i = 0; i < 128; i = i + 1) sram_seen[i] = 0;
        for (i = 0; i < 4096; i = i + 1) begin wt_seen[i] = 0; bs_seen[i] = 0; end
    end

    always @(posedge clk) if (rst_n) begin
        cyc <= cyc + 1;
        // ---- 信用 ----
        if (credit + infl + fifo != C) begin
            nL1 = nL1 + 1;
            if (nL1 <= 3) $display("LEAN-MON ln L1 @%0d: credit=%0d inflight=%0d fifo=%0d", cyc, credit, infl, fifo);
        end
        if (start) begin
            nstart = nstart + 1;
            if (infl != 0 || fifo != 0) nLQ = nLQ + 1;
            for (i = 0; i < 128; i = i + 1) sram_seen[i] = 0;
            for (i = 0; i < 4096; i = i + 1) begin wt_seen[i] = 0; bs_seen[i] = 0; end
        end
        if (push && fifo >= C) nL2 = nL2 + 1;
        if (pop && credit == C) nL3 = nL3 + 1;
        if (dec) begin ndec = ndec + 1; qg[qg_t % 64] = cyc; qg_t = qg_t + 1; end
        if (push) begin
            npush = npush + 1;
            if (qg_h == qg_t) nL1 = nL1 + 1;
            else begin
                t = cyc - qg[qg_h % 64]; qg_h = qg_h + 1;
                if (t < lat_min) lat_min = t;
                if (t > lat_max) lat_max = t;
            end
        end
        if (pop) npop = npop + 1;
        if (want && !dec && credit == 0) blocked = blocked + 1;
        infl = infl + (dec ? 1 : 0) - (push ? 1 : 0);
        fifo = fifo + (push ? 1 : 0) - (pop ? 1 : 0);
        if (fifo > max_fifo) max_fifo = fifo;
        if (infl > max_infl) max_infl = infl;
        if (credit < min_credit) min_credit = credit;

        // ---- 片上缓存:读的是这一段写过的 ----
        if (wr_sram) sram_seen[wr_sram_a] = 1;
        if (rd_sram && !sram_seen[rd_sram_a]) begin
            nM1 = nM1 + 1;
            if (nM1 <= 3) $display("LEAN-MON ln M1 @%0d: stage2 reads pixel %0d before stage1 wrote it", cyc, rd_sram_a);
        end
        if (wt_wr) wt_seen[w_addr] = 1;
        if (bs_wr) bs_seen[w_addr] = 1;
        if (wt_rd && !wt_seen[wt_rd_a]) nM2 = nM2 + 1;
        if (bs_rd && !bs_seen[bs_rd_a]) nM2 = nM2 + 1;

        // ---- 清 0 标志 ----
        if (sh_v[4]) begin
            if (kflag !== sh_pred[4]) begin
                nK1 = nK1 + 1;
                if (nK1 <= 3) $display("LEAN-MON ln K1 @%0d: RTL flag=%0d, theorem says %0d", cyc, kflag, sh_pred[4]);
            end
            if (kflag !== sh_own[4]) nmaskdiff = nmaskdiff + 1;
            if (!kflag) nmasked = nmasked + 1;
        end
        pred = (ownpix < pixin);
        own  = (ownpix < pixin);
        if (dec && prev_dec) nstale = nstale + 1;
        sh_v    <= {sh_v[3:0], dec};
        sh_pred <= {sh_pred[3:0], pred};
        sh_own  <= {sh_own[3:0], own};
        prev_dec <= dec;
        if (dec) prev_pix <= ownpix;
    end

    final if (nstart > 0) begin
        $display("LEAN-MON ln: segments=%0d accepts=%0d pushes=%0d pops=%0d | C=D=%0d | max fifo=%0d max inflight=%0d min credit=%0d blocked-by-credit beats=%0d | accept->fifo %0d..%0d | back-to-back accepts=%0d | cleared beats=%0d mask-differs=%0d | segment starts not quiet=%0d",
                 nstart, ndec, npush, npop, C, max_fifo, max_infl, min_credit, blocked, lat_min, lat_max, nstale, nmasked, nmaskdiff, nLQ);
        $display("LEAN-MON ln: violations L1=%0d L2=%0d L3=%0d L4=%0d M1=%0d M2=%0d K1=%0d",
                 nL1, nL2, nL3, (lat_min != lat_max && npush > 0) ? 1 : 0, nM1, nM2, nK1);
        if (nL1 == 0 && nL2 == 0 && nL3 == 0 && nM1 == 0 && nM2 == 0 && nK1 == 0 && (lat_min == lat_max) && npush > 0 && npush == ndec)
            $display("LEAN-MON ln: PASS");
        else
            $display("LEAN-MON ln: FAIL");
    end
endmodule
