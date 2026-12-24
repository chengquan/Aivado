// tb_dma_nest —— common_dma_nest 的单元台(run_dma_nest.sh):随机层表(含次数为 0 的层)、随机的 step 节奏,
//   每次运算从 clr 起数命令,直到 last_all 那条为止,和 DmaNest.lean 的总数(各层 rtlRad 之积,突发层 burst_rtl_rad)比;
//   每条命令的偏移 / last_all / blast / btail 由 bind 上去的 lean_dma_monitor 对着规格查。
//   CW 取 6(次数为 0 时一层走 2^6 = 64 次,跑得完);BURST_LEN 4、PIX_BYTES 32、三层(突发、行、组)。
//   判据行:TB-DMA-NEST: runs=… mismatched_totals=… | PASS / FAIL,加上 LEAN-MON dma 那两行。
`timescale 1ns/1ps
module tb_dma_nest;
    localparam NLVL = 3, BLVL = 0, CW = 6, LEN_W = 7, BL = 4, PB = 32;
    reg clk = 0, rst_n = 0, clr = 0, step = 0;
    reg  [NLVL*CW-1:0] lvl_n;
    reg  [NLVL*32-1:0] lvl_stride;
    wire [31:0] ofs;
    wire last_all, blast;
    wire [LEN_W-1:0] btail;
    always #5 clk = ~clk;

    common_dma_nest #(.NLVL(NLVL), .BLVL(BLVL), .CW(CW), .LEN_W(LEN_W), .BURST_LEN(BL), .PIX_BYTES(PB)) dut (
        .clk(clk), .rst_n(rst_n), .clr(clr), .step(step), .lvl_n(lvl_n), .lvl_stride(lvl_stride),
        .ofs(ofs), .last_all(last_all), .blast(blast), .btail(btail));

    // DmaNest.rtlRad / burst_rtl_rad
    function [31:0] rad(input integer i, input [CW-1:0] n);
        reg [CW-1:0] m;
        begin
            m = n - 1'b1;
            rad = (i == BLVL) ? (m >> 2) + 1 : m + 1;
        end
    endfunction

    integer run, k, cnt, want, bad = 0, zeros_seen = 0, seed = 1;
    reg done;
    initial begin
        if ($value$plusargs("seed=%d", seed)) ;
        k = $urandom(seed);   // 只在这里播种一次
        lvl_n = 0; lvl_stride = 0;
        repeat (3) @(posedge clk);
        rst_n = 1;
        for (run = 0; run < 300; run = run + 1) begin
            for (k = 0; k < NLVL; k = k + 1) begin
                // 大多数 1..9,少数 0(非法值:看它走 2^CW 次就结束)
                lvl_n[k*CW +: CW]      = ($urandom % 12 == 0) ? 0 : 1 + $urandom % 9;
                lvl_stride[k*32 +: 32] = $urandom;
                if (lvl_n[k*CW +: CW] == 0) zeros_seen = zeros_seen + 1;
            end
            want = rad(0, lvl_n[0 +: CW]) * rad(1, lvl_n[CW +: CW]) * rad(2, lvl_n[2*CW +: CW]);
            @(negedge clk); clr = 1; @(negedge clk); clr = 0;
            cnt = 0; done = 0;
            // 随机节奏地发 step(在下降沿定,下一个上升沿生效);发出的这条是 last_all 那条就结束
            while (!done) begin
                @(negedge clk);
                step = ($urandom % 3 != 0);
                #1;
                if (step) begin
                    cnt = cnt + 1;
                    if (last_all) done = 1;
                end
                if (cnt > 400000) begin $display("TB-DMA-NEST: run %0d did not end", run); bad = bad + 1; done = 1; end
            end
            @(negedge clk); step = 0;
            if (cnt != want) begin
                bad = bad + 1;
                if (bad <= 5) $display("TB-DMA-NEST: run %0d: %0d commands, spec %0d (n = %0d %0d %0d)", run, cnt, want,
                                       lvl_n[0 +: CW], lvl_n[CW +: CW], lvl_n[2*CW +: CW]);
            end
        end
        $display("TB-DMA-NEST: runs=%0d with a zero level=%0d mismatched_totals=%0d", run, zeros_seen, bad);
        if (bad == 0) $display("TB-DMA-NEST: PASS"); else $display("TB-DMA-NEST: FAIL");
        $finish;
    end
endmodule
