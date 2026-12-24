`timescale 1ns/1ps
//=================================================================
// tb_gelu_lean.v —— 矩阵乘输出侧的 GELU 单元 gemm_gelu(ops/gemm/gemm_gelu.v)对 Lean 模型(formal/AivadoFormal/Gelu.lean)。
//   向量由 i8ref gelu-vectors 生成(+vecdir=<目录>):
//     gelu_all.txt  全部 65536 个输入(en = 1、不加 bias),每行  x y —— 16 路一拍,4096 拍把每个输入都过一遍;
//     gelu_mix.txt  随机的拍:一行开关  en bias_en,后面 16 行  x bias y。
//   查三件事:
//     ① gemm_gelu 的每一路输出逐位等于期望值;
//     ② out_vld 正好是 in_vld 晚 LAT 拍(默认 5,编译宏 GELU_PIPE7 时 7)—— 每一拍都比,不只在有数据的时候;
//     ③ 仓库自己的组合参考模型 gemm_gelu_comb 在第一段向量上也等于期望值(它没有 bias)。
//   +gap=<0..127>  每拍有 gap/128 的概率不给 in_vld(这时输入口上放随机数,不该漏到输出去);+seed=<n>;+maxshow=<n>。
//   输入在时钟下降沿改,被测设计在上升沿采。跑法:formal/cosim/run_gelu.sh。判据行:LEAN-COSIM gelu: PASS / FAIL。
//=================================================================
module tb_gelu_lean;
    localparam integer T = 16;
`ifdef GELU_PIPE7
    localparam integer LAT = 7;
