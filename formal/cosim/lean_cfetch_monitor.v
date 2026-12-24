// lean_cfetch_monitor —— 卷积激活取数计数器 conv_fsm_dat 的监视器(ConvFetch.lean;formal/README.md §2.28):只读,文件末尾 bind 到 conv_fsm_dat(INT8 / FP16 两档共用)。
//   规格是 formal/AivadoFormal/ConvFetch.lean:从 start 起第 k 次读请求握手处在编号 k 的状态(fetch_rank_step),
//   编号 = st·(B·T) + inner·len(st) + p,len(st) = 前面的条 T、最后一条 (HW − 1) mod T + 1,B = Co·C·Ky·Kx,
//   inner 按 (kx, ky, chin, chout) 混合进位;当前输出像素 = 第 st·T + p 个(行主序,fetch_coord)。
//   监视器自己数握手、用除法把编号拆开,算出期望的读坐标,和 RTL 的输出比:
//     F1  rd_feature_hin = hout·Sy − Py + ky、rd_feature_win = wout·Sx − Px + kx(有符号,多 1 位)、rd_feature_chin = chin
//     F2  done 恰好在编号 = 总数 − 1 的那次握手上(总数 = B·HW,fetch_total)
//   结束时(有过握手)打一行 LEAN-MON cfetch <实例>: … PASS / FAIL。
module lean_cfetch_monitor #(
    parameter TOUT = 8, parameter LOG2_TOUT = 3, parameter TIN = 16, parameter LOG2_TIN = 4,
    parameter log2_P = 8, parameter log2_S = 8, parameter log2_K = 8, parameter log2_CH = 16,
    parameter log2_W = 16, parameter log2_H = 16
) (
    input                                  clk,
    input                                  rst_n,
    input                                  start,
    input  [log2_P-1:0]                    Py,
    input  [log2_P-1:0]                    Px,
    input  [log2_S-1:0]                    Sx,
    input  [log2_S-1:0]                    Sy,
    input  [log2_K-1:0]                    Kx,
    input  [log2_K-1:0]                    Ky,
    input  [log2_CH-LOG2_TIN-1:0]          CHin_div_Tin,
    input  [log2_CH-LOG2_TOUT-1:0]         chout_per_split,
    input  [log2_W-1:0]                    Wout,
    input  [(log2_W+log2_H-1):0]           Hout_x_Wout,
    input                                  done,
    input                                  vld,
    input                                  rdy,
    input  [log2_H:0]                      hin,
    input  [log2_W:0]                      win,
    input  [log2_CH-1:0]                   chin
);
    reg  [63:0] k;                   // 这次运算里第几次握手
    wire [63:0] T   = TOUT;
    wire [63:0] HW  = Hout_x_Wout;
    wire [63:0] Wo  = Wout;
    wire [63:0] B   = Kx * Ky * CHin_div_Tin * chout_per_split;
    wire [63:0] S   = (HW - 64'd1) / T + 64'd1;
    wire [63:0] LL  = (HW - 64'd1) % T + 64'd1;          // 最后一条的像素数
    wire [63:0] TOT = B * HW;
    reg  [63:0] st, rr, len, inner, p, i_kx, i_ky, i_ci, i_co, pix, hout, wout;
    reg  signed [63:0] ehin, ewin;
    always @(*) begin
        st  = k / (B * T); if (st > S - 64'd1) st = S - 64'd1;
        rr  = k - st * B * T;
        len = (st == S - 64'd1) ? LL : T;
        inner = rr / len; p = rr % len;
        i_kx = inner % Kx; i_ky = (inner / Kx) % Ky; i_ci = (inner / (Kx * Ky)) % CHin_div_Tin; i_co = inner / (Kx * Ky * CHin_div_Tin);
        pix  = st * T + p;
        hout = pix / Wo; wout = pix % Wo;
        ehin = $signed(hout * Sy) - $signed({1'b0, Py}) + $signed(i_ky);
        ewin = $signed(wout * Sx) - $signed({1'b0, Px}) + $signed(i_kx);
    end
    wire hs = vld & rdy;
    wire [log2_H:0] ehin_w = ehin[log2_H:0];
    wire [log2_W:0] ewin_w = ewin[log2_W:0];

    integer nhs = 0, nrun = 0, nF1 = 0, nF2 = 0;
    always @(posedge clk or negedge rst_n)
        if (~rst_n) k <= 64'd0;
        else if (start) k <= 64'd0;
        else if (hs) k <= (k + 64'd1 == TOT) ? 64'd0 : k + 64'd1;

    always @(posedge clk) if (rst_n && !start && hs) begin
        nhs = nhs + 1;
        if (hin !== ehin_w || win !== ewin_w || chin !== i_ci[log2_CH-1:0]) begin
            nF1 = nF1 + 1;
            if (nF1 <= 3) $display("LEAN-MON cfetch F1 %m: handshake %0d of %0d (stripe %0d px %0d co %0d ci %0d ky %0d kx %0d): hin=%0d win=%0d chin=%0d, spec %0d %0d %0d",
                                   k, TOT, st, p, i_co, i_ci, i_ky, i_kx, $signed(hin), $signed(win), chin, $signed(ehin_w), $signed(ewin_w), i_ci);
        end
        if (done !== (k + 64'd1 == TOT)) begin
            nF2 = nF2 + 1;
            if (nF2 <= 3) $display("LEAN-MON cfetch F2 %m: handshake %0d of %0d: done=%b", k, TOT, done);
        end
        if (k + 64'd1 == TOT) nrun = nrun + 1;
    end

    final if (nhs > 0) begin
        $display("LEAN-MON cfetch %m: handshakes=%0d runs=%0d | F1=%0d F2=%0d", nhs, nrun, nF1, nF2);
        if (nF1 == 0 && nF2 == 0 && nrun > 0) $display("LEAN-MON cfetch %m: PASS");
        else                                  $display("LEAN-MON cfetch %m: FAIL");
    end
endmodule

bind conv_fsm_dat lean_cfetch_monitor #(
    .TOUT(TOUT), .LOG2_TOUT(LOG2_TOUT), .TIN(TIN), .LOG2_TIN(LOG2_TIN), .log2_P(log2_P), .log2_S(log2_S),
    .log2_K(log2_K), .log2_CH(log2_CH), .log2_W(log2_W), .log2_H(log2_H)
) u_lean_cfetch (
    .clk(clk), .rst_n(rst_n), .start(start), .Py(Py), .Px(Px), .Sx(Sx), .Sy(Sy), .Kx(Kx), .Ky(Ky),
    .CHin_div_Tin(CHin_div_Tin), .chout_per_split(chout_per_split), .Wout(Wout), .Hout_x_Wout(Hout_x_Wout),
    .done(done), .vld(rd_feature_data_vld), .rdy(rd_feature_data_rdy),
    .hin(rd_feature_hin), .win(rd_feature_win), .chin(rd_feature_chin));
