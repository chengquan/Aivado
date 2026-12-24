`timescale 1ns/1ps
`include "CONV_defines.vh"
//=================================================================
// tb_dw_mac_array -- depthwise MAC 阵列的逐位对拍。
//   golden 用与 common_core_requant(pc_mode=1)【同一套整数算法】在 tb 里独立算一遍,
//   然后逐字节比。随机激励 + 边界值(±127/±128 饱和、shift=0、bias 极值)都覆盖。
//   跑法:bash src/operator/ops/dw/tb/run_dw.sh
//=================================================================
module tb_dw_mac_array;

`ifndef TB_DW_LANES
  `define TB_DW_LANES 64
`endif
`ifndef TB_DW_K
  `define TB_DW_K 3
`endif
`ifndef TB_DW_VEC
  `define TB_DW_VEC 400        // 送多少个窗口
`endif

    localparam LANES = `TB_DW_LANES;
    localparam K     = `TB_DW_K;
    localparam KK    = K * K;
    localparam DAT_DW = 8, WT_DW = 8, ACC_DW = 32, MULT_DW = 18, BIAS_DW = 16;
    localparam NVEC  = `TB_DW_VEC;

    reg clk = 0, rst_n = 0;
    always #5 clk = ~clk;

    reg                        in_vld;
    reg  [LANES*KK*DAT_DW-1:0] win;
    reg  [LANES*KK*WT_DW-1:0]  wt;
    reg  [LANES*MULT_DW-1:0]   mult_i;
    reg  [LANES*BIAS_DW-1:0]   bias_i;
    reg  [LANES*5-1:0]         shift_i;
    reg                        relu;
    wire                       out_vld;
    wire [LANES*DAT_DW-1:0]    out;

    dw_mac_array #(.DW_LANES(LANES), .K(K), .DAT_DW(DAT_DW), .WT_DW(WT_DW),
                   .ACC_DW  (ACC_DW), .MULT_DW(MULT_DW), .BIAS_DW(BIAS_DW)) dut (
                   .clk     (clk),
                   .rst_n   (rst_n),
                   .in_vld  (in_vld),
                   .win     (win),
                   .wt      (wt),
                   .mult_i  (mult_i),
                   .bias_i  (bias_i),
                   .shift_i (shift_i),
                   .relu    (relu),
                   .out_vld (out_vld),
                   .out     (out));

    // ---- golden:与 common_core_requant mode1 逐位一致 ----
    function integer requant_pc;
        input integer acc; input integer m; input integer b; input integer s; input integer rl;  // 累加和 / 乘数 / 偏置 / 右移位数 / ReLU
        integer prod, rb, sh;
        begin
            prod = acc * m;
            rb   = (s == 0) ? 0 : (1 <<< (s - 1));
            sh   = ((prod + rb) >>> s) + b;
            if (rl && sh < 0) sh = 0;
            if      (sh >  127) requant_pc =  127;
            else if (sh < -128) requant_pc = -128;
            else                requant_pc =  sh;
        end
    endfunction

    function integer s8; input integer v; integer t;
        begin t = v & 8'hFF; if (t >= 128) t = t - 256; s8 = t; end
    endfunction

    // 每个向量的 golden(用队列存,和流水线延迟对齐)
    integer gold [0:NVEC-1][0:LANES-1];
    integer vi, c, k, acc, dv, wv, errs, total, checked;
    integer m_of [0:LANES-1], b_of [0:LANES-1], s_of [0:LANES-1];
    reg [31:0] seed;

    // 驱动一个向量:随机像素/权重,per-channel 参数每个向量重抽一次
    task drive; input integer idx;
        integer cc, kk_, a;
        begin
            for (cc = 0; cc < LANES; cc = cc + 1) begin
                // 参数:mult 接近 2^shift,保证输出落在 INT8 有意义的范围;边界向量特意压极值
                if (idx < 4) begin
                    m_of[cc] = (idx == 0) ? 1 : ((idx == 1) ? 262143 : ((idx == 2) ? 1 : 180));
                    s_of[cc] = (idx == 0) ? 0 : ((idx == 1) ? 31 : ((idx == 2) ? 0 : 16));
                    b_of[cc] = (idx == 2) ? 32767 : ((idx == 3) ? -32768 : 0);
                end else begin
                    m_of[cc] = 150 + ($random(seed) % 120);
                    s_of[cc] = 14 + ($random(seed) % 5);
                    b_of[cc] = ($random(seed) % 17) - 8;
                end
                mult_i [cc*MULT_DW +: MULT_DW] = m_of[cc][MULT_DW-1:0];
                bias_i [cc*BIAS_DW +: BIAS_DW] = b_of[cc][BIAS_DW-1:0];
                shift_i[cc*5       +: 5      ] = s_of[cc][4:0];

                a = 0;
                for (kk_ = 0; kk_ < KK; kk_ = kk_ + 1) begin
                    // 前 4 个向量压饱和边界:全 ±127 / ±128
                    if (idx < 4) begin
                        dv = (idx[0]) ? 127 : -128;
                        wv = (idx[1]) ? 127 : -128;
                    end else begin
                        dv = s8($random(seed));
                        wv = s8($random(seed));
                    end
                    win[(cc*KK + kk_)*DAT_DW +: DAT_DW] = dv[DAT_DW-1:0];
                    wt [(cc*KK + kk_)*WT_DW  +: WT_DW ] = wv[WT_DW-1:0];
                    a = a + dv * wv;
                end
                gold[idx][cc] = requant_pc(a, m_of[cc], b_of[cc], s_of[cc], relu);
            end
        end
    endtask

    // 收结果:out_vld 比 in_vld 晚 2 拍,用计数器对齐
    integer oi;
    initial begin
        errs = 0; total = 0; checked = 0; oi = 0;
        @(posedge rst_n);
        forever begin
            @(posedge clk);
            if (out_vld) begin
                for (c = 0; c < LANES; c = c + 1) begin
                    dv = out[c*DAT_DW +: DAT_DW];
                    if (dv >= 128) dv = dv - 256;
                    total = total + 1;
                    if (dv !== gold[oi][c]) begin
                        if (errs < 12)
                            $display("[ERR] vec=%0d lane=%0d hw=%0d gold=%0d", oi, c, dv, gold[oi][c]);
                        errs = errs + 1;
                    end
                end
                checked = checked + 1;
                oi = oi + 1;
            end
        end
    end

    initial begin
        seed = 32'h1234_5678;
        relu = 0; in_vld = 0; win = 0; wt = 0; mult_i = 0; bias_i = 0; shift_i = 0;
        repeat (5) @(posedge clk);
        rst_n = 1;
        repeat (3) @(posedge clk);

        for (vi = 0; vi < NVEC; vi = vi + 1) begin
            relu = (vi >= NVEC / 2);   // 后半程开 relu,两条路径都覆盖
            drive(vi);
            in_vld = 1;
            @(posedge clk);
        end
        in_vld = 0;
        repeat (8) @(posedge clk);

        $display("[tb_dw] LANES=%0d K=%0d vectors=%0d checked=%0d outputs=%0d errors=%0d",
                 LANES, K, NVEC, checked, total, errs);
        if (errs == 0 && checked == NVEC)
            $display("===== DEPTHWISE MAC ARRAY PASS (%0d/%0d byte-exact) =====", total, total);
        else
            $display("##### DEPTHWISE MAC ARRAY FAIL (errors=%0d, checked=%0d/%0d) #####",
                     errs, checked, NVEC);
        $finish;
    end

    initial begin
        #500000;
        $display("##### TIMEOUT #####");
        $finish;
    end

endmodule
