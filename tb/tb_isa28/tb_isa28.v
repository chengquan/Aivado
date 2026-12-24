//-----------------------------------------------------------------
// tb_isa28 —— isa28_fetch_dec 与 Python 模型对拍
// 向量由 gen_vectors.py 生成:真实 ELF 干净字 + 单/双位翻转 + 噪声
//-----------------------------------------------------------------
`timescale 1ns / 1ps
module tb_isa28;

localparam MAX = 32768;
`include "nvec.vh"          // 生成器写的 `define ISA28_NVEC(见 gen_vectors.py)

reg [63:0] raw_mem  [0:MAX-1];
reg [63:0] exp_inst [0:MAX-1];
reg [3:0]  exp_flag [0:MAX-1];   // {fatal, corrected}

reg  [63:0] raw_r;
wire [63:0] inst_w;
wire        corrected_w;
wire        fatal_w;

isa28_fetch_dec u_dut
(
     .raw_i(raw_r)
    ,.inst_o(inst_w)
    ,.corrected_o(corrected_w)
    ,.fatal_o(fatal_w)
);

integer i, n, errs;

initial begin
    for (i = 0; i < MAX; i = i + 1) begin
        raw_mem[i]  = 64'hx;
        exp_inst[i] = 64'hx;
        exp_flag[i] = 4'hx;
    end
    $readmemh("raw.hex",      raw_mem);
    $readmemh("exp_inst.hex", exp_inst);
    $readmemh("exp_flag.hex", exp_flag);

    //   向量条数用生成器显式写出的 `ISA28_NVEC`,不靠"数到第一个 X"——
    //     那个哨兵依赖 4-state,Verilator 是 2-state 时失效(n 被当成 32768,
    //     尾巴全算成不一致)。宏不在时退回扫 X 的做法。
`ifdef ISA28_NVEC
    n = `ISA28_NVEC;
`else
    n = 0;
    while (n < MAX && raw_mem[n] !== 64'hx)
        n = n + 1;
`endif
    if (n <= 0 || n > MAX) begin
        $display("tb_isa28 FAIL: 向量条数 %0d 不合法(MAX=%0d)—— 先跑 gen_vectors.py", n, MAX);
        $finish;
    end

    errs = 0;
    for (i = 0; i < n; i = i + 1) begin
        raw_r = raw_mem[i];
        #1;
        if (inst_w !== exp_inst[i] ||
            {2'b0, fatal_w, corrected_w} !== exp_flag[i]) begin
            errs = errs + 1;
            if (errs <= 5)
                $display("MISMATCH @%0d raw=%016x  inst=%016x/%016x  flag=%x/%x",
                         i, raw_r, inst_w, exp_inst[i],
                         {fatal_w, corrected_w}, exp_flag[i]);
        end
    end

    if (errs == 0)
        $display("tb_isa28 PASS: %0d 向量全部与 Python 模型逐位一致", n);
    else
        $display("tb_isa28 FAIL: %0d/%0d 不一致", errs, n);
    $finish;
end

endmodule
