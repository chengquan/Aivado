`timescale 1ns/1ps
//=================================================================
// tb_fp2_lean —— 拿 Lean 生成的向量喂浮点库(src/operator/common/fp)剩下的部分,逐拍比。
//   (五个 N 路子库在 tb_fp_lean.v;这里是根目录的两输入模块、格式转换、比较器、e^x 近似,和第六个子库 FPCINT_mac。)
//
//   被测(共 19 个实例,同时跑):
//     common_fp_appx_fp16multfp16_out_fp16 / _comb                 向量文件 mul16.txt
//     common_fp_appx_fp16addfp16_out_fp16  / _comb                 add16.txt
//     common_fp_appx_fp20multfp20_out_fp20 / _comb                 mul20.txt(这两个模块没有标志口,只比 out)
//     common_fp_appx_fp20addfp20_out_fp20  / _comb                 add20.txt
//     common_fp_appx_extra3bit_fp20multfp20_out_fp20               mul20x.txt
//     common_fp_fp16_argmax_comb                        cmp16.txt(A 的索引给 0、B 的给 1,比 out 和选中的索引)
//     common_fp_fp16_to_fp20_comb                                  f16to20.txt(全部 65536 个输入)
//     common_fp_fp20_to_fp16 / common_fp_fp20_to_fp16_comb                   f20to16.txt(全部 2^20 个输入)
//     common_fp_exp_negative_fp16_comb                     expneg.txt(全部 65536 个输入,比 out 和 underflow)
//     ln_fp20_recip_sqrt(ops/ln/stage1,5 拍)        rsqrt.txt(全部 2^20 个输入)
//     common_fp_fpcint_mac_top  TIN = 8 / 16 / 32 / 64             fim_<N>.txt
//   寄存版和组合版喂同一个文件。
//   向量文件每行(十六进制,空格分隔):
//     标量模块:  a  b  out  f1  f2          (f1 / f2 = overflow / underflow;比较器的 f1 是选中的索引;没有的填 0)
//     FPCINT_mac:vld  scale  a[0] … a[N-1]  b[0] … b[N-1]  out  overflow  underflow
//   期望值是 formal/AivadoFormal/FpScalar.lean、FpConv.lean、FpCint.lean 里的模型算的。运行参数 +vecdir=<目录>。
//
//   做法同 tb_fp_lean.v:每拍喂一行,按各模块的拍数(LAT)之后比。组合模块 LAT = 0、输出寄存 1 拍的 LAT = 1;
//   common_fp_fpcint_mac_top 是 $clog2(TIN)+6。跑法:formal/cosim/run_fp2.sh。
//=================================================================

// 一个标量模块 + 它的向量文件和记分板。
module sc_chk #(
    parameter KIND = 0,             // 见下面 generate 里的分支
    parameter LAT  = 1,             // 输入到输出的拍数:组合 0,输出寄存 1
    parameter CHK_F = 3,            // bit0:比 f1;bit1:比 f2
    parameter [8*16-1:0] NAME = "mul16"
)(
    input             clk,
    input             rst_n,
    output reg        done,
    output reg [31:0] nvec,
    output reg [31:0] nfail
);
    reg  [19:0] a, b;
    wire [19:0] out;
    wire        f1, f2;
    wire [15:0] o16;
    wire [19:0] o20;
    wire        g1, g2;             // 模块引出的两个标志(没有的接 0)

    generate
        if (KIND == 0) begin : g_mul16
            common_fp_appx_fp16multfp16_out_fp16 dut (.clk(clk), .A(a[15:0]), .B(b[15:0]), .out(o16), .overflow(g1), .underflow(g2));
            assign out = {4'd0, o16};
        end else if (KIND == 1) begin : g_mul16c
            common_fp_appx_fp16multfp16_out_fp16_comb dut (.A(a[15:0]), .B(b[15:0]), .out(o16), .overflow(g1), .underflow(g2));
            assign out = {4'd0, o16};
        end else if (KIND == 2) begin : g_add16
            common_fp_appx_fp16addfp16_out_fp16 dut (.clk(clk), .A(a[15:0]), .B(b[15:0]), .out(o16), .overflow(g1), .underflow(g2));
            assign out = {4'd0, o16};
        end else if (KIND == 3) begin : g_add16c
            common_fp_appx_fp16addfp16_out_fp16_comb dut (.A(a[15:0]), .B(b[15:0]), .out(o16), .overflow(g1), .underflow(g2));
            assign out = {4'd0, o16};
        end else if (KIND == 4) begin : g_mul20
            common_fp_appx_fp20multfp20_out_fp20 dut (.clk(clk), .A(a), .B(b), .out(o20));
            assign out = o20; assign g1 = 1'b0; assign g2 = 1'b0;
        end else if (KIND == 5) begin : g_mul20c
            common_fp_appx_fp20multfp20_out_fp20_comb dut (.clk(clk), .A(a), .B(b), .out(o20));
            assign out = o20; assign g1 = 1'b0; assign g2 = 1'b0;
        end else if (KIND == 6) begin : g_add20
            common_fp_appx_fp20addfp20_out_fp20 dut (.clk(clk), .A(a), .B(b), .out(o20), .overflow(g1), .underflow(g2));
            assign out = o20;
        end else if (KIND == 7) begin : g_add20c
            common_fp_appx_fp20addfp20_out_fp20_comb dut (.clk(clk), .A(a), .B(b), .out(o20), .overflow(g1), .underflow(g2));
            assign out = o20;
        end else if (KIND == 8) begin : g_mul20x
            common_fp_appx_extra3bit_fp20multfp20_out_fp20 dut (.clk(clk), .A(a), .B(b), .out(o20), .overflow(g1), .underflow(g2));
            assign out = o20;
        end else if (KIND == 9) begin : g_f16to20
            common_fp_fp16_to_fp20_comb dut (.FP16_i(a[15:0]), .FP20_o(o20));
            assign out = o20; assign g1 = 1'b0; assign g2 = 1'b0;
        end else if (KIND == 10) begin : g_f20to16
            common_fp_fp20_to_fp16 dut (.clk(clk), .rst_n(rst_n), .FP20_i(a), .FP16_o(o16));
            assign out = {4'd0, o16}; assign g1 = 1'b0; assign g2 = 1'b0;
        end else if (KIND == 11) begin : g_f20to16c
            common_fp_fp20_to_fp16_comb dut (.FP20_i(a), .FP16_o(o16));
            assign out = {4'd0, o16}; assign g1 = 1'b0; assign g2 = 1'b0;
        end else if (KIND == 12) begin : g_cmp
            common_fp_fp16_argmax_comb #(.NUM(2)) dut (.A_index(1'b0), .B_index(1'b1), .A(a[15:0]), .B(b[15:0]),
                                                        .out(o16), .larger_index(g1));
            assign out = {4'd0, o16}; assign g2 = 1'b0;
        end else if (KIND == 13) begin : g_exp
            common_fp_exp_negative_fp16_comb dut (.in(a[15:0]), .underflow(g2), .out(o20));
            assign out = o20; assign g1 = 1'b0;
        end else begin : g_rsqrt
            ln_fp20_recip_sqrt dut (.clk(clk), .rst_n(rst_n), .in(a), .out(o20));
            assign out = o20; assign g1 = 1'b0; assign g2 = 1'b0;
        end
    endgenerate
    assign f1 = g1;
    assign f2 = g2;

    // 记分板:最近 8 行的期望值(LAT 最大是 5:平方根倒数)
    reg [19:0] e_out [0:7];
    reg        e_f1  [0:7];
    reg        e_f2  [0:7];

    integer fd, r, cnt, sent, k, tail;
    reg     eof;
    reg [19:0] w;
    reg [8*512-1:0] dir;
    reg [8*600-1:0] fname;

    initial begin
        done = 0; nvec = 0; nfail = 0; cnt = 0; sent = 0; eof = 0; tail = 0; a = 0; b = 0;
        if (!$value$plusargs("vecdir=%s", dir)) begin
            $display("usage: +vecdir=<directory with the vector files>"); $finish;
        end
        $sformat(fname, "%0s/%0s.txt", dir, NAME);
        fd = $fopen(fname, "r");
        if (fd == 0) begin $display("cannot open %0s", fname); $finish; end
    end

    always @(posedge clk) if (rst_n && !done) begin
        // 1) 比:第 k 行在第 k 个沿上喂进去,结果在第 k+LAT 个沿之后稳定;这里读到的是沿之前的值
        if (cnt > LAT) begin
            k = cnt - LAT - 1;
            if (k < sent) begin
                nvec = nvec + 1;
                if (out !== e_out[k % 8] || (CHK_F[0] && f1 !== e_f1[k % 8]) || (CHK_F[1] && f2 !== e_f2[k % 8])) begin
                    nfail = nfail + 1;
                    if (nfail <= 5)
                        $display("FP2 MISMATCH %0s kind %0d line %0d: rtl out=%05h f1=%0d f2=%0d | lean out=%05h f1=%0d f2=%0d",
                                 NAME, KIND, k + 1, out, f1, f2, e_out[k % 8], e_f1[k % 8], e_f2[k % 8]);
                end
            end
        end
        // 2) 喂下一行
        if (!eof) begin
            r = $fscanf(fd, "%h", w);
            if (r != 1) begin
                eof = 1; a <= 0; b <= 0;
            end else begin
                a <= w;
                r = $fscanf(fd, "%h", w); b <= w;
                r = $fscanf(fd, "%h", w); e_out[sent % 8] = w;
                r = $fscanf(fd, "%h", w); e_f1[sent % 8] = w[0];
                r = $fscanf(fd, "%h", w); e_f2[sent % 8] = w[0];
                sent = sent + 1;
            end
        end else begin
            tail = tail + 1;
            if (tail > LAT + 2) done <= 1;
        end
        cnt = cnt + 1;
    end
endmodule

// 一个 common_fp_fpcint_mac_top + 它的向量文件和记分板。
module fim_chk #(
    parameter N    = 16,            // 路数(TIN)
    parameter LAT  = 10,            // vld_i → vld_o 的拍数:$clog2(TIN)+6
    parameter [8*16-1:0] NAME = "fim_16"
)(
    input             clk,
    input             rst_n,
    output reg        done,
    output reg [31:0] nvec,
    output reg [31:0] nfail,        // out / overflow / underflow 不一致的行数
    output reg [31:0] nvld          // vld_o 不一致的行数
);
    reg  [16*N-1:0] a_bus;
    reg  [4*N-1:0]  b_bus;
    reg  [15:0]     scale;
    reg             vld_i;
    wire [19:0]     out;
    wire            ovf, unf, vld_o;

    common_fp_fpcint_mac_top #(.TIN(N)) dut (
        .clk(clk), .rst_n(rst_n), .a_i(a_bus), .b_i(b_bus), .vld_i(vld_i), .wt_scale_i(scale),
        .vld_o(vld_o), .underflow_o(unf), .overflow_o(ovf), .out_o(out));

    // 记分板:最近 16 行的期望值(LAT 最大是 12)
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
        vld_i = 0; a_bus = 0; b_bus = 0; scale = 0;
        if (!$value$plusargs("vecdir=%s", dir)) begin
            $display("usage: +vecdir=<directory with the vector files>"); $finish;
        end
        $sformat(fname, "%0s/%0s.txt", dir, NAME);
        fd = $fopen(fname, "r");
        if (fd == 0) begin $display("cannot open %0s", fname); $finish; end
    end

    always @(posedge clk) if (rst_n && !done) begin
        if (cnt > LAT) begin
            k = cnt - LAT - 1;
            if (k < sent) begin
                nvec = nvec + 1;
                if (out !== e_out[k % 16] || ovf !== e_ovf[k % 16] || unf !== e_unf[k % 16]) begin
                    nfail = nfail + 1;
                    if (nfail <= 5)
                        $display("FP2 MISMATCH %0s line %0d: rtl out=%05h ovf=%0d unf=%0d | lean out=%05h ovf=%0d unf=%0d",
                                 NAME, k + 1, out, ovf, unf, e_out[k % 16], e_ovf[k % 16], e_unf[k % 16]);
                end
                if (vld_o !== e_vld[k % 16]) begin
                    nvld = nvld + 1;
                    if (nvld <= 5)
                        $display("FP2 MISMATCH %0s line %0d: rtl vld_o=%0d | lean vld=%0d", NAME, k + 1, vld_o, e_vld[k % 16]);
                end
            end
        end
        if (!eof) begin
            r = $fscanf(fd, "%h", w);
            if (r != 1) begin
                eof = 1; vld_i <= 0; a_bus <= 0; b_bus <= 0; scale <= 0;
            end else begin
                vld_i <= w[0];
                e_vld[sent % 16] = w[0];
                r = $fscanf(fd, "%h", w); scale <= w[15:0];
                for (i = 0; i < N; i = i + 1) begin
                    r = $fscanf(fd, "%h", w);
                    a_bus[16*i +: 16] <= w[15:0];
                end
                for (i = 0; i < N; i = i + 1) begin
                    r = $fscanf(fd, "%h", w);
                    b_bus[4*i +: 4] <= w[3:0];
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

module tb_fp2_lean;
    reg clk = 0, rst_n = 0;
    always #5 clk = ~clk;
    initial begin #23 rst_n = 1; end

    localparam NS = 15;             // 标量实例数
    localparam NF = 4;              // FPCINT_mac 实例数
    wire [NS+NF-1:0] done;
    wire [31:0] nvec  [0:NS+NF-1];
    wire [31:0] nfail [0:NS+NF-1];
    wire [31:0] nvld  [0:NF-1];

    sc_chk #(.KIND(0),  .LAT(1), .CHK_F(3), .NAME("mul16"))   s0  (clk, rst_n, done[0],  nvec[0],  nfail[0]);
    sc_chk #(.KIND(1),  .LAT(0), .CHK_F(3), .NAME("mul16"))   s1  (clk, rst_n, done[1],  nvec[1],  nfail[1]);
    sc_chk #(.KIND(2),  .LAT(1), .CHK_F(3), .NAME("add16"))   s2  (clk, rst_n, done[2],  nvec[2],  nfail[2]);
    sc_chk #(.KIND(3),  .LAT(0), .CHK_F(3), .NAME("add16"))   s3  (clk, rst_n, done[3],  nvec[3],  nfail[3]);
    sc_chk #(.KIND(4),  .LAT(1), .CHK_F(0), .NAME("mul20"))   s4  (clk, rst_n, done[4],  nvec[4],  nfail[4]);
    sc_chk #(.KIND(5),  .LAT(0), .CHK_F(0), .NAME("mul20"))   s5  (clk, rst_n, done[5],  nvec[5],  nfail[5]);
    sc_chk #(.KIND(6),  .LAT(1), .CHK_F(3), .NAME("add20"))   s6  (clk, rst_n, done[6],  nvec[6],  nfail[6]);
    sc_chk #(.KIND(7),  .LAT(0), .CHK_F(3), .NAME("add20"))   s7  (clk, rst_n, done[7],  nvec[7],  nfail[7]);
    sc_chk #(.KIND(8),  .LAT(1), .CHK_F(3), .NAME("mul20x"))  s8  (clk, rst_n, done[8],  nvec[8],  nfail[8]);
    sc_chk #(.KIND(9),  .LAT(0), .CHK_F(0), .NAME("f16to20")) s9  (clk, rst_n, done[9],  nvec[9],  nfail[9]);
    sc_chk #(.KIND(10), .LAT(1), .CHK_F(0), .NAME("f20to16")) s10 (clk, rst_n, done[10], nvec[10], nfail[10]);
    sc_chk #(.KIND(11), .LAT(0), .CHK_F(0), .NAME("f20to16")) s11 (clk, rst_n, done[11], nvec[11], nfail[11]);
    sc_chk #(.KIND(12), .LAT(0), .CHK_F(1), .NAME("cmp16"))   s12 (clk, rst_n, done[12], nvec[12], nfail[12]);
    sc_chk #(.KIND(13), .LAT(0), .CHK_F(2), .NAME("expneg"))  s13 (clk, rst_n, done[13], nvec[13], nfail[13]);

    sc_chk #(.KIND(14), .LAT(5), .CHK_F(0), .NAME("rsqrt"))   s14 (clk, rst_n, done[14], nvec[14], nfail[14]);

    fim_chk #(.N(8),  .LAT(9),  .NAME("fim_8"))  m0 (clk, rst_n, done[15], nvec[15], nfail[15], nvld[0]);
    fim_chk #(.N(16), .LAT(10), .NAME("fim_16")) m1 (clk, rst_n, done[16], nvec[16], nfail[16], nvld[1]);
    fim_chk #(.N(32), .LAT(11), .NAME("fim_32")) m2 (clk, rst_n, done[17], nvec[17], nfail[17], nvld[2]);
    fim_chk #(.N(64), .LAT(12), .NAME("fim_64")) m3 (clk, rst_n, done[18], nvec[18], nfail[18], nvld[3]);

    integer i, tv, tf, tw;
    initial begin
        wait (&done);
        tv = 0; tf = 0; tw = 0;
        for (i = 0; i < NS + NF; i = i + 1) begin tv = tv + nvec[i]; tf = tf + nfail[i]; end
        for (i = 0; i < NF; i = i + 1) tw = tw + nvld[i];
        for (i = 0; i < NS + NF; i = i + 1)
            $display("lean_fp2: instance %0d: %0d lines, %0d mismatches", i, nvec[i], nfail[i]);
        $display("lean_fp2: %0d instances, %0d lines; out/flags mismatches %0d; FPCINT_mac vld_o mismatches %0d",
                 NS + NF, tv, tf, tw);
        if (tf == 0 && tw == 0 && tv > 0) $display("LEAN-COSIM fp2: PASS");
        else                              $display("LEAN-COSIM fp2: FAIL");
        $finish;
    end
endmodule
