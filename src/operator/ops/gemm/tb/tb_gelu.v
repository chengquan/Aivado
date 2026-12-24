//-----------------------------------------------------------------
// tb_gelu.v -- gemm_gelu(流水版)对拍 gemm_gelu_comb(纯组合版)。
//
// 查什么:流水改动最常见的错是 valid 和数据错开一拍,上板只表现为输出全错、很难定位。这个台在仿真里直接比:
//   gemm_gelu_comb 是纯组合实现,与流水版共用同一套 FP16 原语和常数、没有任何流水结构;
//   流水版的每个 lane 必须逐位等于组合版,只差固定延迟 TB_LAT。
//
// 用法:
//   bash src/operator/ops/gemm/tb/run_gelu.sh              # 默认 5 级
//   LAT=7 DEFS=-DGELU_PIPE7 bash .../run_gelu.sh                     # 7 级
//   LAT=4 bash .../run_gelu.sh   # 负对照:故意把期望延迟设错一拍,tb 必须报 FAIL
//
//   TB_LAT   期望的流水延迟(拍)。默认 5。
//   TB_VEC   随机向量数。默认 2000。
//   TB_TOUT  lane 数。默认 16(psddr 线是 TOUT_T16)。
//-----------------------------------------------------------------
`timescale 1ns/1ps

`ifndef TB_LAT
  `define TB_LAT 5
`endif
`ifndef TB_VEC
  `define TB_VEC 2000
`endif
`ifndef TB_TOUT
  `define TB_TOUT 16
`endif

module tb_gelu;
    localparam TOUT  = `TB_TOUT;
    localparam FP_DW = 16;
    localparam LAT   = `TB_LAT;
    localparam NVEC  = `TB_VEC;

    reg clk = 1'b0, rst_n = 1'b0;
    always #5 clk = ~clk;                    // 100MHz

    reg                  en = 1'b1;
    reg                  in_vld = 1'b0;
    reg [TOUT*FP_DW-1:0] in_dat = {TOUT*FP_DW{1'b0}};

    // ---------------- DUT:流水版 ----------------
    wire                  p_vld;
    wire [TOUT*FP_DW-1:0] p_dat;
    gemm_gelu #(
        .TOUT  (TOUT),
        .FP_DW (FP_DW)
    ) u_dut
    (
        .clk      (clk),
        .rst_n    (rst_n),
        .en       (en),
        // 组合版没有 bias 口 -> 对拍时旁路 bias
        .bias_en  (1'b0),
        .bias_dat ({TOUT*FP_DW{1'b0}}),
        .in_vld   (in_vld),
        .in_dat   (in_dat),
        .out_vld  (p_vld),
        .out_dat  (p_dat)
    );

    // ---------------- 判据:纯组合版 ----------------
    wire [TOUT*FP_DW-1:0] c_dat;
    gemm_gelu_comb #(
        .TOUT  (TOUT),
        .FP_DW (FP_DW)
    ) u_ref
    (
        .en      (en),
        .in_dat  (in_dat),
        .out_dat (c_dat)
    );

    // 组合结果打 LAT 拍,和流水版输出对齐
    reg [TOUT*FP_DW-1:0] ref_pipe [0:LAT-1];
    reg [LAT-1:0]        vld_pipe;
    integer k;
    always @(posedge clk) begin
        for (k = LAT - 1; k > 0; k = k - 1) begin
            ref_pipe[k] <= ref_pipe[k-1];
            vld_pipe[k] <= vld_pipe[k-1];
        end
        ref_pipe[0] <= c_dat;
        vld_pipe[0] <= in_vld;
    end

    integer errors = 0, checked = 0, vld_mismatch = 0;
    integer i, lane;
    reg [15:0] got, exp;

    // 比对:流水版 out_vld 拉高时,必须等于【LAT 拍前】那笔输入的组合结果
    always @(posedge clk) begin
        if (rst_n) begin
            if (p_vld !== vld_pipe[LAT-1]) vld_mismatch = vld_mismatch + 1;
            if (p_vld) begin
                checked = checked + 1;
                for (lane = 0; lane < TOUT; lane = lane + 1) begin
                    got = p_dat      [lane*FP_DW +: 16];
                    exp = ref_pipe[LAT-1][lane*FP_DW +: 16];
                    if (got !== exp) begin
                        if (errors < 10)
                            $display("[tb_gelu] MISMATCH vec=%0d lane=%0d got=%04x exp=%04x",
                                     checked, lane, got, exp);
                        errors = errors + 1;
                    end
                end
            end
        end
    end

    // ---------------- 激励 ----------------
    // FP16 位模式随机,但避开 NaN/Inf(指数全 1):那些在近似原语里本就无定义,
    // 不是流水对拍要验的东西。
    function [15:0] rand_fp16;
        reg [15:0] v;
        begin
            v = $random;
            if (v[14:10] == 5'h1F) v[14:10] = 5'h1E;   // 压掉 NaN/Inf
            rand_fp16 = v;
        end
    endfunction

    initial begin
        repeat (4) @(posedge clk);
        rst_n = 1'b1;
        repeat (2) @(posedge clk);

        for (i = 0; i < NVEC; i = i + 1) begin
            for (lane = 0; lane < TOUT; lane = lane + 1)
                in_dat[lane*FP_DW +: 16] = rand_fp16();
            // 每 17 笔插一个空拍,顺带验 valid 缝隙不会错位
            in_vld = ((i % 17) != 16);
            en     = 1'b1;
            @(posedge clk);
        end

        // en=0 旁路直通也要验(应原样输出 x)
        for (i = 0; i < 64; i = i + 1) begin
            for (lane = 0; lane < TOUT; lane = lane + 1)
                in_dat[lane*FP_DW +: 16] = rand_fp16();
            in_vld = 1'b1; en = 1'b0;
            @(posedge clk);
        end

        in_vld = 1'b0;
        repeat (LAT + 8) @(posedge clk);

        $display("[tb_gelu] TOUT=%0d LAT=%0d vectors=%0d checked=%0d errors=%0d vld_mismatch=%0d",
                 TOUT, LAT, NVEC, checked, errors, vld_mismatch);
        if (checked == 0) begin
            $display("===== GELU FAIL (checked=0 -- tb 没产生任何比对,这次运行无效) =====");
            $finish;
        end
        if (errors == 0 && vld_mismatch == 0)
            $display("===== GELU PASS (%0d/%0d beats bit-exact vs gemm_gelu_comb, LAT=%0d) =====",
                     checked, checked, LAT);
        else
            $display("===== GELU FAIL (errors=%0d vld_mismatch=%0d) =====", errors, vld_mismatch);
        $finish;
    end

    initial begin
        #2_000_000;
        $display("===== GELU TIMEOUT =====");
        $finish;
    end
endmodule
