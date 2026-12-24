// lean_dma_monitor —— 公共 DMA 地址循环 common_dma_nest 的监视器:只读,文件末尾用 bind 挂到设计里【每一个】common_dma_nest
//   (各算子的 common_dma_rd / common_dma_wr 都例化一个)。
//   规格是 formal/AivadoFormal/DmaNest.lean:从 clr 起第 j 条命令处在编号 j 的状态(nest_run_rank),
//   编号按混合进位拆成各层的位 d_i(内层最低),于是
//     E1  偏移 ofs = Σ d_i · 步长_i (mod 2^32)                      (nest_ofs_eq;突发层的步长 = BURST_LEN · PIX_BYTES)
//     E2  last_all 恰好在第「总数 − 1」条上                        (nest_run_last;读 DMA 的 done、写 DMA 的 nonposted)
//     E3  blast 恰好在突发层的位 = 次数 − 1 的那几条上              (突发层的「一行最后一条」)
//     E4  一行最后一条的拍数 − 1 = (W − 1) mod BURST_LEN            (burst_rtl_tail;其余条的 BURST_LEN − 1 由 rd / wr 自己定)
//   监视器只用 common_dma_nest 的端口:自己数命令(step 那拍 +1,最后一条之后、clr 时回 0),各层的次数按 RTL 的位宽算
//   ((n − 1) mod 2^CW + 1,突发层 ((W − 1) >> log2 BURST_LEN) + 1,即 DmaNest.rtlRad / burst_rtl_rad),
//   位和期望值用除法、乘法直接算 —— 和 RTL 用加法累出 bias、比较 cnt == n − 1 的写法无关。
//   结束时每个实例打一行 LEAN-MON dma <实例>: … PASS / FAIL(没发过命令的实例不打)。
//   clr 时编号不在 0 上(一次运算被下一次的 start 打断)记为 interrupted,不算错。
module lean_dma_monitor #(
    parameter NLVL      = 3,
    parameter BLVL      = 0,
    parameter CW        = 16,
    parameter LEN_W     = 7,
    parameter BURST_LEN = 128,
    parameter PIX_BYTES = 32
) (
    input                  clk,
    input                  rst_n,
    input                  clr,
    input                  step,
    input  [NLVL*CW-1:0]   lvl_n,
    input  [NLVL*32-1:0]   lvl_stride,
    input  [31:0]          ofs,
    input                  last_all,
    input                  blast,
    input  [LEN_W-1:0]     btail
);
    localparam LOG2B = $clog2(BURST_LEN);
    localparam BI    = (BLVL < 0) ? 0 : BLVL;   // 数组下标用;BLVL < 0 时 E3 / E4 不查

    reg  [63:0] j;                 // 当前这条命令的编号(这次运算里已经发出的条数)
    reg  [63:0] r [0:NLVL-1];      // 各层次数(RTL 位宽下)
    reg  [63:0] s [0:NLVL-1];      // 各层步长
    reg  [63:0] d [0:NLVL-1];      // 编号 j 的混合进位拆分
    reg  [63:0] tot, q, eofs;
    reg  [CW-1:0] nm1;
    reg  [63:0] wtail;             // 突发层 (W − 1) mod BURST_LEN
    integer i;

    always @(*) begin
        tot = 64'd1;
        wtail = 64'd0;
        for (i = 0; i < NLVL; i = i + 1) begin
            nm1 = lvl_n[i*CW +: CW] - 1'b1;
            if (i == BLVL) begin
                r[i]  = {{(64-CW){1'b0}}, nm1} >> LOG2B;
                r[i]  = r[i] + 64'd1;
                s[i]  = BURST_LEN * PIX_BYTES;
                wtail = {{(64-CW){1'b0}}, nm1} & (BURST_LEN - 1);
            end else begin
                r[i]  = {{(64-CW){1'b0}}, nm1} + 64'd1;
                s[i]  = {32'd0, lvl_stride[i*32 +: 32]};
            end
            tot = tot * r[i];
        end
        q = j;
        eofs = 64'd0;
        for (i = 0; i < NLVL; i = i + 1) begin
            d[i] = q % r[i];
            q    = q / r[i];
            eofs = eofs + d[i] * s[i];
        end
    end

    wire is_last = (j + 64'd1 == tot);

    always @(posedge clk or negedge rst_n)
        if (~rst_n)     j <= 64'd0;
        else if (clr)   j <= 64'd0;
        else if (step)  j <= is_last ? 64'd0 : j + 64'd1;

    integer nstep = 0, nrun = 0, nintr = 0, nE1 = 0, nE2 = 0, nE3 = 0, nE4 = 0;
    always @(posedge clk) if (rst_n) begin
        if (clr && j != 64'd0) nintr = nintr + 1;
        if (!clr && step) begin
            nstep = nstep + 1;
            if (is_last) nrun = nrun + 1;
            if (ofs !== eofs[31:0]) begin
                nE1 = nE1 + 1;
                if (nE1 <= 3) $display("LEAN-MON dma E1 %m: command %0d of %0d: ofs=%h, spec %h", j, tot, ofs, eofs[31:0]);
            end
            if (last_all !== is_last) begin
                nE2 = nE2 + 1;
                if (nE2 <= 3) $display("LEAN-MON dma E2 %m: command %0d of %0d: last_all=%b", j, tot, last_all);
            end
            if (BLVL >= 0) begin
                if (blast !== (d[BI] + 64'd1 == r[BI])) begin
                    nE3 = nE3 + 1;
                    if (nE3 <= 3) $display("LEAN-MON dma E3 %m: command %0d: blast=%b, burst digit %0d of %0d", j, blast, d[BI], r[BI]);
                end
                if (blast && {{(64-LEN_W){1'b0}}, btail} !== wtail) begin
                    nE4 = nE4 + 1;
                    if (nE4 <= 3) $display("LEAN-MON dma E4 %m: command %0d: btail=%0d, spec %0d", j, btail, wtail);
                end
            end
        end
    end

    final if (nstep > 0) begin
        $display("LEAN-MON dma %m: commands=%0d runs=%0d interrupted=%0d | E1=%0d E2=%0d E3=%0d E4=%0d",
                 nstep, nrun, nintr, nE1, nE2, nE3, nE4);
        if (nE1 == 0 && nE2 == 0 && nE3 == 0 && nE4 == 0 && nrun > 0) $display("LEAN-MON dma %m: PASS");
        else                                                          $display("LEAN-MON dma %m: FAIL");
    end
endmodule

bind common_dma_nest lean_dma_monitor #(
    .NLVL(NLVL), .BLVL(BLVL), .CW(CW), .LEN_W(LEN_W), .BURST_LEN(BURST_LEN), .PIX_BYTES(PIX_BYTES)
) u_lean_dma (
    .clk(clk), .rst_n(rst_n), .clr(clr), .step(step), .lvl_n(lvl_n), .lvl_stride(lvl_stride),
    .ofs(ofs), .last_all(last_all), .blast(blast), .btail(btail));
