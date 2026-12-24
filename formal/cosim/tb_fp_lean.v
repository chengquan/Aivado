`timescale 1ns/1ps
//=================================================================
// tb_fp_lean —— 拿 Lean 生成的向量喂浮点库(src/operator/common/fp)五个子库的真模块,逐拍比。
//
//   被测(共 21 个实例,同时跑):
//     common_fp_fp16fp16_mac_top        TOUT = 4 / 8 / 16 / 32 / 64   向量文件 ffm_<N>.txt
//     common_fp_fp16fp16_mac_21acc_top  21 路                          ffm21.txt
//     common_fp_fp16_tout_acc           TOUT = 4 / 8 / 16 / 32 / 64   ta_<N>.txt
//     common_fp_fp16_square_tout_acc    TOUT = 4 / 8 / 16 / 32 / 64   tsa_<N>.txt
//     common_fp_fp20_tout_acc           TOUT = 4 / 8 / 16 / 32 / 64   fta_<N>.txt
//   (64 路这一档现有的构建都走不到 —— 头文件只给 4 / 8 / 16 / 32;RTL 里有这个分支,这里一并对。)
//   向量文件每行(十六进制,空格分隔):
//       vld  a[0] … a[N-1]  [b[0] … b[N-1]]  out  overflow  underflow
//   后三个是 formal/AivadoFormal/FpLib.lean 里的模型(ffmHw / taHw / tsaHw / ftaHw)算出的期望值。
//   b 那一段只有两个乘加子库有。运行参数 +vecdir=<目录>。
//
//   做法:每拍喂一行(不留空拍),按各模块文件头写的拍数(LAT)之后比 out / overflow / underflow / vld_o。
//   所以它同时核对了三件事:数值、拍数、相邻两拍的数据互不影响(这些模块没有 ready,流水线每拍都在走)。
//   数值(out 和两个标志)与 vld_o 分开计数。
//   common_fp_fp16fp16_mac_top 在 TOUT = 4 和 64 时 vld_o 不计入判据(CHK_VLD = 0),单独打印一行:它的 vld 移位寄存器的循环
//     上界写的是 <=,最后一次写 vld[TOTAL_DELAY] 越界;TOTAL_DELAY 是 2 的幂(TOUT = 4 → 4,TOUT = 64 → 8)时,
//     仿真器(Verilator)把越界的下标绕回 0,盖掉了 vld[0] <= vld_i,vld_o 恒为 0。见 formal/README.md。
//   这个台守的是「Lean 里手写的模型」和「真正的 Verilog」之间那一段。跑法:formal/cosim/run_fp.sh。
//=================================================================

// 一个被测实例 + 它自己的向量文件和记分板。
module fp_chk #(
    parameter KIND = 0,             // 0 = common_fp_fp16fp16_mac_top,1 = common_fp_fp16fp16_mac_21acc_top,2 = common_fp_fp16_tout_acc,
                                    // 3 = common_fp_fp16_square_tout_acc,4 = common_fp_fp20_tout_acc
    parameter N    = 16,            // 路数
    parameter LAT  = 6,             // vld_i → vld_o 的拍数(各模块文件头写的 TOTAL_DELAY)
    parameter CHK_VLD = 1,          // vld_o 是否计入判据(不计入时仍然数出来)
    parameter [8*16-1:0] NAME = "ffm_16"   // 向量文件名(不带 .txt)
)(
    input             clk,
    input             rst_n,
    output reg        done,         // 向量喂完、结果也比完了
    output reg [31:0] nvec,         // 比过的行数
    output reg [31:0] nfail,        // out / overflow / underflow 不一致的行数
    output reg [31:0] nvld          // vld_o 不一致的行数
);
    localparam IW = (KIND == 4) ? 20 : 16;      // 每路输入的位宽
    localparam HAS_B = (KIND == 0 || KIND == 1);

    reg  [IW*N-1:0] a_bus, b_bus;
    reg             vld_i;
    wire [19:0]     out;
    wire            ovf, unf, vld_o;

    generate
        if (KIND == 0) begin : g_ffm
            common_fp_fp16fp16_mac_top #(.TOUT(N)) dut (
                .clk(clk), .rst_n(rst_n), .a_i(a_bus), .b_i(b_bus), .vld_i(vld_i),
                .vld_o(vld_o), .overflow_o(ovf), .underflow_o(unf), .out_o(out));
        end else if (KIND == 1) begin : g_ffm21
            common_fp_fp16fp16_mac_21acc_top dut (
                .clk(clk), .rst_n(rst_n), .a_i(a_bus), .b_i(b_bus), .vld_i(vld_i),
                .vld_o(vld_o), .overflow_o(ovf), .underflow_o(unf), .out_o(out));
        end else if (KIND == 2) begin : g_ta
            common_fp_fp16_tout_acc #(.TOUT(N)) dut (
                .clk(clk), .rst_n(rst_n), .vld_i(vld_i), .fp16_i(a_bus),
                .fp20_o(out), .overflow_o(ovf), .underflow_o(unf), .vld_o(vld_o));
        end else if (KIND == 3) begin : g_tsa
            common_fp_fp16_square_tout_acc #(.TOUT(N)) dut (
                .clk(clk), .rst_n(rst_n), .vld_i(vld_i), .FP16_i(a_bus),
                .FP20_o(out), .overflow_o(ovf), .underflow_o(unf), .vld_o(vld_o));
        end else begin : g_fta
            common_fp_fp20_tout_acc #(.EXP_DW(6), .MAN_DW(13), .TOUT(N)) dut (
                .clk(clk), .rst_n(rst_n), .vld_i(vld_i), .dat_i(a_bus),
                .out(out), .overflow_o(ovf), .underflow_o(unf), .vld_o(vld_o));
        end
    endgenerate

    // 记分板:最近 16 行的期望值(LAT 最大是 8)
    reg [19:0] e_out [0:15];
    reg        e_ovf [0:15];
    reg        e_unf [0:15];
    reg        e_vld [0:15];

    integer fd, r, i, cnt, sent, k, tail;
    reg     eof;
    reg [19:0] w;
    reg [8*512-1:0] dir;
    reg [8*600-1:0] fname;

    initial begin
        done = 0; nvec = 0; nfail = 0; nvld = 0; cnt = 0; sent = 0; eof = 0; tail = 0;
        vld_i = 0; a_bus = 0; b_bus = 0;
        if (!$value$plusargs("vecdir=%s", dir)) begin
            $display("usage: +vecdir=<directory with the vector files>"); $finish;
        end
        $sformat(fname, "%0s/%0s.txt", dir, NAME);
        fd = $fopen(fname, "r");
        if (fd == 0) begin $display("cannot open %0s", fname); $finish; end
    end

    always @(posedge clk) if (rst_n && !done) begin
        // 1) 比:第 k 行是在第 k 个沿上喂进去的,结果在第 k+LAT 个沿之后稳定,这里是第 cnt 个沿、读到的是沿之前的值
        if (cnt > LAT) begin
            k = cnt - LAT - 1;
            if (k < sent) begin
                nvec = nvec + 1;
                if (out !== e_out[k % 16] || ovf !== e_ovf[k % 16] || unf !== e_unf[k % 16]) begin
                    nfail = nfail + 1;
                    if (nfail <= 5)
                        $display("FP MISMATCH %0s line %0d: rtl out=%05h ovf=%0d unf=%0d | lean out=%05h ovf=%0d unf=%0d",
                                 NAME, k + 1, out, ovf, unf, e_out[k % 16], e_ovf[k % 16], e_unf[k % 16]);
                end
                if (vld_o !== e_vld[k % 16]) begin
                    nvld = nvld + 1;
                    if (CHK_VLD && nvld <= 5)
                        $display("FP MISMATCH %0s line %0d: rtl vld_o=%0d | lean vld=%0d", NAME, k + 1, vld_o, e_vld[k % 16]);
                end
            end
        end
        // 2) 喂下一行;文件读完之后再走 LAT+2 拍把流水线里的结果比完
        if (!eof) begin
            r = $fscanf(fd, "%h", w);
            if (r != 1) begin
                eof = 1; vld_i <= 0; a_bus <= 0; b_bus <= 0;
            end else begin
                vld_i <= w[0];
                e_vld[sent % 16] = w[0];
                for (i = 0; i < N; i = i + 1) begin
                    r = $fscanf(fd, "%h", w);
                    a_bus[IW*i +: IW] <= w[IW-1:0];
                end
                if (HAS_B)
                    for (i = 0; i < N; i = i + 1) begin
                        r = $fscanf(fd, "%h", w);
                        b_bus[IW*i +: IW] <= w[IW-1:0];
                    end
                r = $fscanf(fd, "%h", w); e_out[sent % 16] = w;
                r = $fscanf(fd, "%h", w); e_ovf[sent % 16] = w[0];
                r = $fscanf(fd, "%h", w); e_unf[sent % 16] = w[0];
                sent = sent + 1;
            end
        end else begin
            tail = tail + 1;
            if (tail > LAT + 2) done <= 1;
        end
        cnt = cnt + 1;
    end
endmodule

module tb_fp_lean;
    reg clk = 0, rst_n = 0;
    always #5 clk = ~clk;
    initial begin #23 rst_n = 1; end

    localparam NI = 21;
    wire [NI-1:0] done;
    wire [31:0]   nvec  [0:NI-1];
    wire [31:0]   nfail [0:NI-1];
    wire [31:0]   nvld  [0:NI-1];

    // 拍数:common_fp_fp16fp16_mac_top = $clog2(TOUT)+2;21ACC = 7;common_fp_fp16_tout_acc = LOG2+1;平方和 = LOG2+2;common_fp_fp20_tout_acc = LOG2
    fp_chk #(.KIND(0), .N(4),  .LAT(4), .NAME("ffm_4"), .CHK_VLD(0))  c0  (clk, rst_n, done[0],  nvec[0],  nfail[0], nvld[0]);
    fp_chk #(.KIND(0), .N(8),  .LAT(5), .NAME("ffm_8"))  c1  (clk, rst_n, done[1],  nvec[1],  nfail[1], nvld[1]);
    fp_chk #(.KIND(0), .N(16), .LAT(6), .NAME("ffm_16")) c2  (clk, rst_n, done[2],  nvec[2],  nfail[2], nvld[2]);
    fp_chk #(.KIND(0), .N(32), .LAT(7), .NAME("ffm_32")) c3  (clk, rst_n, done[3],  nvec[3],  nfail[3], nvld[3]);
    fp_chk #(.KIND(1), .N(21), .LAT(7), .NAME("ffm21"))  c4  (clk, rst_n, done[4],  nvec[4],  nfail[4], nvld[4]);
    fp_chk #(.KIND(2), .N(4),  .LAT(3), .NAME("ta_4"))   c5  (clk, rst_n, done[5],  nvec[5],  nfail[5], nvld[5]);
    fp_chk #(.KIND(2), .N(8),  .LAT(4), .NAME("ta_8"))   c6  (clk, rst_n, done[6],  nvec[6],  nfail[6], nvld[6]);
    fp_chk #(.KIND(2), .N(16), .LAT(5), .NAME("ta_16"))  c7  (clk, rst_n, done[7],  nvec[7],  nfail[7], nvld[7]);
    fp_chk #(.KIND(2), .N(32), .LAT(6), .NAME("ta_32"))  c8  (clk, rst_n, done[8],  nvec[8],  nfail[8], nvld[8]);
    fp_chk #(.KIND(3), .N(4),  .LAT(4), .NAME("tsa_4"))  c9  (clk, rst_n, done[9],  nvec[9],  nfail[9], nvld[9]);
    fp_chk #(.KIND(3), .N(8),  .LAT(5), .NAME("tsa_8"))  c10 (clk, rst_n, done[10], nvec[10], nfail[10], nvld[10]);
    fp_chk #(.KIND(3), .N(16), .LAT(6), .NAME("tsa_16")) c11 (clk, rst_n, done[11], nvec[11], nfail[11], nvld[11]);
    fp_chk #(.KIND(3), .N(32), .LAT(7), .NAME("tsa_32")) c12 (clk, rst_n, done[12], nvec[12], nfail[12], nvld[12]);
    fp_chk #(.KIND(4), .N(4),  .LAT(2), .NAME("fta_4"))  c13 (clk, rst_n, done[13], nvec[13], nfail[13], nvld[13]);
    fp_chk #(.KIND(4), .N(8),  .LAT(3), .NAME("fta_8"))  c14 (clk, rst_n, done[14], nvec[14], nfail[14], nvld[14]);
    fp_chk #(.KIND(4), .N(16), .LAT(4), .NAME("fta_16")) c15 (clk, rst_n, done[15], nvec[15], nfail[15], nvld[15]);
    fp_chk #(.KIND(4), .N(32), .LAT(5), .NAME("fta_32")) c16 (clk, rst_n, done[16], nvec[16], nfail[16], nvld[16]);
    fp_chk #(.KIND(0), .N(64), .LAT(8), .NAME("ffm_64"), .CHK_VLD(0)) c17 (clk, rst_n, done[17], nvec[17], nfail[17], nvld[17]);
    fp_chk #(.KIND(2), .N(64), .LAT(7), .NAME("ta_64"))  c18 (clk, rst_n, done[18], nvec[18], nfail[18], nvld[18]);
    fp_chk #(.KIND(3), .N(64), .LAT(8), .NAME("tsa_64")) c19 (clk, rst_n, done[19], nvec[19], nfail[19], nvld[19]);
    fp_chk #(.KIND(4), .N(64), .LAT(6), .NAME("fta_64")) c20 (clk, rst_n, done[20], nvec[20], nfail[20], nvld[20]);

    integer j, tot_vec, tot_fail, tot_vld;
    initial begin
        wait (&done);
        @(posedge clk);
        tot_vec = 0; tot_fail = 0; tot_vld = 0;
        for (j = 0; j < NI; j = j + 1) begin
            tot_vec = tot_vec + nvec[j]; tot_fail = tot_fail + nfail[j];
            if (j != 0 && j != 17) tot_vld = tot_vld + nvld[j];   // common_fp_fp16fp16_mac_top 4 路、64 路两个实例的 vld_o 单列
        end
        $display("[lean_fp] FP16FP16_mac_top      N=4/8/16/32: %0d/%0d/%0d/%0d lines, mismatches %0d/%0d/%0d/%0d",
                 nvec[0], nvec[1], nvec[2], nvec[3], nfail[0], nfail[1], nfail[2], nfail[3]);
        $display("[lean_fp] FP16FP16_mac_21ACC_top N=21: %0d lines, mismatches %0d", nvec[4], nfail[4]);
        $display("[lean_fp] FP16_Tout_Acc         N=4/8/16/32: %0d/%0d/%0d/%0d lines, mismatches %0d/%0d/%0d/%0d",
                 nvec[5], nvec[6], nvec[7], nvec[8], nfail[5], nfail[6], nfail[7], nfail[8]);
        $display("[lean_fp] FP16_Square_Tout_Acc  N=4/8/16/32: %0d/%0d/%0d/%0d lines, mismatches %0d/%0d/%0d/%0d",
                 nvec[9], nvec[10], nvec[11], nvec[12], nfail[9], nfail[10], nfail[11], nfail[12]);
        $display("[lean_fp] FP20_Tout_Acc         N=4/8/16/32: %0d/%0d/%0d/%0d lines, mismatches %0d/%0d/%0d/%0d",
                 nvec[13], nvec[14], nvec[15], nvec[16], nfail[13], nfail[14], nfail[15], nfail[16]);
        $display("[lean_fp] N=64 (mac / acc / square acc / fp20 acc): %0d/%0d/%0d/%0d lines, mismatches %0d/%0d/%0d/%0d",
                 nvec[17], nvec[18], nvec[19], nvec[20], nfail[17], nfail[18], nfail[19], nfail[20]);
        $display("[lean_fp] vld_o: mismatches in the 19 checked instances = %0d; FP16FP16_mac_top (not in verdict) N=4: %0d of %0d lines, N=64: %0d of %0d lines",
                 tot_vld, nvld[0], nvec[0], nvld[17], nvec[17]);
        $display("==== LEAN-COSIM fp: %0d lines over %0d instances | out/flag mismatches=%0d | vld_o mismatches=%0d ====",
                 tot_vec, NI, tot_fail, tot_vld);
        if (tot_vec > 0 && tot_fail == 0 && tot_vld == 0) $display("LEAN-COSIM fp: PASS");
        else $display("LEAN-COSIM fp: FAIL");
        $finish;
    end
endmodule