`else
    localparam integer LAT = 5;
`endif
    localparam integer QN = 16;

    reg clk = 0, rst_n = 0;
    always #5 clk = ~clk;

    reg                en = 0, bias_en = 0, in_vld = 0;
    reg  [T*16-1:0]    bias_dat = 0, in_dat = 0;
    wire               out_vld;
    wire [T*16-1:0]    out_dat;
    gemm_gelu #(.TOUT(T), .FP_DW(16)) dut (
        .clk(clk), .rst_n(rst_n), .en(en), .bias_en(bias_en), .bias_dat(bias_dat),
        .in_vld(in_vld), .in_dat(in_dat), .out_vld(out_vld), .out_dat(out_dat)
    );
    reg  [T*16-1:0]    c_in = 0;
    wire [T*16-1:0]    c_out;
    gemm_gelu_comb #(.TOUT(T), .FP_DW(16)) ucomb (.en(1'b1), .in_dat(c_in), .out_dat(c_out));

    // 期望值的队列(固定延迟,最多 LAT 拍在途)和 in_vld 的移位寄存器
    reg [T*16-1:0] q_exp [0:QN-1];
    reg [T*16-1:0] q_in  [0:QN-1];
    integer q_wp = 0, q_rp = 0;
    reg [15:0] vsr = 0;
    integer n_beats = 0, n_out = 0, n_bad_lane = 0, n_bad_vld = 0, n_bad_comb = 0, n_comb = 0, n_gap = 0, shown = 0, maxshow = 10;
    integer gap = 0, seed = 1, i, fd, rc, k;
    reg [31:0] lfsr;
    reg [15:0] vx, vb, vy;
    integer    ven, vbe;
    reg [T*16-1:0] exp_now, x_now, b_now;
    string vecdir;

    task step_lfsr; begin
        for (k = 0; k < 9; k = k + 1) lfsr = {lfsr[30:0], lfsr[31] ^ lfsr[21] ^ lfsr[1] ^ lfsr[0]};
    end endtask

    // ②③ 每拍比
    always @(posedge clk) if (rst_n) begin
        if (out_vld !== vsr[LAT-1]) begin
            n_bad_vld = n_bad_vld + 1;
            if (shown < maxshow) begin shown = shown + 1; $display("MISMATCH out_vld=%b, in_vld %0d cycles earlier was %b (t=%0t)", out_vld, LAT, vsr[LAT-1], $time); end
        end
        if (out_vld) begin
            n_out = n_out + 1;
            for (i = 0; i < T; i = i + 1)
                if (out_dat[i*16 +: 16] !== q_exp[q_rp % QN][i*16 +: 16]) begin
                    n_bad_lane = n_bad_lane + 1;
                    if (shown < maxshow) begin
                        shown = shown + 1;
                        $display("MISMATCH beat %0d lane %0d: x=%h rtl=%h lean=%h", n_out - 1, i, q_in[q_rp % QN][i*16 +: 16], out_dat[i*16 +: 16], q_exp[q_rp % QN][i*16 +: 16]);
                    end
                end
            q_rp = q_rp + 1;
        end
        vsr <= {vsr[14:0], in_vld};
    end

    // 送一拍(前面可能空几拍);在下降沿改输入
    task send; input do_comb; begin
        step_lfsr;
        while ({25'd0, lfsr[14:8]} < gap) begin
            @(negedge clk); in_vld = 0; in_dat = {T{lfsr[15:0] ^ 16'h5a5a}} ^ {(T*16/32){lfsr}}; en = lfsr[3]; bias_en = lfsr[4]; bias_dat = {(T*16/32){~lfsr}};
            n_gap = n_gap + 1;
            step_lfsr;
        end
        @(negedge clk);
        in_vld = 1; in_dat = x_now; bias_dat = b_now; en = ven[0]; bias_en = vbe[0];
        q_exp[q_wp % QN] = exp_now; q_in[q_wp % QN] = x_now; q_wp = q_wp + 1;
        n_beats = n_beats + 1;
        if (do_comb) begin
            c_in = x_now;
            #1;
            n_comb = n_comb + 1;
            if (c_out !== exp_now) begin
                n_bad_comb = n_bad_comb + 1;
                if (shown < maxshow) begin shown = shown + 1; $display("MISMATCH comb model beat %0d: x=%h comb=%h lean=%h", n_beats - 1, x_now, c_out, exp_now); end
            end
        end
    end endtask

    initial begin
        if (!$value$plusargs("vecdir=%s", vecdir)) begin $display("usage: +vecdir=<dir with gelu_all.txt, gelu_mix.txt>"); $finish; end
        if (!$value$plusargs("gap=%d", gap)) gap = 0;
        if (!$value$plusargs("seed=%d", seed)) seed = 1;
        if (!$value$plusargs("maxshow=%d", maxshow)) maxshow = 10;
        lfsr = 32'h1234_5678 ^ (seed * 32'h9E37_79B9); if (lfsr == 0) lfsr = 32'h1;
        repeat (4) @(negedge clk);
        rst_n = 1;
        repeat (2) @(negedge clk);

        // 第一段:全部 65536 个输入,16 个一拍
        fd = $fopen({vecdir, "/gelu_all.txt"}, "r");
        if (fd == 0) begin $display("cannot open %s/gelu_all.txt", vecdir); $finish; end
        rc = 2;
        while (rc == 2) begin
            for (i = 0; i < T && rc == 2; i = i + 1) begin
                rc = $fscanf(fd, "%h %h", vx, vy);
                if (rc == 2) begin x_now[i*16 +: 16] = vx; exp_now[i*16 +: 16] = vy; end
            end
            if (rc == 2) begin b_now = {T{16'h3C00}}; ven = 1; vbe = 0; send(1); end
        end
        $fclose(fd);
        // 第二段:随机的拍
        fd = $fopen({vecdir, "/gelu_mix.txt"}, "r");
        if (fd == 0) begin $display("cannot open %s/gelu_mix.txt", vecdir); $finish; end
        rc = $fscanf(fd, "%d %d", ven, vbe);
        while (rc == 2) begin
            for (i = 0; i < T; i = i + 1) begin
                rc = $fscanf(fd, "%h %h %h", vx, vb, vy);
                x_now[i*16 +: 16] = vx; b_now[i*16 +: 16] = vb; exp_now[i*16 +: 16] = vy;
            end
            send(0);
            rc = $fscanf(fd, "%d %d", ven, vbe);
        end
        $fclose(fd);
        @(negedge clk); in_vld = 0;
        repeat (LAT + 4) @(negedge clk);
        $display("lean_gelu: latency %0d | beats sent %0d (idle cycles in between %0d), beats out %0d | lane mismatches %0d | out_vld timing errors %0d | gemm_gelu_comb checked on %0d beats, mismatches %0d",
                 LAT, n_beats, n_gap, n_out, n_bad_lane, n_bad_vld, n_comb, n_bad_comb);
        if (n_beats > 4096 && n_out == n_beats && n_bad_lane == 0 && n_bad_vld == 0 && n_bad_comb == 0) $display("LEAN-COSIM gelu: PASS");
        else $display("LEAN-COSIM gelu: FAIL");
        $finish;
    end
endmodule
